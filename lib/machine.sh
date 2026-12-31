# shellcheck shell=bash
ask() {
    if [[ ! -t 8 ]] && ! { exec 8<>/dev/tty; } 2>/dev/null; then
        die '此操作需要交互式终端，请通过 SSH 分配 TTY 后重试。'
    fi
    printf '%s' "$1" >&8
    IFS= read -r answer <&8 || die '输入已结束。'
}

runtime_ready() {
    [[ $init != unknown ]]
}

detect_lxc() {
    virtualization=
    if [[ -r /run/systemd/container ]]; then virtualization=$(</run/systemd/container); fi
    if [[ -z $virtualization ]] && command -v systemd-detect-virt >/dev/null; then
        virtualization=$(systemd-detect-virt 2>/dev/null || true)
    fi
    case "$virtualization" in
        lxc|lxc-libvirt) lxc_mode=1 ;;
        none|'') virtualization=未识别 ;;
    esac
    # 兼容手动指定过 LXC 的节点，含仅在 systemd 服务里记录能力限制的旧版。
    if [[ -f $conf_dir/node.env ]] &&
        { grep -qxF 'MZN_LXC=1' "$conf_dir/node.env" 2>/dev/null ||
          { [[ $init == systemd ]] && grep -qxF 'CapabilityBoundingSet=' "$service_file" 2>/dev/null; }; }; then
        lxc_mode=1
    fi
}

has_global_ipv6() {
    [[ -r /proc/net/if_inet6 ]] && awk '$4 == "00" {found=1; exit} END {exit !found}' /proc/net/if_inet6
}

has_ipv4_default_route() {
    [[ -r /proc/net/route ]] && awk '$2 == "00000000" && $8 == "00000000" {found=1; exit} END {exit !found}' /proc/net/route
}

select_listen_hosts() {
    local family=$listen_family
    if [[ -z $family ]]; then
        if has_global_ipv6 && ! has_ipv4_default_route; then family=ipv6; else family=ipv4; fi
    fi
    if [[ $family == ipv6 ]]; then
        service_host=::
        api_host=::
    else
        service_host=0.0.0.0
        api_host=0.0.0.0
    fi
}

listen_menu() {
    local -a ui_info=("当前  $service_host") entries=('1|IPv4|0.0.0.0' '2|IPv6|::')
    if [[ $1 == setup ]]; then entries+=('3|自动选择'); fi
    ui_menu "listen_$1" '管理端口监听' 返回 "${entries[@]}"
    case "$ui_choice" in
        1) listen_family=ipv4 ;;
        2) listen_family=ipv6 ;;
        3) if [[ $1 == setup ]]; then listen_family=; fi ;;
        0) return ;;
        *) ui_message '监听选项无效。'; return ;;
    esac
    select_listen_hosts
}

port_taken() {
    local sockets file hex
    local -a files=()
    if command -v ss >/dev/null && sockets=$(ss -H -ltn "sport = :$1" 2>/dev/null); then
        [[ -n $sockets ]]
        return
    fi
    # Minimal containers may lack iproute2 or block socket diagnostics.
    # /proc encodes TCP_LISTEN as 0A, with a four-digit hexadecimal port.
    for file in /proc/net/tcp /proc/net/tcp6; do
        if [[ -r $file ]]; then files+=("$file"); fi
    done
    (( ${#files[@]} )) || return 2
    printf -v hex '%04X' "$1"
    awk -v wanted="$hex" '$4=="0A" && substr($2, length($2)-3)==wanted {found=1; exit}
        END {exit !found}' "${files[@]}"
}

apply_cgroup_limits() {
    local controller=$1 member=$2 mount_root=$3 mount_point=$4
    local directory memory_key= usage_key= swap_key= raw limit quota period
    [[ -n $member && -d $mount_point ]] || return 0
    if [[ $mount_root == / ]]; then
        directory=$mount_point${member%/}
    elif [[ $member == "$mount_root" || $member == "$mount_root/"* ]]; then
        directory=$mount_point${member#"$mount_root"}
    else
        # 容器可在 cgroup 命名空间中把可见层级的根映射到 /。
        directory=$mount_point${member%/}
    fi
    if [[ $directory == *'/../'* || $directory == */.. || ! -d $directory ]]; then directory=$mount_point; fi
    case "$controller" in
        unified) memory_key=memory.max; usage_key=memory.current; swap_key=memory.swap.max ;;
        memory) memory_key=memory.limit_in_bytes; usage_key=memory.usage_in_bytes ;;
    esac
    while [[ $directory == "$mount_point" || $directory == "$mount_point/"* ]]; do
        if [[ -n $memory_key && -r $directory/$memory_key ]]; then
            raw=$(<"$directory/$memory_key")
            # cgroup v1 commonly uses a near-LONG_MAX unlimited sentinel.
            # The parent's remaining quota can be smaller than the child's
            # even when the child's memory limit is the smaller capacity.
            if [[ $raw =~ ^[0-9]{1,18}$ ]]; then
                limit=$((10#$raw / 1024))
                if (( limit < mem_kb )); then mem_kb=$limit; fi
                if [[ -r $directory/$usage_key ]]; then
                    raw=$(<"$directory/$usage_key")
                else
                    raw=
                fi
                if [[ $raw =~ ^[0-9]{1,18}$ ]]; then
                    local headroom=$((limit - 10#$raw / 1024))
                    if (( headroom < 0 )); then headroom=0; fi
                    if (( available_kb >= 0 && headroom < available_kb )); then
                        available_kb=$headroom
                        memory_label=配额余量
                    fi
                else
                    # Unknown usage on a finite ancestor means we cannot
                    # claim an exact nonnegative headroom from another layer.
                    available_kb=-1
                fi
            fi
        fi
        if [[ -n $swap_key && -r $directory/$swap_key ]]; then
            raw=$(<"$directory/$swap_key")
            if [[ $raw =~ ^[0-9]{1,19}$ ]]; then
                limit=$((raw / 1024))
                if (( swap_limit_kb < 0 || limit < swap_limit_kb )); then swap_limit_kb=$limit; fi
                if (( limit < swap_kb )); then swap_kb=$limit; fi
            fi
        fi
        quota=
        period=
        if [[ $controller == unified && -r $directory/cpu.max ]]; then
            read -r quota period <"$directory/cpu.max" || true
        elif [[ $controller == cpu && -r $directory/cpu.cfs_quota_us && -r $directory/cpu.cfs_period_us ]]; then
            quota=$(<"$directory/cpu.cfs_quota_us")
            period=$(<"$directory/cpu.cfs_period_us")
        fi
        if [[ $quota =~ ^[1-9][0-9]{0,14}$ && $period =~ ^[1-9][0-9]{0,8}$ ]]; then
            limit=$((quota * 1000 / period))
            if (( limit < 1 )); then limit=1; fi
            if (( cpu_quota_milli == 0 || limit < cpu_quota_milli )); then cpu_quota_milli=$limit; fi
        fi
        [[ $directory != "$mount_point" ]] || break
        directory=${directory%/*}
    done
}

detect_resources() {
    local mount_root mount_point member controller quota_cpus
    memory_label=可用
    read -r mem_kb available_kb swap_kb < <(awk '
        /^MemTotal:/     { ram=$2 }
        /^MemAvailable:/ { available=$2 }
        /^SwapTotal:/    { swap=$2 }
        END { print ram+0, (available=="" ? -1 : available+0), swap+0 }
    ' /proc/meminfo)
    host_mem_kb=$mem_kb
    swap_limit_kb=-1
    cpu_quota_milli=0
    member=$(awk -F: '$1 == "0" && $2 == "" { print $3; exit }' /proc/self/cgroup)
    if read -r mount_root mount_point < <(awk '/ - cgroup2 / { print $4, $5; exit }' /proc/self/mountinfo); then
        apply_cgroup_limits unified "$member" "$mount_root" "$mount_point"
    fi
    for controller in memory cpu; do
        member=$(awk -F: -v ctrl="$controller" 'index("," $2 ",", "," ctrl ",") { print $3; exit }' /proc/self/cgroup)
        if [[ -n $member ]] && read -r mount_root mount_point < <(awk -F ' - ' -v ctrl="$controller" '
            { split($2, mount, " ") }
            mount[1] == "cgroup" && index("," mount[3] ",", "," ctrl ",") {
                split($1, parts, " "); print parts[4], parts[5]; exit
            }
        ' /proc/self/mountinfo); then
            apply_cgroup_limits "$controller" "$member" "$mount_root" "$mount_point"
        fi
    done

    cpu_count=$(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || printf 1)
    [[ $cpu_count =~ ^[1-9][0-9]*$ ]] || cpu_count=1
    quota_cpus=$cpu_count
    if (( cpu_quota_milli > 0 && cpu_quota_milli < cpu_count * 1000 )); then
        quota_cpus=$(((cpu_quota_milli + 999) / 1000))
    fi
    if (( mem_kb < 384 * 1024 )); then
        go_limit=64
        go_gc=65
        go_procs=1
    elif (( mem_kb < 768 * 1024 )); then
        go_limit=128
        go_gc=80
        go_procs=$((quota_cpus < 2 ? quota_cpus : 2))
    else
        go_limit=$((mem_kb / 4096))
        if (( go_limit > 1024 )); then go_limit=1024; fi
        go_gc=100
        go_procs=auto
        if (( cpu_quota_milli > 0 && (cpu_quota_milli < 1000 || quota_cpus < cpu_count) )); then
            go_procs=$quota_cpus
        fi
    fi
    if (( lxc_mode )); then go_procs=1; fi
}

print_resource_plan() {
    printf '系统可见 RAM %s MiB，可用逻辑 CPU %s。\n' "$((host_mem_kb / 1024))" "$cpu_count"
    if (( cpu_quota_milli > 0 )); then
        printf '可见 cgroup CPU 配额 %d.%03d 核。\n' "$((cpu_quota_milli / 1000))" "$((cpu_quota_milli % 1000))"
    fi
    printf '按可见 cgroup 上限计算，按 %s MiB RAM、%s MiB Swap 配置。\n' \
        "$((mem_kb / 1024))" "$((swap_kb / 1024))"
    printf 'Xray 参数 GOMEMLIMIT=%sMiB，GOGC=%s，GOMAXPROCS=%s。\n' "$go_limit" "$go_gc" "$go_procs"
}

show_machine() {
    local cpu_model ipv4= ipv6= congestion= paths=(/)
    detect_resources
    cpu_model=$(awk -F':[[:space:]]*' '/^(model name|Hardware|Processor)[[:space:]]*:/ {print $2; exit}' /proc/cpuinfo 2>/dev/null || true)
    printf '\n  Marzban Node  ·  %s  ·  %s  ·  %s\n' "$(hostname 2>/dev/null || printf VPS)" "$init" "$pkg_manager"
    printf '  系统  %s  ·  %s  ·  %s  ·  %s\n' "${PRETTY_NAME:-$ID $VERSION_ID}" "$python_arch" "$(uname -r)" "$virtualization"
    printf '  CPU   %s\n' "${cpu_model:-$python_arch}"
    printf '        %s 个可用逻辑 CPU' "$cpu_count"
    if (( cpu_quota_milli > 0 )); then
        printf '  ·  cgroup 配额 %d.%03d 核' "$((cpu_quota_milli / 1000))" "$((cpu_quota_milli % 1000))"
    fi
    printf '\n  内存  %d MiB' "$((mem_kb / 1024))"
    if (( available_kb >= 0 )); then printf '（%s %d MiB）' "$memory_label" "$((available_kb / 1024))"; fi
    printf '  ·  Swap %d MiB\n' "$((swap_kb / 1024))"
    if [[ -d /opt ]]; then paths+=(/opt); fi
    if [[ -d /var/lib ]]; then paths+=(/var/lib); fi
    df -Pk "${paths[@]}" 2>/dev/null | awk '
        function size(kb) {return kb >= 1048576 ? sprintf("%.1f GiB",kb/1048576) : sprintf("%.0f MiB",kb/1024)}
        NR > 1 && !seen[$6]++ {printf "  磁盘  %s  %s，剩余 %s\n", $6, size($2), size($4)}
    ' || warn '无法读取磁盘空间。'
    if command -v ip >/dev/null; then
        ipv4=$(ip -o -4 addr show scope global 2>/dev/null | awk 'NR == 1 {sub(/\/.*/, "", $4); print $4}' || true)
        ipv6=$(ip -o -6 addr show scope global 2>/dev/null | awk 'NR == 1 {sub(/\/.*/, "", $4); print $4}' || true)
    fi
    if [[ -z $ipv4 && -r /proc/net/fib_trie ]]; then
        ipv4=$(awk '/\|--/ {addr=$NF} /\/32 host LOCAL/ && addr !~ /^127\./ && addr != "" {print addr; exit}' /proc/net/fib_trie)
    fi
    if [[ -z $ipv6 && -r /proc/net/if_inet6 ]]; then
        ipv6=$(awk '$4 == "00" {
            for (i=1; i<=32; i+=4) {
                part=substr($1,i,4); sub(/^0+/, "", part)
                printf "%s%s", i==1 ? "" : ":", part=="" ? "0" : part
            }
            exit
        }' /proc/net/if_inet6)
    fi
    if [[ -r /proc/sys/net/ipv4/tcp_congestion_control ]]; then congestion=$(</proc/sys/net/ipv4/tcp_congestion_control); fi
    printf '  IPv4  %s  ·  TCP %s\n  IPv6  %s\n' "${ipv4:-未检测到}" "${congestion:-未知}" "${ipv6:-未检测到}"
}

init_service_active() {
    local name=$1 unit=$2 script=$3
    case "$init" in
        systemd) systemctl is-active --quiet "$unit" ;;
        openrc) rc-service "$name" status >/dev/null 2>&1 ;;
        runit) sv status "/var/service/$name" 2>/dev/null | grep -q '^run:' ;;
        sysv) "$script" status >/dev/null 2>&1 ;;
        *) return 1 ;;
    esac
}

service_active() {
    init_service_active "$rc_name" "$service" "$service_file"
}

service_control() {
    case "$init" in
        systemd) systemctl "$1" "$service" ;;
        openrc) rc-service "$rc_name" "$1" ;;
        runit) sv -w 20 "$1" "/var/service/$rc_name" ;;
        sysv) "$service_file" "$1" ;;
    esac 8>&- 9>&-
}

autostart_state() {
    local state
    case "$init" in
        systemd)
            state=$(systemctl is-enabled "$service" 2>/dev/null || true)
            case "$state" in
                enabled) printf on ;;
                disabled|enabled-runtime) printf off ;;
                *) printf unknown ;;
            esac
            ;;
        openrc) if [[ -e /etc/runlevels/default/$rc_name ]]; then printf on; else printf off; fi ;;
        runit) if [[ -e ${service_file%/*}/down ]]; then printf off; else printf on; fi ;;
        sysv) if compgen -G "/etc/rc[2345].d/S[0-9][0-9]$rc_name" >/dev/null; then printf on; else printf off; fi ;;
    esac
}

managed_install() {
    [[ $init != unknown && -d $app_dir && ! -L $app_dir && -d $conf_dir && ! -L $conf_dir &&
       -d $state_dir && ! -L $state_dir && -f $service_file && ! -L $service_file &&
       -O $app_dir && -O $conf_dir && -O $service_file ]] &&
       grep -qF "$app_dir/venv/bin/python" "$service_file"
}

config_value() {
    awk -F= -v key="$1" '$1 == key {sub(/^[^=]*=/, ""); print}' "$conf_dir/node.env" | tail -n 1
}

current_node_version() {
    if [[ -s $app_dir/app/.node-version ]]; then
        cat "$app_dir/app/.node-version"
    else
        printf '%s\n' "$node_baseline"
    fi
}

swap_active() {
    awk -v file="$swap_file" '$1 == file {active=1} END {exit !active}' /proc/swaps
}

switch_label() {
    case "$1" in
        on|true|1|yes) printf 开启 ;;
        off|false|0|no|'') printf 关闭 ;;
        *) printf 未知 ;;
    esac
}
