# shellcheck shell=bash
if [[ ${1:-} == --plain ]]; then export MZN_PLAIN=1; shift; fi
# 独立中转入口不初始化 Node，也不获取 Node 的维护锁。
if [[ ${1:-} == --relay ]]; then
    shift
    mzn_load relay
    relay_main "$@"
    exit 0
fi
readonly node_commit=607cb4d2c94019219ab91a8df5eeed1ff49b1ecf
readonly node_baseline=v0.5.2
readonly node_hash=e68eac0678cb5ec7eef71ef6a9d4f3e5bd125c13020a8cc69c120e1b088692e9
readonly node_archive=marzban-node-v0.5.2.tar.gz
readonly node_url=https://codeload.github.com/Gozargah/Marzban-node/tar.gz/$node_commit
readonly xray_version=v26.10.31
readonly service=marzban-node-native.service
readonly rc_name=marzban-node-native
readonly service_user=mzb-node-native
readonly app_dir=/opt/marzban-node-native
readonly conf_dir=/etc/marzban-node-native
readonly state_dir=/var/lib/marzban-node-native
readonly swap_file=/var/lib/marzban-node-native.swap
readonly xray_runner=$app_dir/xray/xray-low-memory
readonly managed_marker='# Managed by marzban-node-native installer.'
readonly bbr_conf=/etc/sysctl.d/90-marzban-node-native-bbr.conf
readonly backup_dir=/var/backups/marzban-node-native

cache_dir=
cache_arch=
listen_family=
lxc_mode=0
autostart_option=
debug_option=
action=auto
auto_home=0
argument=
while (($#)); do
    case "$1" in
        --cache-dir)
            [[ $# -ge 2 && -d $2 && -z $cache_dir ]] || die '--cache-dir 后需要一个已存在的目录。'
            cache_dir=$(cd -- "$2" && pwd -P)
            shift
            ;;
        --target-arch)
            [[ $# -ge 2 && -z $cache_arch && ( $2 == amd64 || $2 == arm64 ) ]] || die '--target-arch 需要 amd64 或 arm64。'
            cache_arch=$2
            shift
            ;;
        --ipv4|--ipv6)
            [[ -z $listen_family ]] || die '每次只能选择一个监听地址族。'
            listen_family=${1#--}
            ;;
        --lxc) lxc_mode=1 ;;
        --autostart|--debug)
            [[ $# -ge 2 && ( $2 == on || $2 == off ) ]] || die "$1 后填写 on 或 off。"
            if [[ $1 == --autostart ]]; then
                [[ -z $autostart_option ]] || die '开机自启选项重复。'
                autostart_option=$2
            else
                [[ -z $debug_option ]] || die 'DEBUG 选项重复。'
                debug_option=$2
            fi
            shift
            ;;
        --menu|--install|--preflight|--prepare-cache|--status|--logs|--start|--stop|--restart|--configure|--settings|--set-panel-cert|--upgrade-node|--upgrade-xray|--rollback|--backup|--uninstall|--tune|--bbr|--swap)
            [[ $action == auto ]] || die '每次只能选择一个操作。'
            action=${1#--}
            case "$action" in
                prepare-cache)
                    [[ $# -ge 2 && -n $2 && $2 != --* ]] || die '--prepare-cache 后需要输出目录。'
                    argument=$2
                    shift
                    ;;
                set-panel-cert|upgrade-node|upgrade-xray|rollback|tune|bbr|swap)
                    if [[ $# -ge 2 && $2 != --* ]]; then argument=$2; shift; fi
                    ;;
            esac
            ;;
        *) die '参数无效，用 --help 查看用法。' ;;
    esac
    shift
done

if [[ -n $autostart_option || -n $debug_option ]]; then
    case "$action" in
        install) ;;
        auto)
            [[ -z $autostart_option || -z $debug_option ]] || die '已安装的节点每次更改一个开关。'
            if [[ -n $autostart_option ]]; then action=autostart; else action=debug; fi
            ;;
        *) die '开关参数可单独使用，或与 --install 一同使用。' ;;
    esac
fi
case "$action" in
    auto) action=menu; auto_home=1 ;;
    tune) [[ -z $argument || $argument == custom ]] || die '--tune 可选参数为 custom。' ;;
    bbr|swap)
        if [[ $action == bbr && -z $argument ]]; then argument=on; fi
        [[ $argument == on || $argument == off ]] || die "--$action 后填写 on 或 off。"
        ;;
esac
if [[ -n $listen_family ]]; then
    case "$action" in
        menu|install|configure|preflight) ;;
        *) die '--ipv6 或 --ipv4 可用于菜单、安装、配置或预检。' ;;
    esac
fi
if [[ $action == prepare-cache ]]; then
    [[ -z $cache_dir ]] || die '--prepare-cache 的参数就是输出目录。'
else
    [[ -z $cache_arch ]] || die '--target-arch 仅用于 --prepare-cache。'
    ID=linux
    VERSION_ID=
    if [[ -r /etc/os-release ]]; then
        . /etc/os-release
    elif [[ -r /usr/lib/os-release ]]; then
        . /usr/lib/os-release
    fi
    pkg_manager=manual
    for candidate in apk apt-get dnf microdnf yum zypper pacman xbps-install emerge; do
        if command -v "$candidate" >/dev/null; then pkg_manager=$candidate; break; fi
    done
    init=unknown
    service_file=/etc/init.d/$rc_name
    logs_command="tail -f $state_dir/node.log"
    if [[ $(</proc/1/comm) == systemd ]] && command -v systemctl >/dev/null; then
        init=systemd
        service_file=/etc/systemd/system/$service
        restart_command="systemctl restart $service"
        status_command="systemctl status $service"
        logs_command="journalctl -fu $service"
    elif [[ -s /run/openrc/softlevel ]] && command -v rc-service >/dev/null; then
        init=openrc
        restart_command="rc-service $rc_name restart"
        status_command="rc-service $rc_name status"
    elif [[ -d /var/service ]] && command -v sv >/dev/null && command -v chpst >/dev/null; then
        init=runit
        service_file=/etc/sv/$rc_name/run
        restart_command="sv restart /var/service/$rc_name"
        status_command="sv status /var/service/$rc_name"
    elif [[ $(</proc/1/comm) == init && -d /etc/init.d ]] &&
         command -v update-rc.d >/dev/null && command -v start-stop-daemon >/dev/null; then
        init=sysv
        restart_command="$service_file restart"
        status_command="$service_file status"
    fi
fi

case "${cache_arch:-$(uname -m)}" in
    amd64|x86_64)
        xray_archive=Xray-linux-64.zip
        xray_hash=e4bd9119f50ae7c41658b1abd0679ae06f98bd864a2907ff33f2f2cf7081b214
        python_arch=x86_64
        python_hash=ce4f6d0a6cfdb3bed6e44c2f9affd85943c76a42e25ad3a259002f31d6fb8a20
        ;;
    arm64|aarch64)
        xray_archive=Xray-linux-arm64-v8a.zip
        xray_hash=1811c8f1da0c3b6dc707ebaf1c8390e987ba39859a8f0a7aadd8526157f2ec8d
        python_arch=aarch64
        python_hash=bb4b6392670c5d3f93876996fcaa19858a4a413a0c7720144c18b0d6f1f0db2d
        ;;
    *)
        python_arch=$(uname -m)
        xray_archive=
        if [[ $action != menu && $action != preflight ]]; then
            die "当前架构 $python_arch 缺少已校验的安装包。支持 amd64 和 arm64。"
        fi
        ;;
esac
readonly xray_url=https://github.com/XTLS/Xray-core/releases/download/$xray_version/$xray_archive

stage=
apt_stage=
generation=
transaction=
swap_tmp=
runner_tmp=
bbr_tmp=
bbr_previous_cc=
bbr_previous_qdisc=
created_app=0
created_user=0
created_group=0
created_conf=0
created_unit=0
created_state=0
cleanup() {
    local rc=$?
    trap - EXIT ERR
    set +e
    ui_leave
    if (( rc != 0 )); then
        if [[ -n $transaction ]]; then restore_transaction "$transaction"; fi
        if (( created_unit )); then
            remove_service >/dev/null 2>&1
        fi
        if (( created_app )); then rm -rf -- "$app_dir"; fi
        if (( created_conf )); then rm -rf -- "$conf_dir"; fi
        if (( created_state )); then rm -rf -- "$state_dir"; fi
        if (( created_user )); then
            remove_account
        fi
        if (( created_group )); then delgroup "$service_user" 2>/dev/null; fi
    fi
    if [[ -n $generation && -z $transaction && $(readlink "$app_dir/app") != "$generation/app" ]]; then
        rm -rf -- "$generation"
    fi
    if [[ -n $stage ]]; then rm -rf -- "$stage"; fi
    if [[ -n $apt_stage ]]; then rm -rf -- "$apt_stage"; fi
    if [[ -n $swap_tmp ]]; then rm -f -- "$swap_tmp"; fi
    if [[ -n $runner_tmp ]]; then rm -f -- "$runner_tmp"; fi
    if [[ -n $bbr_tmp ]]; then rm -f -- "$bbr_tmp"; fi
    if [[ -n $bbr_previous_cc || -n $bbr_previous_qdisc ]]; then rollback_bbr; fi
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'printf "操作失败（%s 第 %s 行），请查看上方报错。\n" "${BASH_SOURCE[0]##*/}" "$LINENO" >&2' ERR

mzn_load machine
case "$action" in
    menu) mzn_load menu ;;
    preflight) mzn_load downloads ;;
    prepare-cache) mzn_load downloads wheels ;;
    bbr|swap) ;;
    *)
        mzn_load services lifecycle
        case "$action" in
            install)
                # 新装同时缓存常用维护模块，断网时仍可管理服务、配置和备份。
                mzn_load menu settings downloads runtime wheels
                case "$pkg_manager" in
                    apt-get) mzn_load packages-apt ;;
                    apk) mzn_load packages-apk ;;
                    *) mzn_load packages-other ;;
                esac
                ;;
            configure|settings|debug|set-panel-cert|tune) mzn_load settings ;;
            upgrade-node) mzn_load downloads upgrade runtime wheels ;;
            upgrade-xray) mzn_load downloads upgrade ;;
        esac
        ;;
esac

if [[ $action == prepare-cache ]]; then
    prepare_cache
    exit 0
fi
detect_lxc
if [[ $action == bbr || $action == swap ]]; then
    (( ! lxc_mode )) || die 'LXC 模式下由宿主机管理 BBR 和 Swap。'
    mzn_load network
elif [[ $action == install ]] && (( ! lxc_mode )); then
    mzn_load network
fi
if [[ $action == menu ]]; then
    main_menu
    exit 0
fi
if [[ $action == preflight ]]; then
    show_preflight
    exit 0
fi
[[ $EUID -eq 0 ]] || die '请使用 sudo bash 或 root 运行。'
runtime_ready || die '需要正在运行的 systemd、OpenRC、runit 或带 update-rc.d 的 SysVinit。'
if ! command -v flock >/dev/null; then
    case "$pkg_manager" in
        apk) apk add --no-cache flock ;;
        apt-get) apt-get install -y --no-install-recommends util-linux ;;
        dnf|microdnf|yum) "$pkg_manager" -y install util-linux ;;
        pacman) pacman -S --needed --noconfirm util-linux ;;
        zypper) zypper --non-interactive install --no-recommends util-linux ;;
        xbps-install) xbps-install -Sy util-linux ;;
        emerge) emerge --noreplace sys-apps/util-linux ;;
    esac
    command -v flock >/dev/null || die '需要 flock，请安装 util-linux。'
fi
mkdir -p /run/lock
exec 9>/run/lock/marzban-node-native.lock
flock -n 9 || die '已有另一个节点维护进程正在运行。'

if [[ $action != install && $action != bbr && $action != swap ]]; then
    managed_install || die '未找到此脚本安装的原生节点。'
    recover_pending_changes
    # Keep logs and stop available when the runtime files need repair.
    if [[ $action != logs && $action != stop ]]; then
        [[ -f $conf_dir/node.env && ! -L $conf_dir/node.env && -f $conf_dir/panel.pem &&
            ! -L $conf_dir/panel.pem && -x $xray_runner ]] || die '原生节点配置或 Xray 文件不完整，可用 --logs 排查。'
    fi
    case "$action" in
        status) show_status; exit 0 ;;
        logs) show_service_logs; exit 0 ;;
        autostart) set_autostart "$autostart_option"; exit 0 ;;
        stop)
            if service_active; then service_control stop; fi
            if service_active; then die '节点仍在运行，请检查服务日志。'; fi
            printf '节点已停止。\n'
            exit 0
            ;;
        backup) save_backup; exit 0 ;;
        uninstall) uninstall_node; exit 0 ;;
        tune) ;;
        *)
            make_stage
            case "$action" in
                start|restart)
                    read_node_endpoints
                    if [[ $action == restart ]] || ! service_active; then service_control "$action"; fi
                    check_ready || die '服务未通过本机 REST/TLS 检查。'
                    printf '节点正在运行，本机 REST/TLS 已通过检查。\n'
                    ;;
                configure|set-panel-cert|settings|debug) configure_node ;;
                upgrade-node|upgrade-xray)
                    if [[ -z $argument && -t 0 ]]; then
                        ask '版本号（回车获取 GitHub 最新正式版）：'
                        argument=$answer
                    fi
                    if [[ $action == upgrade-node ]]; then upgrade_node; else upgrade_xray; fi
                    ;;
                rollback) rollback_component ;;
            esac
            exit 0
            ;;
    esac
fi

if [[ $action == bbr || $action == swap ]]; then
    if [[ $action == swap ]]; then
        detect_resources
        if [[ $argument == on ]]; then enable_low_memory_swap; else disable_managed_swap; fi
        exit 0
    fi
    if [[ $argument == off ]]; then disable_bbr; exit 0; fi
    ask '配置本机 TCP BBR 和默认 fq？[y/N]：'
    if [[ $answer == [Yy] ]]; then
        if ! enable_bbr; then exit 1; fi
    fi
    exit 0
fi

detect_resources
print_resource_plan
if [[ $action == tune ]]; then
    [[ -f $service_file && -f $xray_runner && ! -L $xray_runner ]] || die '未找到此脚本安装的原生节点。'
    grep -qxF "XRAY_EXECUTABLE_PATH=$xray_runner" "$conf_dir/node.env" ||
        die '节点的 Xray 启动路径已修改，请在实际使用的启动配置中调参。'
    legacy_runner=$(printf '%s\n' '#!/bin/sh' \
        'GOMAXPROCS=1 GOMEMLIMIT=64MiB GOGC=65 exec /opt/marzban-node-native/xray/xray "$@"')
    if ! grep -qxF "$managed_marker" "$xray_runner" && [[ $(<"$xray_runner") != "$legacy_runner" ]]; then
        die '节点已有自定义 Xray 包装程序，请检查其参数。'
    fi
    if [[ $argument == custom ]]; then read_tuning; fi
    write_xray_runner
    printf '已保存 Xray 参数，下次 Xray 启动时生效。\n'
    printf '手动重启节点：%s\n' "$restart_command"
    exit 0
fi

mzn_load install
