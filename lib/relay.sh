# shellcheck shell=bash
# Independent Realm Slim manager. Never reads or changes the Node's service/config.
relay_help() {
    cat <<'HELP'
用法：sh mzn.sh --relay [操作]
  menu                                交互菜单（默认）
  install [缓存目录]                  安装独立中转服务
  prepare-cache DIR [amd64|arm64]     下载并校验官方安装包
  list | status | logs                规则、状态、日志
  add NAME BIND LPORT HOST RPORT [tcp|udp|both]
  edit NAME BIND LPORT HOST RPORT [tcp|udp|both]
  enable NAME | disable NAME | remove NAME
  dns auto|ipv4|ipv6                  域名解析地址族
  check [NAME]                        检查本机监听及 TCP 目标连通性
  start | stop | restart              仅控制中转服务
  autostart on|off                    独立设置开机自启
  backup | rollback                   备份规则 / 恢复上一份规则
  repair                              由规则重建生成的配置（确认后执行）
  upgrade [缓存目录] | rollback-binary
  uninstall                           备份并确认卸载
BIND: 0.0.0.0（IPv4）、::（IPv6 only）、dual（双栈）或本机 IP。
IPv6 HOST 不必加方括号；配置中会自动补齐。默认 TCP。
不安装任何 Node 依赖，不改防火墙、不自动放行端口。
HELP
}
relay_asset() {
    relay_version=v2.9.6
    case "${1:-$(uname -m)}" in
        x86_64|amd64) relay_arch=x86_64; relay_digest=d5b7e8aee1b5c78486e0fc88d536f190bac8525c53bb61a65c2b583f0a84e6e8 ;;
        aarch64|arm64) relay_arch=aarch64; relay_digest=cbe7da020de778d1d55faba037d8bdae48e386ed210c24cd461a4b7c05a44bba ;;
        *) die 'Realm Slim 暂提供已固定校验值的 amd64、arm64 安装包。' ;;
    esac
    relay_archive=realm-slim-${relay_arch}-unknown-linux-musl.tar.gz
    relay_url=https://github.com/zhboner/realm/releases/download/$relay_version/$relay_archive
}
relay_hash_ok() {
    local sum
    [[ -f $1 && ! -L $1 ]] || return 1
    sum=$(sha256sum <"$1") || return 1
    [[ ${sum%% *} == "$relay_digest" ]]
}
relay_download() {
    local dest=$1
    if command -v curl >/dev/null; then
        curl -fLsS --proto '=https' --proto-redir '=https' --retry 2 --connect-timeout 12 --max-time 240 -o "$dest" "$relay_url"
    elif command -v wget >/dev/null; then
        wget -q -T 30 -O "$dest" "$relay_url"
    else
        return 1
    fi
}
relay_prepare() (
    local destination=$1 tmp
    relay_asset "${2:-}"
    mkdir -p -- "$destination"
    destination=$(cd -- "$destination" && pwd -P)
    if [[ -e $destination/$relay_archive || -L $destination/$relay_archive ]]; then
        relay_hash_ok "$destination/$relay_archive" || die '已有缓存校验不符，请另选目录。'
    else
        tmp=$(mktemp "$destination/.realm.XXXXXX")
        trap 'rm -f -- "$tmp"' EXIT
        relay_download "$tmp" && relay_hash_ok "$tmp" || die '下载/校验失败；可在有 GitHub 连通性的机器准备缓存。'
        mv -- "$tmp" "$destination/$relay_archive"
    fi
    printf '已校验：%s/%s\n' "$destination" "$relay_archive"
)
relay_unpack() {
    local cache=${1:-} dest=$2 archive=$relay_work/$relay_archive
    if [[ -n $cache ]]; then
        relay_hash_ok "$cache/$relay_archive" || die "缓存不存在或 SHA-256 不匹配：$cache/$relay_archive"
        cp -- "$cache/$relay_archive" "$archive"
    else
        relay_download "$archive" || die '下载失败：请使用 --relay prepare-cache 在其他机器准备缓存。'
    fi
    relay_hash_ok "$archive" || die 'Realm 安装包 SHA-256 校验失败。'
    # Extract exactly the upstream slim binary, without trusting archive paths.
    tar -xzOf "$archive" realm-slim >"$dest" || die '解包失败。'
    chmod 0755 "$dest"
    "$dest" --version | grep -qF "${relay_version#v}" || die '二进制无法运行或版本不匹配。'
}
relay_ipv4() {
    local x a b c d
    [[ $1 =~ ^[0-9]{1,3}([.][0-9]{1,3}){3}$ ]] || return 1
    IFS=. read -r a b c d <<< "$1"
    for x in "$a" "$b" "$c" "$d"; do
        [[ $x == 0 || $x != 0* ]] && (( 10#$x <= 255 )) || return 1
    done
}
relay_ipv6() {
    local ip=$1 left right comp=0 group count=0 part
    [[ $ip =~ ^[0-9a-fA-F:]+$ && $ip == *:* && $ip != *:::* ]] || return 1
    if [[ $ip == *::* ]]; then
        left=${ip%%::*}; right=${ip#*::}; comp=1
        [[ $right != *::* ]] || return 1
    else
        left=$ip; right=
    fi
    for part in "$left" "$right"; do
        [[ -n $part ]] || continue
        [[ $part != :* && $part != *: ]] || return 1
        local -a groups=()
        IFS=: read -ra groups <<< "$part"
        for group in "${groups[@]}"; do
            [[ $group =~ ^[0-9a-fA-F]{1,4}$ ]] || return 1
            count=$((count+1))
        done
    done
    if (( comp )); then (( count < 8 )); else (( count == 8 )); fi
}
# Normalize only for checking; retain the user's address spelling in rules.
relay_ipv6_normal() {
    local ip=${1,,} left right part zeros group
    local -a groups=() tail=()
    relay_ipv6 "$ip" || return 1
    if [[ $ip == *::* ]]; then
        left=${ip%%::*}; right=${ip#*::}
        if [[ -n $left ]]; then IFS=: read -ra groups <<<"$left"; fi
        if [[ -n $right ]]; then IFS=: read -ra tail <<<"$right"; fi
        zeros=$((8-${#groups[@]}-${#tail[@]}))
        for ((part=0; part<zeros; part++)); do groups+=(0); done
        groups+=("${tail[@]}")
    else
        IFS=: read -ra groups <<<"$ip"
    fi
    for group in "${groups[@]}"; do printf '%04x' "$((16#$group))"; done
}
relay_canonical_host() {
    if relay_ipv6 "$1"; then relay_ipv6_normal "$1"; else printf '%s' "${1,,}"; fi
}
relay_host() {
    local host=$1 item
    [[ $host != *[[:cntrl:]]* ]] || return 1
    relay_ipv4 "$host" || relay_ipv6 "$host" || {
        [[ ${#host} -le 253 && $host != *..* && $host != .* && $host != *. && ! $host =~ ^[0-9.]+$ ]] || return 1
        local -a labels=()
        IFS=. read -ra labels <<< "$host"
        (("${#labels[@]}")) || return 1
        for item in "${labels[@]}"; do
            [[ $item =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]] || return 1
        done
    }
}
relay_port() { [[ $1 =~ ^[1-9][0-9]{0,4}$ ]] && (( 10#$1 <= 65535 )); }
relay_endpoint() {
    local host=$1
    [[ $host == dual ]] && host=::
    if [[ $host == *:* ]]; then printf '[%s]:%s' "$host" "$2"; else printf '%s:%s' "$host" "$2"; fi
}
relay_unbracket() {
    local host=$1
    if [[ $host == \[*\] ]]; then host=${host:1:${#host}-2}; fi
    printf '%s' "$host"
}
# awk also terminates a final record without LF for all read loops.
relay_rows() { awk 'NR>2 {print}' "$1"; }
relay_count() { awk -F '\t' 'NR>2 && $2==1 {n++} END {print n+0}' "$1"; }
relay_rule() { awk -F '\t' -v key="$2" 'NR>2 && (":" $1)==(":" key) {print; found=1; exit} END {if (!found) exit 1}' "$1"; }
relay_dns_mode() { sed -n '2s/^# dns=//p' "$1"; }
relay_validate() {
    local file=$1 legacy=${2:-strict} n state bind lp host rp proto extra threshold addr listen
    local -A names=() ports=()
    [[ $(sed -n '1p' "$file") == '# mzn-relay rules v1' ]] || die '规则文件格式损坏。'
    case "$(relay_dns_mode "$file")" in ipv4_and_ipv6|ipv4_only|ipv6_only) ;; *) die 'DNS 模式无效。';; esac
    awk -F '\t' 'NR>2 && NF!=7 {exit 1}' "$file" || die '规则行必须包含 7 列。'
    # Realm runs as an unprivileged account; do not alter sysctl or grant privileges in LXC.
    threshold=$(cat /proc/sys/net/ipv4/ip_unprivileged_port_start 2>/dev/null || printf 1024)
    [[ $threshold =~ ^[0-9]+$ ]] || threshold=1024
    while IFS=$'\t' read -r n state bind lp host rp proto extra; do
        [[ $n =~ ^[A-Za-z0-9][A-Za-z0-9_-]{0,31}$ && ( $state == 0 || $state == 1 ) && -z $extra ]] || die "规则名称/状态无效：$n"
        [[ -z ${names[$n]:-} ]] || die "重复规则名：$n"
        names[$n]=1
        [[ $bind == dual ]] || relay_ipv4 "$bind" || relay_ipv6 "$bind" || die "监听地址无效：$bind"
        relay_port "$lp" && relay_port "$rp" || die "端口无效：$n"
        (( lp >= threshold )) || die "监听端口 $lp 需要额外权限。为兼容低配 LXC，请使用 $threshold 或以上端口（通常为 1024）。"
        relay_host "$host" || die "目标地址无效：$host"
        addr=$(relay_canonical_host "$host")
        listen=$(relay_canonical_host "$bind")
        case "$proto" in tcp|udp|both) ;; *) die "协议无效：$proto";; esac
        # Old syntax can be read for edit/remove/disable, but a new live
        # candidate must never re-enable an equivalent loop or wildcard target.
        if [[ $legacy != legacy ]]; then
            [[ $addr != 0.0.0.0 && $addr != 00000000000000000000000000000000 ]] || die "目标地址无效：$host"
            if [[ $state == 1 && $lp == "$rp" && ( $addr == "$listen" || $addr == 00000000000000000000000000000001 || $addr == 127.* || $addr == localhost ) ]]; then
                die "疑似转发回自身端口：$n"
            fi
        fi
        if [[ $state == 1 ]]; then
            # Conservative across IP families and protocols to avoid wildcard binding conflicts.
            [[ -z ${ports[$lp]:-} ]] || die "启用的规则不能复用监听端口 $lp。"
            ports[$lp]=1
        fi
    done < <(relay_rows "$file")
}
relay_render() {
    local file=$1 n state bind lp host rp proto
    printf '[log]\nlevel = "warn"\noutput = "stdout"\n\n[dns]\nmode = "%s"\n\n' "$(relay_dns_mode "$file")"
    while IFS=$'\t' read -r n state bind lp host rp proto; do
        [[ $state == 1 ]] || continue
        printf '# %s\n[[endpoints]]\nlisten = "%s"\nremote = "%s"\n[endpoints.network]\n' "$n" "$(relay_endpoint "$bind" "$lp")" "$(relay_endpoint "$host" "$rp")"
        if [[ $proto == udp ]]; then printf 'no_tcp = true\n'; else printf 'no_tcp = false\n'; fi
        if [[ $proto == tcp ]]; then printf 'use_udp = false\n'; else printf 'use_udp = true\n'; fi
        if [[ $bind == *:* ]]; then printf 'ipv6_only = true\n'; else printf 'ipv6_only = false\n'; fi
        printf '\n'
    done < <(relay_rows "$file")
}
relay_detect_init() {
    relay_init=unknown
    relay_unit=/etc/init.d/$relay_name
    if [[ $(cat /proc/1/comm) == systemd ]] && command -v systemctl >/dev/null; then
        relay_init=systemd; relay_unit=/etc/systemd/system/$relay_name.service
    elif [[ -s /run/openrc/softlevel ]] && command -v rc-service >/dev/null && command -v supervise-daemon >/dev/null; then
        relay_init=openrc
    elif [[ -d /var/service ]] && command -v sv >/dev/null && command -v chpst >/dev/null; then
        relay_init=runit; relay_unit=/etc/sv/$relay_name/run
    elif [[ $(cat /proc/1/comm) == init && -d /etc/init.d ]] && command -v update-rc.d >/dev/null && command -v start-stop-daemon >/dev/null; then
        relay_init=sysv
    fi
}
relay_protected() {
    local mode
    [[ ! -L $1 && -O $1 ]] || return 1
    mode=$(stat -c %a -- "$1") || return 1
    [[ $mode =~ ^[0-7]{3,4}$ ]] && (( (8#$mode & 022) == 0 ))
}
relay_owned_dir() { [[ -d $1 ]] && relay_protected "$1"; }
relay_owned_file() { [[ -f $1 ]] && relay_protected "$1"; }
relay_file_or_absent() {
    if [[ -e $1 || -L $1 ]]; then relay_owned_file "$1"; fi
}
relay_identity() {
    relay_owned_dir "$relay_app" && relay_owned_file "$relay_app/managed" &&
        [[ $(cat "$relay_app/managed") == "$relay_marker" ]] &&
        relay_owned_file "$relay_unit" && grep -qxF "$relay_marker" "$relay_unit"
}
relay_installed() {
    relay_identity && relay_owned_dir "$relay_conf" && relay_owned_dir "$relay_state" &&
        relay_owned_file "$relay_app/realm" && [[ -x $relay_app/realm ]] &&
        relay_owned_file "$relay_conf/rules.tsv" && relay_owned_file "$relay_conf/config.toml"
}
relay_has_pending() {
    [[ -e $relay_conf/.pending-rules || -L $relay_conf/.pending-rules ||
       -e $relay_app/.pending-binary || -L $relay_app/.pending-binary ]]
}
relay_pending_warning() {
    if relay_has_pending; then
        warn "有尚待恢复的中转事务；查看日志和停止仍可用，请确认后使用 repair 恢复。"
    fi
}
relay_active() {
    case "$relay_init" in
        systemd) systemctl is-active --quiet "$relay_name.service" ;;
        openrc) rc-service "$relay_name" status >/dev/null 2>&1 ;;
        runit) sv status "/var/service/$relay_name" 2>/dev/null | grep -q '^run:' ;;
        sysv) "$relay_unit" status >/dev/null 2>&1 ;;
        *) return 1 ;;
    esac
}
relay_control() {
    case "$relay_init" in
        systemd) systemctl "$1" "$relay_name.service" 9>&- ;;
        openrc) rc-service "$relay_name" "$1" 9>&- ;;
        runit)
            case "$1" in start) sv -w 20 up "/var/service/$relay_name" 9>&- ;; stop) sv -w 20 down "/var/service/$relay_name" 9>&- ;; esac
            ;;
        sysv) "$relay_unit" "$1" 9>&- ;;
        *) return 1 ;;
    esac
}
# An auto-restart queued by a supervisor is not the same as a stopped
# service. In particular systemd is-active is false while auto-restart waits.
relay_systemd_state() {
    local result
    result=$(systemctl show "$relay_name.service" -p ActiveState) || return 1
    [[ $result == ActiveState=* ]] || return 1
    printf '%s' "${result#ActiveState=}"
}
relay_running_intent() {
    local state
    case "${relay_init:-mock}" in
        systemd)
            state=$(relay_systemd_state) || return 2
            case "$state" in active|activating|reloading) return 0 ;;
                inactive|failed|deactivating) return 1 ;; *) return 2 ;; esac ;;
        runit)
            state=$(sv status "/var/service/$relay_name" 2>/dev/null) || return 2
            case "$state" in run:*|*'want up'*) return 0 ;; down:*) return 1 ;; *) return 2 ;; esac ;;
        *) if relay_active; then return 0; else return 1; fi ;;
    esac
}
relay_stop_barrier() {
    local state
    if ! relay_control stop; then
        # Some OpenRC versions report already-stopped as an error. Only the
        # explicit normal stopped status is an acceptable fallback.
        [[ ${relay_init:-mock} == openrc ]] || return 1
        state=$(LC_ALL=C RC_NOCOLOR=yes rc-service "$relay_name" status 2>&1 || true)
        [[ $state =~ status:[[:space:]]*stopped[[:space:]]*$ ]] || return 1
    fi
    case "${relay_init:-mock}" in
        systemd)
            state=$(relay_systemd_state) || return 1
            [[ $state == inactive || $state == failed ]] || return 1 ;;
        runit)
            state=$(sv status "/var/service/$relay_name" 2>/dev/null) || return 1
            [[ $state == down:* && $state != *'want up'* ]] || return 1 ;;
        *) if relay_active; then return 1; fi ;;
    esac
    return 0
}
relay_boot_state() {
    case "$relay_init" in
        systemd) if systemctl is-enabled --quiet "$relay_name.service"; then echo on; else echo off; fi ;;
        openrc) if rc-update show default | grep -Eq "^[[:space:]]*$relay_name[[:space:]]"; then echo on; else echo off; fi ;;
        runit) if [[ -e ${relay_unit%/*}/down ]]; then echo off; else echo on; fi ;;
        sysv) if compgen -G "/etc/rc[2345].d/S*$relay_name" >/dev/null; then echo on; else echo off; fi ;;
        *) echo off ;;
    esac
}
relay_boot() {
    local mode=$1
    [[ $(relay_boot_state) != "$mode" ]] || return 0
    case "$relay_init" in
        systemd) if [[ $mode == on ]]; then systemctl enable "$relay_name.service" 9>&-; else systemctl disable "$relay_name.service" 9>&-; fi ;;
        openrc) if [[ $mode == on ]]; then rc-update add "$relay_name" default 9>&-; else rc-update del "$relay_name" default 9>&-; fi ;;
        runit) if [[ $mode == on ]]; then rm -f -- "${relay_unit%/*}/down"; else touch "${relay_unit%/*}/down"; fi ;;
        sysv) if [[ $mode == on ]]; then update-rc.d "$relay_name" enable 9>&-; else update-rc.d "$relay_name" disable 9>&-; fi ;;
    esac
    [[ $(relay_boot_state) == "$mode" ]]
}
relay_socket() {
    local proto=$1 port=$2 mode=-ltn sockets
    relay_owner_unknown=0
    [[ $proto != udp ]] || mode=-lun
    if [[ ${3:-} == realm ]]; then
        sockets=$(ss -H "$mode" -p "sport = :$port") || die 'ss 无法检查监听端口。'
        [[ -n $sockets ]] || return 1
        # Some LXC hosts hide process information; check ownership when it is visible.
        if [[ $sockets != *users:* ]]; then relay_owner_unknown=1; return 0; fi
        [[ $sockets == *'"realm"'* || $sockets == *'"realm-slim"'* ]]
    else
        sockets=$(ss -H "$mode" "sport = :$port") || die 'ss 无法检查监听端口。'
        [[ -n $sockets ]]
    fi
}
relay_ports() {
    local file=$1 wanted=$2 n state bind lp host rp proto p
    local -A current=()
    if [[ $wanted == new ]]; then
        # Only check newly requested sockets while the previous service is up.
        while IFS=$'\t' read -r n state bind lp host rp proto; do
            [[ $state == 1 ]] || continue
            current[$lp]=$proto
        done < <(relay_rows "$relay_conf/rules.tsv")
    fi
    while IFS=$'\t' read -r n state bind lp host rp proto; do
        [[ $state == 1 ]] || continue
        for p in tcp udp; do
            [[ $proto == "$p" || $proto == both ]] || continue
            if [[ $wanted == new && ( ${current[$lp]:-} == "$p" || ${current[$lp]:-} == both ) ]]; then continue; fi
            if [[ $wanted == used ]]; then
                relay_socket "$p" "$lp" realm || return 1
            elif relay_socket "$p" "$lp"; then
                warn "$n：$p/$lp 已被其他服务占用，不会修改 Node。"
                return 1
            fi
        done
    done < <(relay_rows "$file")
}
relay_wait() {
    local try
    for ((try=0; try<18; try++)); do
        if relay_active && relay_ports "$1" used; then sleep 1; relay_active && relay_ports "$1" used && return 0; fi
        sleep 1
    done
    return 1
}
relay_start_checked() {
    (( $(relay_count "$1") > 0 )) || { warn '没有已启用的规则。'; return 1; }
    relay_ports "$1" free && relay_control start && relay_wait "$1"
}
relay_write_service() {
    case "$relay_init" in
        systemd)
            cat <<'UNIT'
# Managed by mzn-relay installer.
[Unit]
Description=MZN Realm Slim relay
After=network.target

[Service]
Type=simple
User=mzn-relay
Group=mzn-relay
ExecStart=/opt/mzn-relay/realm -c /etc/mzn-relay/config.toml
Restart=on-failure
RestartSec=3
LimitNOFILE=8192
NoNewPrivileges=yes

[Install]
WantedBy=multi-user.target
UNIT
            ;;
        openrc)
            cat <<'UNIT'
#!/sbin/openrc-run
# Managed by mzn-relay installer.
description="MZN Realm Slim relay"
command=/opt/mzn-relay/realm
command_args="-c /etc/mzn-relay/config.toml"
command_user="mzn-relay:mzn-relay"
supervisor=supervise-daemon
respawn_delay=3
respawn_max=5
respawn_period=60
output_log=/var/lib/mzn-relay/relay.log
error_log=/var/lib/mzn-relay/relay.log
depend() {
    need localmount
    use net
}
start_pre() {
    checkpath --file --mode 0640 --owner mzn-relay:mzn-relay /var/lib/mzn-relay/relay.log
}
UNIT
            ;;
        runit)
            cat <<'UNIT'
#!/bin/sh
# Managed by mzn-relay installer.
exec chpst -u mzn-relay:mzn-relay /opt/mzn-relay/realm -c /etc/mzn-relay/config.toml >>/var/lib/mzn-relay/relay.log 2>&1
UNIT
            ;;
        sysv)
            cat <<'UNIT'
#!/bin/sh
# Managed by mzn-relay installer.
### BEGIN INIT INFO
# Provides:          mzn-relay
# Required-Start:    $remote_fs $network
# Required-Stop:     $remote_fs $network
# Default-Start:     2 3 4 5
# Default-Stop:      0 1 6
# Short-Description: MZN Realm Slim relay
### END INIT INFO
pid=/run/mzn-relay.pid
bin=/opt/mzn-relay/realm
launcher=/opt/mzn-relay/launch
case "$1" in
 start)
    start-stop-daemon --start --oknodo --background --make-pidfile --pidfile "$pid" --chuid mzn-relay --exec "$bin" --startas "$launcher"
    ;;
 stop)
    start-stop-daemon --stop --oknodo --retry TERM/15/KILL/5 --pidfile "$pid" --exec "$bin" --user mzn-relay --remove-pidfile
    ;;
 status) start-stop-daemon --status --pidfile "$pid" --exec "$bin" --user mzn-relay ;;
 restart) "$0" stop && "$0" start ;;
 *) exit 2 ;;
esac
UNIT
            ;;
    esac
}
relay_create_account() {
    if command -v useradd >/dev/null; then
        useradd --system --user-group --no-create-home --home-dir "$relay_state" --shell /bin/false "$relay_name"
        relay_account=1
    else
        addgroup -S "$relay_name"; relay_group=1
        adduser -S -D -H -h "$relay_state" -s /bin/false -G "$relay_name" "$relay_name"
        relay_account=1
    fi
}
relay_delete_account() {
    if getent passwd "$relay_name" >/dev/null; then
        if command -v userdel >/dev/null; then userdel "$relay_name"; else deluser "$relay_name"; fi
    fi
    if getent group "$relay_name" >/dev/null; then
        if command -v groupdel >/dev/null; then groupdel "$relay_name"; else delgroup "$relay_name"; fi
    fi
}
relay_remove_unit() {
    if [[ -f /etc/logrotate.d/mzn-relay && ! -L /etc/logrotate.d/mzn-relay ]] && grep -qxF "$relay_marker" /etc/logrotate.d/mzn-relay; then
        rm -f -- /etc/logrotate.d/mzn-relay
    fi
    case "$relay_init" in
        systemd) systemctl disable "$relay_name.service" 9>&- >/dev/null 2>&1 || true; rm -f -- "$relay_unit"; systemctl daemon-reload 9>&- ;;
        openrc) rc-update del "$relay_name" default 9>&- >/dev/null 2>&1 || true; rm -f -- "$relay_unit" ;;
        runit)
            if [[ $(readlink "/var/service/$relay_name" || true) == "${relay_unit%/*}" ]]; then rm -f -- "/var/service/$relay_name"; fi
            rm -f -- "$relay_unit" "${relay_unit%/*}/down"
            # runsv leaves after the link is removed.
            local i
            for ((i=0;i<15;i++)); do [[ ! -p ${relay_unit%/*}/supervise/control ]] && break; sleep 1; done
            if [[ ! -p ${relay_unit%/*}/supervise/control ]]; then rm -rf -- "${relay_unit%/*}/supervise"; rmdir -- "${relay_unit%/*}" 2>/dev/null || true; fi
            ;;
        sysv) update-rc.d -f "$relay_name" remove 9>&-; rm -f -- "$relay_unit" ;;
    esac
}
relay_install() {
    local cache=${1:-} path state
    relay_asset
    for path in "$relay_app" "$relay_conf" "$relay_state" "$relay_unit"; do
        [[ ! -e $path && ! -L $path ]] || die "已存在 $path；不会覆盖其他安装。"
    done
    if [[ $relay_init == systemd ]]; then
        state=$(systemctl show "$relay_name.service" -p LoadState --value 2>/dev/null || true)
        if [[ -z $state ]]; then state=$(systemctl show "$relay_name.service" -p LoadState | cut -d= -f2); fi
        [[ $state == not-found ]] || die '同名 systemd 服务已存在，或服务管理器不可用。'
    elif [[ $relay_init == runit ]]; then
        [[ ! -e ${relay_unit%/*} && ! -L ${relay_unit%/*} && ! -e /var/service/$relay_name && ! -L /var/service/$relay_name ]] || die '同名 runit 服务已存在。'
    fi
    if getent passwd "$relay_name" >/dev/null || getent group "$relay_name" >/dev/null; then die '同名系统账号或组已存在，不会接管。'; fi
    relay_work=$(mktemp -d)
    relay_unpack "$cache" "$relay_work/realm"
    relay_installing=1
    relay_create_account
    install -d -m 0755 "$relay_app"
    printf '%s\n' "$relay_marker" >"$relay_app/managed"
    install -m 0755 "$relay_work/realm" "$relay_app/realm"
    cat >"$relay_work/launch" <<'LAUNCH'
#!/bin/sh
exec /opt/mzn-relay/realm -c /etc/mzn-relay/config.toml >>/var/lib/mzn-relay/relay.log 2>&1
LAUNCH
    install -m 0755 "$relay_work/launch" "$relay_app/launch"
    install -d -m 0750 -g "$relay_name" "$relay_conf"
    install -d -m 0750 -g "$relay_name" "$relay_state"
    printf '# mzn-relay rules v1\n# dns=ipv4_and_ipv6\n' >"$relay_conf/rules.tsv"
    relay_render "$relay_conf/rules.tsv" >"$relay_work/config.toml"
    install -m 0640 -g "$relay_name" "$relay_work/config.toml" "$relay_conf/config.toml"
    install -m 0640 -o "$relay_name" -g "$relay_name" /dev/null "$relay_state/relay.log"
    relay_write_service >"$relay_work/unit"
    if [[ $relay_init == runit ]]; then
        mkdir -m 0755 -- "${relay_unit%/*}"
        touch "${relay_unit%/*}/down"
    fi
    relay_unit_created=1
    if [[ $relay_init == systemd ]]; then
        install -m 0644 "$relay_work/unit" "$relay_unit"
        systemctl daemon-reload 9>&-
    else
        install -m 0755 "$relay_work/unit" "$relay_unit"
        case "$relay_init" in
            runit) ln -sT -- "${relay_unit%/*}" "/var/service/$relay_name"
                local try
                for ((try=0;try<15;try++)); do [[ -p ${relay_unit%/*}/supervise/control ]] && break; sleep 1; done
                [[ -p ${relay_unit%/*}/supervise/control ]] || die 'runit 尚未接管服务。'
                ;;
            sysv) update-rc.d "$relay_name" defaults-disabled 9>&- ;;
        esac
    fi
    if [[ $relay_init != systemd && -d /etc/logrotate.d && ! -e /etc/logrotate.d/mzn-relay && ! -L /etc/logrotate.d/mzn-relay ]]; then
        cat >"$relay_work/logrotate" <<'LOGROTATE'
# Managed by mzn-relay installer.
/var/lib/mzn-relay/relay.log {
    size 1M
    rotate 2
    missingok
    notifempty
    copytruncate
    compress
}
LOGROTATE
        install -m 0644 "$relay_work/logrotate" /etc/logrotate.d/mzn-relay
    fi
    relay_installed || die '安装标识或服务文件检查失败。'

    relay_installing=0
    printf '已安装 Realm Slim %s (%s)，尚未监听端口。添加第一条启用规则后自动启动及自启。\n' "$relay_version" "$relay_init"
}
relay_list() {
    local n state bind lp host rp proto label
    printf 'DNS：%s\n' "$(relay_dns_mode "$relay_conf/rules.tsv")"
    printf '名称 | 状态 | 监听 → 目标 | 协议\n'
    while IFS=$'\t' read -r n state bind lp host rp proto; do
        label=禁用; [[ $state != 1 ]] || label=启用
        printf '%s | %s | %s%s → %s | %s\n' "$n" "$label" "$(relay_endpoint "$bind" "$lp")" "$(if [[ $bind == dual ]]; then printf '(双栈)'; fi)" "$(relay_endpoint "$host" "$rp")" "$proto"
    done < <(relay_rows "$relay_conf/rules.tsv")
}
relay_status() {
    if ! relay_identity; then printf '未检测到本脚本 Realm 安装（%s）。\n' "$relay_init"; return; fi
    if relay_owned_file "$relay_app/realm" && [[ -x $relay_app/realm ]]; then
        "$relay_app/realm" --version || warn 'Realm 二进制异常。'
    else
        warn 'Realm 二进制缺失。'
    fi
    if relay_active; then printf '服务：运行中\n'; else printf '服务：已停止\n'; fi
    printf '自启：%s · 服务管理器：%s\n' "$(relay_boot_state)" "$relay_init"
    relay_pending_warning
    if ! relay_installed; then warn '安装文件不完整；可查看日志、停止服务、修复生成配置或恢复规则。'; fi
    if relay_owned_dir "$relay_conf" && relay_owned_file "$relay_conf/rules.tsv"; then
        printf '启用规则：%s\n' "$(relay_count "$relay_conf/rules.tsv")"
        relay_list
    fi
}
relay_backup() {
    local dir=/var/backups/mzn-relay destination file
    relay_owned_dir "$relay_conf" || die '规则目录不安全。'
    local -a files=()
    for file in rules.tsv config.toml; do
        relay_file_or_absent "$relay_conf/$file" || die "备份文件不安全：$file"
        if relay_owned_file "$relay_conf/$file"; then files+=("$file"); fi
    done
    (( ${#files[@]} )) || die '没有可备份的规则或生成配置。'
    [[ ! -L $dir ]] || die "备份目录为符号链接：$dir"
    install -d -m 0700 "$dir"
    destination=$(mktemp "$dir/relay-$(date +%Y%m%d-%H%M%S).XXXXXX.tar.gz")
    tar -czf "$destination" -C "$relay_conf" "${files[@]}" || { rm -f -- "$destination"; die '备份失败。'; }
    printf '已备份：%s\n' "$destination"
}
# Persist previous bytes and boot/running state before touching the service.
# Recovery uses same-directory rename, not a second copy that can fail on ENOSPC.
# A hash also recognizes a file already restored by an interrupted recovery.
relay_snapshot() {
    local txn=$1 source=$2 name=$3 sum
    relay_file_or_absent "$source" || die "事务文件不安全：$source"
    if relay_owned_file "$source"; then
        cp -p -- "$source" "$txn/$name"
        sum=$(sha256sum <"$txn/$name")
        printf '%s\n' "${sum%% *}" >"$txn/$name.sha"
    else
        printf '%s\n' '-' >"$txn/$name.sha"
    fi
}
relay_snapshot_state() {
    local txn=$1 boot rc
    boot=$(relay_boot_state)
    [[ $boot == on || $boot == off ]] || die '不能确定原中转自启状态。'
    printf '%s\n' "$boot" >"$txn/boot"
    if relay_running_intent; then
        touch "$txn/resume"
    else
        rc=$?; (( rc == 1 )) || die '无法确定中转原运行状态。'
    fi
    printf '%s\n' 'mzn-relay transaction v1' >"$txn/format"
}
relay_finish_txn() {
    local txn=$1 done=$1.done
    if [[ -e $done || -L $done ]]; then
        relay_owned_dir "$done" && rm -rf -- "$done" || return 1
    fi
    mv -T -- "$txn" "$done" || return 1
    rm -rf -- "$done" || warn "事务已完成，临时目录待清理：$done"
}
relay_restore_file() {
    local txn=$1 target=$2 name=$3 expected actual
    relay_owned_file "$txn/$name.sha" && relay_file_or_absent "$target" || return 1
    expected=$(cat "$txn/$name.sha") || return 1
    if [[ $expected == - ]]; then
        [[ ! -e $txn/$name && ! -L $txn/$name ]] || return 1
        rm -f -- "$target" || return 1
        return 0
    fi
    [[ $expected =~ ^[a-f0-9]{64}$ ]] || return 1
    if [[ -e $txn/$name || -L $txn/$name ]]; then
        relay_owned_file "$txn/$name" || return 1
        actual=$(sha256sum <"$txn/$name") || return 1
        [[ ${actual%% *} == "$expected" ]] || return 1
        mv -fT -- "$txn/$name" "$target" || return 1
    fi
    relay_owned_file "$target" || return 1
    actual=$(sha256sum <"$target") || return 1
    [[ ${actual%% *} == "$expected" ]]
}
relay_restore_txn() {
    local txn=$1 kind=$2 boot failed=0
    relay_owned_dir "$txn" && relay_owned_file "$txn/format" &&
        [[ $(cat "$txn/format") == 'mzn-relay transaction v1' ]] &&
        relay_owned_file "$txn/boot" && relay_file_or_absent "$txn/resume" ||
        { warn "事务标识不安全，保留现场：$txn"; return 1; }
    boot=$(cat "$txn/boot") || return 1
    [[ $boot == on || $boot == off ]] || return 1
    relay_stop_barrier || { warn '不能确认中转已停止，保留待恢复事务。'; return 1; }
    case "$kind" in
        rules)
            relay_restore_file "$txn" "$relay_conf/config.toml" config.prev || failed=1
            relay_restore_file "$txn" "$relay_conf/rules.tsv" rules.prev || failed=1
            relay_restore_file "$txn" "$relay_conf/rules.previous" history.prev || failed=1
            ;;
        binary)
            relay_restore_file "$txn" "$relay_app/realm" installed.prev || failed=1
            relay_restore_file "$txn" "$relay_app/realm.previous" history.prev || failed=1
            ;;
        *) return 1 ;;
    esac
    if (( failed )); then warn "旧文件恢复未完成，保留事务以便重试：$txn"; return 1; fi
    if ! relay_owned_file "$relay_conf/rules.tsv" ||
       ! (relay_validate "$relay_conf/rules.tsv") >/dev/null 2>&1; then
        # Restored old bytes with missing or unsafe rules must not be started.
        relay_boot off || { warn "不能关闭不安全的旧规则自启，保留事务：$txn"; return 1; }
        relay_finish_txn "$txn" || return 1
        warn '旧文件已恢复，但规则缺失或不安全，中转保持停止且关闭自启。请修正规则或回滚。'
        return 0
    fi
    relay_boot "$boot" || { warn "原自启状态恢复失败，保留事务：$txn"; return 1; }
    if [[ -f $txn/resume ]]; then
        relay_start_checked "$relay_conf/rules.tsv" ||
            { warn "旧文件已恢复，但中转未启动，保留事务：$txn；可先用 stop 保持停止，再确认 repair。"; return 1; }
    else
        relay_stop_barrier || { warn "不能确认中转已停止，保留事务：$txn"; return 1; }
    fi
    relay_finish_txn "$txn" || { warn "恢复已执行，但事务结束失败：$txn"; return 1; }
    printf '已恢复旧中转文件及原运行、自启状态。\n'
}
relay_recover_pending() {
    local txn kind
    for kind in rules binary; do
        if [[ $kind == rules ]]; then txn=$relay_conf/.pending-rules; else txn=$relay_app/.pending-binary; fi
        if [[ -e $txn || -L $txn ]]; then
            relay_restore_txn "$txn" "$kind" ||
                die "中转恢复未完成，请先检查日志和保留的 $txn；未覆盖恢复资料。"
        fi
    done
}
relay_keep_stopped() {
    # An explicit emergency stop must remain stopped on later recovery.
    local txn
    for txn in "$relay_conf/.pending-rules" "$relay_app/.pending-binary"; do
        if ! relay_owned_dir "${txn%/*}"; then continue; fi
        if [[ -e $txn || -L $txn ]]; then
            if ! relay_owned_dir "$txn" || ! relay_file_or_absent "$txn/resume" ||
               ! rm -f -- "$txn/resume"; then
                warn "无法记录保持停止，请先检查待恢复事务：$txn"
            fi
        fi
    done
}
relay_apply() {
    local candidate=$1 old_count=-1 new_count changed=yes pending
    relay_validate "$candidate"
    if cmp -s "$candidate" "$relay_conf/rules.tsv" && relay_render "$candidate" | cmp -s - "$relay_conf/config.toml"; then printf '规则没有变化。\n'; return; fi
    pending=$relay_conf/.pending-rules
    [[ ! -e $pending && ! -L $pending ]] || die '已有待恢复规则事务。'
    relay_txn=$(mktemp -d "$relay_conf/.txn.XXXXXX")
    relay_snapshot "$relay_txn" "$relay_conf/rules.tsv" rules.prev
    relay_snapshot "$relay_txn" "$relay_conf/config.toml" config.prev
    relay_snapshot "$relay_txn" "$relay_conf/rules.previous" history.prev
    relay_render "$candidate" >"$relay_txn/config.new"
    if [[ -f $relay_txn/rules.prev ]] && (relay_validate "$relay_txn/rules.prev") >/dev/null 2>&1; then
        old_count=$(relay_count "$relay_txn/rules.prev")
    fi
    new_count=$(relay_count "$candidate")
    relay_snapshot_state "$relay_txn"
    if cmp -s "$relay_txn/config.new" "$relay_txn/config.prev"; then changed=no; fi
    if [[ $changed == yes && -f $relay_txn/resume ]] && (( old_count >= 0 )); then
        relay_ports "$candidate" new || die '新增监听端口冲突，原中转保持运行。'
    fi
    # Prepare all replacement files before the live transaction is published.
    install -m 0640 -g "$relay_name" "$relay_txn/config.new" "$relay_txn/config.live"
    install -m 0600 "$candidate" "$relay_txn/rules.live"
    if [[ -f $relay_txn/rules.prev ]] && ! cmp -s "$candidate" "$relay_txn/rules.prev"; then
        install -m 0600 "$relay_txn/rules.prev" "$relay_txn/history.live"
    fi
    mv -T -- "$relay_txn" "$pending"
    relay_txn=$pending
    relay_tx_started=1
    if [[ $changed == yes ]]; then
        if [[ -f $relay_txn/resume ]]; then printf '仅重启 Realm，会短暂断开中转连接。\n'; fi
        relay_stop_barrier || die '不能确认中转已停止，操作取消。'
        relay_ports "$relay_txn/rules.live" free || die '端口冲突，未应用新规则。'
        mv -fT -- "$relay_txn/config.live" "$relay_conf/config.toml"
        if (( new_count == 0 )); then
            relay_boot off || die '无法关闭空规则服务的自启。'
        elif [[ -f $relay_txn/resume ]] || (( old_count == 0 )); then
            relay_start_checked "$relay_txn/rules.live" || die '新规则未通过监听检查。'
            if (( old_count == 0 )); then relay_boot on || die '无法设置中转自启。'; fi
        fi
    fi
    if [[ -f $relay_txn/history.live ]]; then
        mv -fT -- "$relay_txn/history.live" "$relay_conf/rules.previous"
    fi
    mv -fT -- "$relay_txn/rules.live" "$relay_conf/rules.tsv"
    relay_render "$relay_conf/rules.tsv" | cmp -s - "$relay_conf/config.toml" || die '新规则与生成配置不一致。'
    relay_finish_txn "$pending" || die '无法完成规则事务。'
    relay_tx_started=0; relay_txn=
    printf '规则已保存（%s 条启用）。\n' "$new_count"
}
relay_change_rule() {
    local op=$1 n=${2:-} existing state=1 bind lp host rp proto
    [[ $n =~ ^[A-Za-z0-9][A-Za-z0-9_-]{0,31}$ ]] || die '规则名限 1–32 位字母、数字、下划线或短横线。'
    if existing=$(relay_rule "$relay_conf/rules.tsv" "$n"); then
        [[ $op != add ]] || die '规则名已存在，请用 edit。'
        IFS=$'\t' read -r n state bind lp host rp proto <<< "$existing"
    else
        [[ $op == add ]] || die '找不到规则。'
    fi
    if [[ $op == add || $op == edit ]]; then
        [[ $# == 6 || $# == 7 ]] || die 'add/edit 需要 NAME BIND LPORT HOST RPORT [tcp|udp|both]。'
        bind=$(relay_unbracket "$3"); lp=$4; host=$(relay_unbracket "$5"); rp=$6; proto=${7:-tcp}
    else
        [[ $# == 2 ]] || die '这里只接受一条规则名。'
        case "$op" in enable) state=1 ;; disable) state=0 ;; esac
    fi
    if [[ $op != remove ]]; then
        [[ $bind == dual ]] || relay_ipv4 "$bind" || relay_ipv6 "$bind" || die '监听地址无效。'
        relay_port "$lp" && relay_port "$rp" && relay_host "$host" || die '目标地址或端口无效。'
        case "$proto" in tcp|udp|both) ;; *) die '协议无效。';; esac
    fi
    relay_work=$(mktemp -d "$relay_conf/.edit.XXXXXX")
    # Force string comparison: names "01" and "1" are distinct. Preserve order
    # so a no-op edit cannot reorder endpoints, restart Realm or replace history.
    local line=
    if [[ $op != remove ]]; then
        printf -v line '%s\t%s\t%s\t%s\t%s\t%s\t%s' "$n" "$state" "$bind" "$lp" "$host" "$rp" "$proto"
    fi
    awk -F '\t' -v name="$n" -v row="$line" '
        NR>2 && (":" $1)==(":" name) { if (row!="") print row; seen=1; next }
        {print}
        END {if (!seen && row!="") print row}
    ' "$relay_conf/rules.tsv" >"$relay_work/candidate"
    relay_apply "$relay_work/candidate"
}
relay_probe_tcp() {
    local host=$1 port=$2 mode=$3 addresses addr tries=0
    if relay_ipv4 "$host" || relay_ipv6 "$host" || [[ $mode == ipv4_and_ipv6 ]]; then
        timeout 6 /bin/bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$host" "$port" 2>/dev/null
        return
    fi
    if [[ $mode == ipv6_only ]]; then
        addresses=$(timeout 6 getent ahostsv6 "$host" 2>/dev/null | awk '$1 ~ /:/ && $1 !~ /^::ffff:/ && !seen[$1]++ {print $1}' || true)
    else
        addresses=$(timeout 6 getent ahostsv4 "$host" 2>/dev/null | awk '$1 !~ /:/ && !seen[$1]++ {print $1}' || true)
    fi
    while IFS= read -r addr; do
        [[ -n $addr ]] || continue
        if timeout 6 /bin/bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$addr" "$port" 2>/dev/null; then return 0; fi
        tries=$((tries+1))
        (( tries < 3 )) || break
    done <<< "$addresses"
    return 1
}
relay_check() {
    local n state bind lp host rp proto result fail=0 found=0 running=no relay_owner_unknown
    if relay_active; then running=yes; fi
    while IFS=$'\t' read -r n state bind lp host rp proto; do
        [[ $# == 0 || $1 == "$n" ]] || continue
        found=1
        printf '\n%s：%s → %s (%s)\n' "$n" "$(relay_endpoint "$bind" "$lp")" "$(relay_endpoint "$host" "$rp")" "$proto"
        if [[ $state != 1 ]]; then printf '规则已禁用。\n'; continue; fi
        for result in tcp udp; do
            [[ $result == "$proto" || $proto == both ]] || continue
            if [[ $running != yes ]]; then
                printf '  Realm 未运行，无法提供 %s/%s 中转。\n' "$result" "$lp"; fail=1
            elif ! relay_socket "$result" "$lp" realm; then
                printf '  未检测到 Realm 监听 %s/%s，请检查端口占用。\n' "$result" "$lp"; fail=1
            elif (( relay_owner_unknown )); then
                printf '  本机 %s/%s 有监听，系统未提供进程归属。\n' "$result" "$lp"
            else
                printf '  Realm 正在监听 %s/%s。\n' "$result" "$lp"
            fi
        done
        if [[ $proto != udp ]]; then
            if relay_probe_tcp "$host" "$rp" "$(relay_dns_mode "$relay_conf/rules.tsv")"; then
                printf '  目标 TCP 建连成功（非协议级验证）\n'
            else
                printf '  目标 TCP 建连失败；检查 DNS、地址族、路由和远端防火墙。\n'; fail=1
            fi
        fi
        [[ $proto == tcp ]] || printf '  UDP 不可仅凭 connect 判断可达性，需使用真实业务测试。\n'
    done < <(relay_rows "$relay_conf/rules.tsv")
    (( found )) || { if [[ $# == 0 ]]; then printf '还没有规则。\n'; else die '找不到规则。'; fi; }
    return "$fail"
}
relay_upgrade() {
    local cache=${1:-}
    relay_asset
    relay_work=$(mktemp -d "$relay_app/.upgrade.XXXXXX")
    relay_unpack "$cache" "$relay_work/new"
    if cmp -s "$relay_work/new" "$relay_app/realm"; then printf '当前已是脚本固定版本。\n'; return; fi
    relay_replace_binary "$relay_work/new"
}
relay_replace_binary() {
    local next=$1 pending=$relay_app/.pending-binary
    [[ ! -e $pending && ! -L $pending ]] || die '已有待恢复二进制事务。'
    relay_bin_txn=$(mktemp -d "$relay_app/.binary.XXXXXX")
    relay_snapshot "$relay_bin_txn" "$relay_app/realm" installed.prev
    relay_snapshot "$relay_bin_txn" "$relay_app/realm.previous" history.prev
    relay_snapshot_state "$relay_bin_txn"
    install -m 0755 "$next" "$relay_bin_txn/live"
    install -m 0755 "$relay_bin_txn/installed.prev" "$relay_bin_txn/history.live"
    mv -T -- "$relay_bin_txn" "$pending"
    relay_bin_txn=$pending
    relay_bin_tx=1
    relay_stop_barrier || die '不能确认 Realm 已停止。'
    mv -fT -- "$pending/live" "$relay_app/realm"
    if [[ -f $pending/resume ]]; then relay_start_checked "$relay_conf/rules.tsv" || die '新二进制启动失败。'; fi
    mv -fT -- "$pending/history.live" "$relay_app/realm.previous"
    "$relay_app/realm" --version
    relay_finish_txn "$pending" || die '无法完成二进制事务。'
    relay_bin_tx=0; relay_bin_txn=
}
relay_cleanup() {
    local rc=$?
    trap - EXIT
    set +e
    if (( relay_tx_started )); then
        [[ -d $relay_txn ]] && relay_restore_txn "$relay_txn" rules
    elif [[ -n $relay_txn ]]; then
        rm -rf -- "$relay_txn"
    fi
    if (( relay_bin_tx )); then
        [[ -d $relay_bin_txn ]] && relay_restore_txn "$relay_bin_txn" binary
    elif [[ -n ${relay_bin_txn:-} ]]; then
        rm -rf -- "$relay_bin_txn"
    fi
    if (( relay_installing )); then
        if (( relay_unit_created )); then relay_control stop >/dev/null 2>&1 || true; relay_remove_unit; fi
        rm -rf -- "$relay_app" "$relay_conf" "$relay_state"
        if (( relay_account )); then relay_delete_account; elif (( relay_group )); then delgroup "$relay_name"; fi
        warn '已清理本次失败的安装。'
    fi
    [[ -z $relay_work ]] || rm -rf -- "$relay_work"
    exit "$rc"
}
relay_ask() { printf '%s' "$1"; IFS= read -r relay_answer || exit 0; }
relay_confirm() { relay_ask "$1 [y/N]："; [[ $relay_answer == [Yy] ]]; }
relay_menu_run() {
    ui_run "Realm  /  $1" --relay "$@"
}

relay_pick() {
    local mode=$1 n state bind lp host rp proto i=0 tag
    local -a rows=() ids=() ui_info=('选择要操作的规则')
    relay_pick_name=
    if (( ! ui_full )); then
        if [[ $mode == check ]]; then relay_ask '规则名称（回车全部）：'
        else relay_ask '规则名称：'; fi
        relay_pick_name=$relay_answer
        return 0
    fi
    while IFS=$'\t' read -r n state bind lp host rp proto; do
        i=$((i+1))
        tag=停
        if [[ $state == 1 ]]; then tag=开; fi
        rows+=("$i|$n|$tag  $lp / $proto")
        ids+=("$n")
    done < <(relay_rows "$relay_conf/rules.tsv")
    if (( i == 0 )); then ui_message '还没有规则。'; return 1; fi
    if [[ $mode == check ]]; then rows=('a|检测全部规则' "${rows[@]}"); fi
    ui_menu "rules_$mode" 'Realm 规则' 返回 "${rows[@]}"
    if [[ $mode == check && $ui_choice == a ]]; then return 0; fi
    [[ $ui_choice =~ ^[1-9][0-9]{0,6}$ ]] && (( ui_choice <= i )) || return 1
    relay_pick_name=${ids[ui_choice-1]}
}

relay_prompt_rule() {
    local op=$1 n line state bind lp host rp proto
    if [[ $op == edit ]]; then
        if ! relay_pick edit; then return 0; fi
        n=$relay_pick_name
        line=$(relay_rule "$relay_conf/rules.tsv" "$n") || { ui_message '规则不存在。'; return; }
        IFS=$'\t' read -r n state bind lp host rp proto <<< "$line"
        ui_output "编辑规则  /  $n"
    else
        ui_output '添加规则'
        relay_ask '规则名称（字母/数字/下划线/短横线，回车取消）：'; n=$relay_answer
        [[ -n $n ]] || return 0
        [[ $n =~ ^[A-Za-z0-9][A-Za-z0-9_-]{0,31}$ ]] || { ui_message '规则名称无效。'; return; }
        bind=::; lp=15443; host=; rp=443; proto=tcp
        if command -v ip >/dev/null && ip -4 route show default | grep -q '^default'; then bind=0.0.0.0; fi
    fi
    relay_ask "监听地址（:: / 0.0.0.0 / dual / 本机 IP）[$bind]："; bind=${relay_answer:-$bind}
    relay_ask "监听端口 [$lp]："; lp=${relay_answer:-$lp}
    relay_ask "目标 IP 或域名${host:+ [$host]}："; host=${relay_answer:-$host}
    relay_ask "目标端口 [$rp]："; rp=${relay_answer:-$rp}
    relay_ask "协议（tcp/udp/both）[$proto]："; proto=${relay_answer:-$proto}
    printf '\n%s  %s → %s  (%s)\n' "$n" "$(relay_endpoint "$(relay_unbracket "$bind")" "$lp")" \
        "$(relay_endpoint "$(relay_unbracket "$host")" "$rp")" "$proto"
    if relay_confirm '保存规则？修改运行中的转发会短暂断开中转连接。'; then
        relay_menu_run "$op" "$n" "$bind" "$lp" "$host" "$rp" "$proto"
    fi
}

relay_tasks() {
    local -a ui_info=('仅操作 Realm 中转服务')
    local cache mode
    case "$1" in
        7)
            ui_menu relay_service '服务管理' 返回 '1|启动 Realm' '2|停止 Realm' '3|重启 Realm'
            case "$ui_choice" in
                1) relay_menu_run start ;;
                2) if ui_confirm '停止 Realm' '将断开所有中转连接'; then relay_menu_run stop; fi ;;
                3) if ui_confirm '重启 Realm' '将短暂断开中转连接'; then relay_menu_run restart; fi ;;
            esac ;;
        8)
            ui_menu relay_boot '开机自启' 返回 '1|开启|on' '2|关闭|off'
            case "$ui_choice" in
                1|on) relay_menu_run autostart on ;;
                2|off) relay_menu_run autostart off ;;
            esac ;;
        9)
            ui_menu relay_dns 'DNS 地址族' 返回 '1|自动|auto' '2|仅 IPv4|ipv4' '3|仅 IPv6|ipv6'
            case "$ui_choice" in
                1|auto) mode=auto ;; 2|ipv4) mode=ipv4 ;; 3|ipv6) mode=ipv6 ;; *) return 0 ;;
            esac
            if ui_confirm "DNS 改为 $mode" '可能短暂断开中转连接'; then relay_menu_run dns "$mode"; fi ;;
        11)
            ui_menu relay_backups '备份与恢复' 返回 '1|备份规则' '2|回滚上一份规则' '3|修复生成配置'
            case "$ui_choice" in
                1) relay_menu_run backup ;;
                2) if ui_confirm '恢复上一份规则' '可能短暂断开中转连接'; then relay_menu_run rollback; fi ;;
                3) relay_menu_run repair ;;
            esac ;;
        12)
            ui_menu relay_version 'Realm 版本管理' 返回 '1|更新 Realm' '2|回滚程序' '3|卸载 Realm'
            case "$ui_choice" in
                1)
                    ui_output '更新 Realm'
                    relay_ask '缓存目录（回车在线下载）：'; cache=$relay_answer
                    if relay_confirm '更新 Realm 到脚本固定版本？'; then relay_menu_run upgrade "$cache"; fi ;;
                2) if ui_confirm '回滚 Realm 程序' '可能短暂断开中转连接'; then relay_menu_run rollback-binary; fi ;;
                3) relay_menu_run uninstall ;;
            esac ;;
    esac
}

relay_menu() {
    local context=${1:-direct} op cache state boot dns count total label back=返回
    local -a ui_info extra=()
    [[ -t 0 ]] || die '交互菜单需要终端，请使用 --relay help 查看命令。'
    if [[ $context == home ]]; then
        extra=('n|Node 安装' "${tools[@]}")
        back=退出
    fi
    while true; do
        if ! relay_installed && relay_identity; then
            ui_info=('Realm 安装文件不完整；诊断与恢复可用')
            ui_menu relay_repair 'Realm 恢复' "$back" '1|状态' '2|日志' '3|停止' '4|修复生成配置' '5|回滚规则'
            case "$ui_choice" in
                1) relay_menu_run status ;; 2) relay_menu_run logs ;;
                3) if ui_confirm '停止 Realm' '将断开中转连接'; then relay_menu_run stop; fi ;;
                4) relay_menu_run repair ;; 5) relay_menu_run rollback ;;
                0) if [[ $context == home ]]; then exit 0; fi; return 0 ;;
            esac
            continue
        fi
        if ! relay_installed; then
            if [[ $context == home ]]; then return 0; fi
            ui_info=("Realm 未安装    $relay_init")
            if (( EUID != 0 )); then ui_info=('使用 root 查看和管理 Realm'); fi
            ui_menu relay_setup 'Realm 中转' "$back" '1|安装 Realm' '2|准备离线缓存'
            case "$ui_choice" in
                1)
                    ui_output '安装 Realm'
                    relay_ask '缓存目录（回车在线下载）：'; cache=$relay_answer
                    if relay_confirm '安装独立 Realm 中转服务（不安装或重启 Node）？'; then relay_menu_run install "$cache"; fi ;;
                2)
                    ui_output '准备离线缓存'
                    relay_ask '缓存输出目录 [./relay-cache]：'; cache=${relay_answer:-./relay-cache}
                    relay_ask '目标架构（amd64 / arm64，回车当前）：'; relay_menu_run prepare-cache "$cache" "$relay_answer" ;;
                0) return 0 ;;
                f) ;;
                *) ui_message '请选择菜单编号。' ;;
            esac
            continue
        fi
        state=已停止
        if relay_active; then state=运行中; fi
        if [[ $(relay_boot_state) == on ]]; then boot=开启; else boot=关闭; fi
        case "$(relay_dns_mode "$relay_conf/rules.tsv")" in
            ipv4_and_ipv6) dns=自动 ;; ipv4_only) dns=IPv4 ;; ipv6_only) dns=IPv6 ;; *) dns=异常 ;;
        esac
        count=$(relay_count "$relay_conf/rules.tsv")
        total=$(awk 'END {print NR-2}' "$relay_conf/rules.tsv")
        ui_info=("Realm $state    自启$boot" "规则 $count / $total 启用    DNS $dns" "$(hostname 2>/dev/null || printf VPS)    $relay_init")
        if (( ! ui_full )); then relay_list; fi
        ui_menu relay 'Realm 中转' "$back" \
            'l|规则列表|监听与目标' '1|添加规则' '2|编辑规则' '3|删除规则' '4|启用规则' '5|禁用规则' \
            '6|连通性检查|本机 / 目标' "7|服务管理|$state" "8|开机自启|$boot" \
            "9|DNS 地址族|$dns" '10|最近日志' '11|备份与恢复' '12|更新与卸载' "${extra[@]}"
        case "$ui_choice" in
            l) relay_menu_run status ;;
            1) relay_prompt_rule add ;;
            2) relay_prompt_rule edit ;;
            3|4|5)
                case "$ui_choice" in
                    3) op=remove; label=删除 ;; 4) op=enable; label=启用 ;; 5) op=disable; label=禁用 ;;
                esac
                if ! relay_pick "$op"; then continue; fi
                if [[ -n $relay_pick_name ]] && ui_confirm "$label规则  $relay_pick_name" '可能短暂断开中转连接'; then
                    relay_menu_run "$op" "$relay_pick_name"
                fi ;;
            6)
                if ! relay_pick check; then continue; fi
                if [[ -n $relay_pick_name ]]; then relay_menu_run check "$relay_pick_name"; else relay_menu_run check; fi ;;
            7|8|9|11|12) relay_tasks "$ui_choice" ;;
            10) relay_menu_run logs ;;
            n) if [[ $context == home ]]; then return 0; fi ;;
            i) if [[ $context == home ]]; then machine_page; fi ;;
            u) if [[ $context == home ]]; then update_from_menu; fi ;;
            0) if [[ $context == home ]]; then exit 0; fi; return 0 ;;
            f) ;;
            *) ui_message '请选择菜单编号。' ;;
        esac
    done
}

relay_paths() {
    relay_name=mzn-relay
    relay_marker='# Managed by mzn-relay installer.'
    relay_app=/opt/mzn-relay; relay_conf=/etc/mzn-relay; relay_state=/var/lib/mzn-relay
    relay_detect_init
}

relay_main() {
    local action=${1:-menu} dep mode rc
    if (( $# )); then shift; fi
    case "$action" in help|--help|-h) relay_help; return ;; prepare-cache)
        [[ $# -ge 1 && $# -le 2 && -n $1 ]] || die 'prepare-cache 需要目录和可选架构。'
        relay_prepare "$@"; return ;;
    esac
    relay_paths
    if [[ $action == menu || $action == --menu || $action == --plain ]]; then
        [[ $# == 0 ]] || die '中转菜单不接受额外参数。'
        if [[ $action == --plain ]]; then export MZN_PLAIN=1; fi
        trap ui_leave EXIT
        trap 'exit 130' INT
        trap 'exit 143' TERM
        ui_init
        relay_menu
        return
    fi
    case "$action" in
        status) [[ $# == 0 ]] || die 'status 无参数。'; relay_status; return ;;
        list) [[ $# == 0 ]] || die 'list 无参数。'; relay_identity && relay_owned_dir "$relay_conf" && relay_owned_file "$relay_conf/rules.tsv" || die '规则文件缺失或不是本脚本安装。'; relay_list; return ;;
    esac
    (( EUID == 0 )) || die '安装与修改中转需要 root。'
    [[ $relay_init != unknown ]] || die '需要运行中的 systemd、OpenRC（supervise-daemon）、runit 或 Debian 风格 SysVinit。'
    local -a deps=(flock stat)
    case "$action" in stop|logs) ;; *) deps+=(ss sha256sum tar gzip install getent timeout) ;; esac
    for dep in "${deps[@]}"; do
        command -v "$dep" >/dev/null || die "缺少 $dep。Debian/Ubuntu 可安装 iproute2 util-linux coreutils tar gzip；Alpine 可安装 iproute2 util-linux coreutils tar gzip。"
    done
    mkdir -p /run/lock
    exec 9>/run/lock/mzn-relay.lock
    flock -n 9 || die '已有中转维护操作正在运行。'
    relay_work=; relay_txn=; relay_bin_txn=; relay_tx_started=0; relay_bin_tx=0
    relay_installing=0; relay_account=0; relay_group=0; relay_unit_created=0
    trap relay_cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    if [[ $action == install ]]; then
        [[ $# -le 1 ]] || die 'install 只接受可选缓存目录。'
        relay_install "${1:-}"; return
    fi
    relay_identity || die '未确认本脚本安装身份；请检查现有文件。'
    case "$action" in
        stop)
            [[ $# == 0 ]] || die 'stop 无参数。'
            relay_keep_stopped
            relay_stop_barrier || die '不能确认中转已停止。'
            return 0 ;;
        logs)
            [[ $# == 0 ]] || die 'logs 无参数。'
            if [[ $relay_init == systemd ]]; then journalctl -u "$relay_name.service" -n 60 --no-pager
            else
                relay_owned_dir "$relay_state" && [[ -f $relay_state/relay.log && ! -L $relay_state/relay.log ]] ||
                    die '中转日志文件缺失或路径不安全。'
                tail -n 60 "$relay_state/relay.log"
            fi
            return ;;
        backup) [[ $# == 0 ]] || die 'backup 无参数。'; relay_pending_warning; relay_backup; return ;;
        check) relay_pending_warning ;;
        add|edit|enable|disable|remove|dns|start|restart|autostart|upgrade|rollback-binary|uninstall|rollback|repair)
            relay_owned_dir "$relay_conf" && relay_owned_dir "$relay_state" ||
                die '中转配置或状态目录不安全。'
            if [[ $action != repair ]] && relay_has_pending; then
                die '存在待恢复事务；请确认后使用 --relay repair。'
            fi ;;
        *) die '未知中转操作：请使用 --relay help。' ;;
    esac
    case "$action" in
        repair) ;; # Confirm before recovery/validation of potentially interrupted live files.
        rollback)
            relay_owned_file "$relay_app/realm" && [[ -x $relay_app/realm ]] &&
                relay_file_or_absent "$relay_conf/rules.tsv" && relay_file_or_absent "$relay_conf/config.toml" ||
                die '恢复所需安装标识、目录或二进制不完整。' ;;
        uninstall) relay_installed || die '未检测到完整的本脚本安装。' ;;
        edit|remove|disable)
            relay_installed || die '安装文件不完整；可使用 stop、logs、repair 或 rollback。'
            relay_validate "$relay_conf/rules.tsv" legacy ;;
        *) relay_installed || die '安装文件不完整；可使用 stop、logs、repair 或 rollback。'
           relay_validate "$relay_conf/rules.tsv" ;;
    esac
    case "$action" in
        add|edit|enable|disable|remove|dns|start|restart|autostart|upgrade|rollback-binary)
            relay_render "$relay_conf/rules.tsv" | cmp -s - "$relay_conf/config.toml" ||
                die '规则与生成的 config.toml 不一致。请检查后使用 --relay repair 由规则恢复，或 rollback 回滚。'
            ;;
        check)
            relay_render "$relay_conf/rules.tsv" | cmp -s - "$relay_conf/config.toml" ||
                warn '规则与生成配置不一致；下面仅按规则文件检查。'
            ;;
    esac
    case "$action" in
        add|edit|enable|disable|remove) relay_change_rule "$action" "$@" ;;
        dns)
            [[ $# == 1 ]] || die 'dns 需要 auto、ipv4 或 ipv6。'
            case "$1" in auto) mode=ipv4_and_ipv6 ;; ipv4) mode=ipv4_only ;; ipv6) mode=ipv6_only ;; *) die 'DNS 地址族无效。' ;; esac
            relay_work=$(mktemp -d "$relay_conf/.edit.XXXXXX")
            { printf '# mzn-relay rules v1\n# dns=%s\n' "$mode"; relay_rows "$relay_conf/rules.tsv"; } >"$relay_work/candidate"
            relay_apply "$relay_work/candidate" ;;
        check) [[ $# -le 1 ]] || die 'check 只接受可选规则名。'; relay_check "$@" ;;
        start|restart)
            [[ $# == 0 ]] || die '此操作无参数。'
            if [[ $action == start ]]; then
                if relay_running_intent; then
                    relay_wait "$relay_conf/rules.tsv" || die '服务运行或启动中，但监听检查失败。'
                    return
                else
                    rc=$?; (( rc == 1 )) || die '无法确认当前中转状态。'
                fi
            fi
            relay_stop_barrier || die '不能确认中转已停止。'
            if ! relay_start_checked "$relay_conf/rules.tsv"; then relay_stop_barrier || warn '未能确认中转停止。'; die '中转启动或监听检查失败。'; fi ;;
        autostart)
            [[ $# == 1 && ( $1 == on || $1 == off ) ]] || die 'autostart 需要 on/off。'
            if [[ $1 == on ]] && (( $(relay_count "$relay_conf/rules.tsv") == 0 )); then die '没有启用的规则，无法开启自启。'; fi
            relay_boot "$1" || die '未通过自启状态检查。' ;;
        rollback)
            [[ $# == 0 ]] || die 'rollback 无参数。'
            relay_owned_file "$relay_conf/rules.previous" || die '没有上一份规则。'
            relay_work=$(mktemp -d "$relay_conf/.edit.XXXXXX")
            cp -- "$relay_conf/rules.previous" "$relay_work/candidate"
            relay_apply "$relay_work/candidate" ;;
        repair)
            [[ $# == 0 && -t 0 ]] || die '修复须在交互式终端确认。'
            if relay_confirm '恢复待处理的旧事务（如有），备份并按当前规则重建配置？仅操作 Realm。'; then
                relay_recover_pending
                relay_owned_file "$relay_app/realm" && [[ -x $relay_app/realm ]] &&
                    relay_owned_file "$relay_conf/rules.tsv" && relay_file_or_absent "$relay_conf/config.toml" ||
                    die '恢复所需二进制、规则或生成配置不完整；规则缺失时可从可信上一份规则回滚。'
                relay_validate "$relay_conf/rules.tsv"
                relay_backup
                relay_work=$(mktemp -d "$relay_conf/.edit.XXXXXX")
                cp -- "$relay_conf/rules.tsv" "$relay_work/candidate"
                relay_apply "$relay_work/candidate"
            fi ;;
        upgrade) [[ $# -le 1 ]] || die 'upgrade 只接受可选缓存目录。'; relay_upgrade "${1:-}" ;;
        rollback-binary)
            [[ $# == 0 ]] || die 'rollback-binary 无参数。'
            [[ -x $relay_app/realm.previous && ! -L $relay_app/realm.previous ]] || die '没有上一版二进制。'
            relay_work=$(mktemp -d "$relay_app/.upgrade.XXXXXX")
            cp -p -- "$relay_app/realm.previous" "$relay_work/new"
            "$relay_work/new" --version || die '旧二进制不可执行。'
            relay_replace_binary "$relay_work/new" ;;
        uninstall)
            [[ $# == 0 && -t 0 ]] || die '卸载需要交互式终端确认。'
            if relay_confirm '备份配置并卸载本工具安装的 Realm？不会修改 Node。'; then
                relay_backup
                relay_stop_barrier || die '不能确认 Realm 已停止，保留文件。'
                relay_boot off || die '不能关闭开机自启，保留文件。'
                relay_remove_unit
                rm -rf -- "$relay_app" "$relay_conf" "$relay_state"
                relay_delete_account
                printf 'Realm 已卸载，备份保留。\n'
            fi ;;
        *) die '未知中转操作：请使用 --relay help。' ;;
    esac
}
