# shellcheck shell=bash
rollback_bbr() {
    if [[ -n $bbr_previous_qdisc ]]; then
        sysctl -q -w "net.core.default_qdisc=$bbr_previous_qdisc" ||
            warn '无法恢复原有默认 qdisc，请检查 sysctl。'
        bbr_previous_qdisc=
    fi
    if [[ -n $bbr_previous_cc ]]; then
        sysctl -q -w "net.ipv4.tcp_congestion_control=$bbr_previous_cc" ||
            warn '无法恢复原有 TCP 拥塞算法，请检查 sysctl。'
        bbr_previous_cc=
    fi
}

enable_bbr() {
    local old_cc old_qdisc available use_fq=0 interface file
    old_cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null) || {
        warn '此内核没有可读取的 TCP 拥塞控制接口。'
        return 1
    }
    old_qdisc=$(sysctl -n net.core.default_qdisc 2>/dev/null || true)
    printf '当前 TCP 拥塞算法 %s，默认 qdisc %s。\n' "$old_cc" "${old_qdisc:-不可读}"
    if [[ -e $bbr_conf || -L $bbr_conf ]]; then
        if [[ ! -f $bbr_conf || -L $bbr_conf ]] || ! grep -qxF "$managed_marker" "$bbr_conf"; then
            warn "已有自定义配置 $bbr_conf，请先检查它。"
            return 1
        fi
    fi
    if [[ $old_cc == bbr ]]; then printf 'BBR 已开启，保留现有设置。\n'; return 0; fi
    available=$(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null || true)
    if [[ " $available " != *' bbr '* ]] && command -v modprobe >/dev/null; then
        modprobe -q tcp_bbr 2>/dev/null || true
        available=$(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null || true)
    fi
    if [[ " $available " != *' bbr '* ]]; then
        warn '当前内核没有可用的 BBR。容器型 VPS 可能需要宿主机提供支持。'
        return 1
    fi
    if ! mkdir -p /etc/sysctl.d || ! bbr_tmp=$(mktemp "${bbr_conf}.XXXXXX"); then
        warn '无法创建持久化的 sysctl 配置。'
        return 1
    fi
    if [[ $old_cc != bbr ]]; then bbr_previous_cc=$old_cc; fi
    if ! sysctl -q -w net.ipv4.tcp_congestion_control=bbr ||
       [[ $(sysctl -n net.ipv4.tcp_congestion_control) != bbr ]]; then
        if [[ $(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || true) != bbr ]]; then bbr_previous_cc=; fi
        rollback_bbr
        warn '内核或 VPS 拒绝设置 BBR。'
        return 1
    fi
    case "$old_qdisc" in
        fq) use_fq=1 ;;
        fq_codel|pfifo_fast)
            bbr_previous_qdisc=$old_qdisc
            if sysctl -q -w net.core.default_qdisc=fq 2>/dev/null &&
               [[ $(sysctl -n net.core.default_qdisc) == fq ]]; then
                use_fq=1
            else
                if [[ $(sysctl -n net.core.default_qdisc 2>/dev/null || true) == "$old_qdisc" ]]; then
                    bbr_previous_qdisc=
                elif sysctl -q -w "net.core.default_qdisc=$old_qdisc"; then
                    bbr_previous_qdisc=
                fi
                warn '系统默认 qdisc 无法切到 fq，BBR 仍可使用。'
            fi
            ;;
        '') warn '系统默认 qdisc 不可读，已单独启用 BBR。' ;;
        *) printf '保留当前默认 qdisc %s。\n' "$old_qdisc" ;;
    esac
    if ! {
        printf '%s\n' "$managed_marker"
        printf '# mzn-previous-cc=%s\n' "$old_cc"
        if (( use_fq )); then printf '# mzn-previous-qdisc=%s\n' "$old_qdisc"; fi
        if (( use_fq )); then printf '%s\n' 'net.core.default_qdisc = fq'; fi
        printf '%s\n' 'net.ipv4.tcp_congestion_control = bbr'
    } >"$bbr_tmp" || ! chmod 0644 "$bbr_tmp" || ! mv -fT -- "$bbr_tmp" "$bbr_conf"; then
        rollback_bbr
        warn '无法保存开机配置，已尝试恢复原运行参数。'
        return 1
    fi
    bbr_tmp=
    bbr_previous_cc=
    bbr_previous_qdisc=
    printf 'BBR 生效。系统默认 qdisc 为 %s，开机配置 %s。\n' \
        "$(sysctl -n net.core.default_qdisc 2>/dev/null || printf '不可读')" "$bbr_conf"
    if command -v ip >/dev/null && command -v tc >/dev/null; then
        interface=$(ip -4 route show default | awk 'NR == 1 {for (i=1; i<NF; i++) if ($i=="dev") print $(i+1)}' || true)
        if [[ -n $interface ]]; then
            printf '当前出口网卡 %s 的 qdisc：\n' "$interface"
            tc qdisc show dev "$interface" || true
        fi
    fi
    for file in /etc/sysctl.conf /etc/sysctl.d/*.conf /run/sysctl.d/*.conf; do
        [[ -f $file && $file != "$bbr_conf" ]] || continue
        [[ $file == /etc/sysctl.conf || ${file##*/} > ${bbr_conf##*/} ||
            ( $init == openrc && $file == /run/sysctl.d/* ) ]] || continue
        if grep -Eq '^[[:space:]]*-?[[:space:]]*net[./](ipv4[./]tcp_congestion_control|core[./]default_qdisc)[[:space:]]*=' "$file"; then
            warn "$file 也配置了 TCP 拥塞算法或 qdisc，请留意开机时的覆盖顺序。"
        fi
    done
    return 0
}

disable_bbr() {
    local cc qdisc
    [[ -f $bbr_conf && ! -L $bbr_conf ]] && grep -qxF "$managed_marker" "$bbr_conf" ||
        die '此 BBR 设置由系统或其他工具管理，缺少可恢复的原参数。'
    cc=$(sed -n 's/^# mzn-previous-cc=//p' "$bbr_conf")
    qdisc=$(sed -n 's/^# mzn-previous-qdisc=//p' "$bbr_conf")
    [[ $cc =~ ^[a-zA-Z0-9_-]+$ && $cc != bbr ]] ||
        die '启用前已在使用 BBR 或旧配置缺少原算法记录，无法自动恢复。'
    [[ $(sysctl -n net.ipv4.tcp_congestion_control) == bbr ]] ||
        die '当前算法已经变化，请检查本机 sysctl 配置。'
    if [[ -n $qdisc ]]; then
        [[ $qdisc =~ ^(fq|fq_codel|pfifo_fast)$ && $(sysctl -n net.core.default_qdisc) == fq ]] ||
            die '系统默认 qdisc 已有其他改动，请检查本机 sysctl 配置。'
    fi
    ask "恢复 TCP 算法 $cc 和原队列设置？[y/N]："
    [[ $answer == [Yy] ]] || return 0
    bbr_previous_cc=bbr
    sysctl -q -w "net.ipv4.tcp_congestion_control=$cc"
    [[ $(sysctl -n net.ipv4.tcp_congestion_control) == "$cc" ]] || die '原 TCP 算法恢复失败。'
    if [[ -n $qdisc && $qdisc != fq ]]; then
        bbr_previous_qdisc=fq
        sysctl -q -w "net.core.default_qdisc=$qdisc"
        [[ $(sysctl -n net.core.default_qdisc) == "$qdisc" ]] || die '原 qdisc 恢复失败。'
    fi
    rm -- "$bbr_conf"
    bbr_previous_cc=
    bbr_previous_qdisc=
    printf '已关闭本脚本启用的 BBR，TCP 算法已恢复为 %s。\n' "$cc"
}

disable_managed_swap() {
    local entry="$swap_file none swap sw,nofail 0 0" used_kb
    [[ -f $swap_file && ! -L $swap_file && -f /etc/fstab && ! -L /etc/fstab ]] &&
        [[ $(stat -c '%u:%a' "$swap_file") == 0:600 ]] &&
        grep -qxF "$entry" /etc/fstab || die '未找到可关闭的脚本专用 Swap。'
    ask '停用专用 Swap 并取消其自启？文件会保留以便重新启用。[y/N]：'
    [[ $answer == [Yy] ]] || return 0
    swap_tmp=$(mktemp /etc/.mzn-fstab.XXXXXX)
    cp -p -- /etc/fstab "$swap_tmp"
    awk -v entry="$entry" '$0 != entry' /etc/fstab >"$swap_tmp"
    if swap_active; then
        used_kb=$(awk -v file="$swap_file" '$1 == file {print $4}' /proc/swaps)
        if (( used_kb > 0 && available_kb <= used_kb )); then die '可用内存不足以移回 Swap 页。'; fi
        swapoff -- "$swap_file"
    fi
    mv -fT -- "$swap_tmp" /etc/fstab
    swap_tmp=
    printf '专用 Swap 已关闭，文件保留在 %s。\n' "$swap_file"
}

skip_swap() {
    if [[ $action == install ]]; then warn "$1 跳过 Swap，继续安装。"; else die "$1"; fi
}

enable_low_memory_swap() {
    local disk_kb fs entry="$swap_file none swap sw,nofail 0 0"
    if [[ $action == install ]] && (( mem_kb >= 384 * 1024 || swap_kb >= 128 * 1024 )); then return; fi
    if swap_active; then printf '专用 Swap 已经启用。\n'; return; fi
    if (( swap_limit_kb >= 0 && swap_limit_kb < 128 * 1024 )); then
        skip_swap '可见 cgroup 限制了 Swap，创建系统 Swap 无法为这个进程提供足够空间。'
        return
    fi
    if [[ ! -f /etc/fstab || -L /etc/fstab || ! -w /etc/fstab ]] ||
       awk -v file="$swap_file" -v entry="$entry" '$1==file && $0!=entry {other=1} END {exit !other}' /etc/fstab; then
        skip_swap '无法安全更新 /etc/fstab，请检查已有的挂载配置。'
        return
    fi

    if [[ $action == install ]]; then
        ask '创建并在开机时启用 512 MiB Swap 文件？[Y/n]：'
        [[ -z $answer || $answer == [Yy] ]] || return 0
    else
        ask '启用专用 512 MiB Swap 并写入开机配置？[y/N]：'
        [[ $answer == [Yy] ]] || return 0
    fi

    if [[ -e $swap_file || -L $swap_file ]]; then
        if [[ ! -f $swap_file || -L $swap_file ]] ||
           [[ $(stat -c '%u:%a' "$swap_file") != 0:600 ]] ||
           [[ $(blkid "$swap_file" 2>/dev/null) != *'TYPE="swap"'* ]]; then
            skip_swap "已有 $swap_file，无法安全复用。"
            return
        fi
        if ! swapon -- "$swap_file"; then
            skip_swap '现有 Swap 文件启用失败。'
            return
        fi
    else
        fs=$(stat -f -c %t /var/lib)
        disk_kb=$(df -Pk /var/lib | awk 'END {print $4}')
        if [[ $fs != ef53 && $fs != 58465342 ]] || (( disk_kb < 768 * 1024 )); then
            skip_swap '自动 Swap 需要 ext 系列或 XFS 文件系统和至少 768 MiB 可用磁盘。'
            return
        fi
        swap_tmp=$(mktemp "${swap_file}.XXXXXX")
        if ! dd if=/dev/zero of="$swap_tmp" bs=1M count=512 status=none ||
           ! mkswap "$swap_tmp" >/dev/null ||
           ! mv -T -- "$swap_tmp" "$swap_file"; then
            skip_swap 'Swap 文件创建失败。'
            return
        fi
        swap_tmp=
        if ! swapon -- "$swap_file"; then
            rm -f -- "$swap_file"
            skip_swap 'VPS 内核拒绝启用 Swap。'
            return
        fi
    fi

    if ! grep -qxF "$entry" /etc/fstab && ! printf '\n%s\n' "$entry" >>/etc/fstab; then
        swapoff -- "$swap_file" || warn '请手动核对当前 Swap。'
        skip_swap '写入 Swap 自启配置失败。'
        return
    fi
    printf '已启用 Swap：%s\n' "$swap_file"
}
