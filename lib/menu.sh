# shellcheck shell=bash
opposite() {
    case "$1" in
        on|true|1|yes) printf off ;;
        *) printf on ;;
    esac
}

# 每次操作重新检查节点、独立持锁并负责回滚，菜单等待输入期间释放锁。
run_menu_action() {
    if ! /bin/bash -- "$0" "$@"; then
        warn '操作未完成，请根据上方提示重试。'
    fi
}

ask_main_action() {
    printf '  R  Realm · 独立中转管理\n'
    if declare -F mzn_panel >/dev/null; then
        printf '  P  面板端 · 纯 IPv6 节点接入\n'
    fi
    if declare -F mzn_update >/dev/null; then
        if [[ -e $mzn_root/lib/main.sh || -e $mzn_root/.git ]]; then
            printf '  U  检查脚本更新     v%s（完整源码）\n' "$MZN_VERSION"
        else
            printf '  U  检查并更新脚本   v%s\n' "$MZN_VERSION"
        fi
    fi
    ask '选择操作：'
}

update_from_menu() {
    local before
    if ! declare -F mzn_update >/dev/null; then
        warn '单文件版请手动替换脚本。'
        return
    fi
    if [[ -e $mzn_root/lib/main.sh || -e $mzn_root/.git ]]; then
        run_menu_action --check-update
        return
    fi
    before=$(sha256sum <"$0")
    run_menu_action --update
    if [[ $(sha256sum <"$0") != "$before" ]]; then
        printf '正在重新打开新版菜单。\n'
        exec /bin/bash -- "$0"
    fi
}

choose_cache() {
    ask '输入已有缓存目录（回车保留，- 改用在线下载）：'
    case "$answer" in
        '') return ;;
        -) cache_dir= ;;
        *)
            if [[ -d $answer ]]; then
                cache_dir=$(cd -- "$answer" && pwd -P)
            else
                warn '缓存目录不存在。'
            fi
            ;;
    esac
}

prepare_from_menu() {
    local target
    ask '目标架构  1 amd64  2 arm64  0 返回：'
    case "$answer" in
        1) target=amd64 ;;
        2) target=arm64 ;;
        0|'') return ;;
        *) warn '架构选项无效。'; return ;;
    esac
    ask '缓存输出目录 [./node-cache]：'
    run_menu_action --prepare-cache "${answer:-./node-cache}" --target-arch "$target"
}

installation_menu() {
    local family=自动 mode=自动 options=()
    select_listen_hosts
    if [[ $service_host == :: ]]; then family=IPv6; else family=IPv4; fi
    if [[ -z $listen_family ]]; then family="自动（$family）"; else options+=("--$listen_family"); fi
    if (( lxc_mode )); then mode=开启; options+=(--lxc); fi
    if [[ -n $cache_dir ]]; then options+=(--cache-dir "$cache_dir"); fi
    printf '\n  当前机器未安装本脚本管理的 Node\n'
    printf '  1  安装 Node        2  环境预检\n'
    printf '  3  管理端口监听     %s\n' "$family"
    printf '  4  LXC 低配模式     %s\n' "$mode"
    printf '  5  开机自启         %s\n' "$(switch_label "$autostart_option")"
    printf '  6  DEBUG 日志       %s\n' "$(switch_label "$debug_option")"
    printf '  7  安装缓存         %s\n' "${cache_dir:-在线下载}"
    printf '  8  准备安装缓存     0  退出\n'
    ask_main_action
    case "$answer" in
        1) run_menu_action --install "${options[@]}" --autostart "$autostart_option" --debug "$debug_option" ;;
        2) run_menu_action --preflight "${options[@]}" ;;
        3)
            ask '管理端口监听  1 IPv4  2 IPv6  3 自动  0 返回：'
            case "$answer" in
                1) listen_family=ipv4 ;;
                2) listen_family=ipv6 ;;
                3) listen_family= ;;
                0|'') ;;
                *) warn '监听选项无效。' ;;
            esac
            ;;
        4)
            case "$virtualization" in
                lxc|lxc-libvirt) warn '已识别 LXC，安装时使用容器模式。' ;;
                *) lxc_mode=$((1 - lxc_mode)) ;;
            esac
            ;;
        5) autostart_option=$(opposite "$autostart_option") ;;
        6) debug_option=$(opposite "$debug_option") ;;
        7) choose_cache ;;
        8) prepare_from_menu ;;
        r|R) run_menu_action --relay ;;
        p|P) run_menu_action --panel ;;
        u|U) update_from_menu ;;
        0|q|Q) exit 0 ;;
        *) warn '请选择菜单中的编号。' ;;
    esac
}

switches_menu() {
    local boot debug target tcp swap
    while managed_install; do
        boot=$(autostart_state)
        debug=$(config_value DEBUG)
        printf '\n  功能开关  ·  选择编号切换\n'
        printf '  1  开机自启          %s\n' "$(switch_label "$boot")"
        printf '  2  DEBUG 日志        %s\n' "$(switch_label "$debug")"
        printf '  3  Xray 资源调优\n'
        if (( lxc_mode )); then
            printf '     LXC 模式下，BBR 和 Swap 由宿主机管理。\n'
        else
            tcp=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || printf 未知)
            swap=off
            if swap_active; then swap=on; fi
            printf '  4  TCP BBR           当前算法 %s\n' "$tcp"
            printf '  5  专用 Swap         %s\n' "$(switch_label "$swap")"
        fi
        printf '  0  返回主菜单\n'
        ask '选择功能：'
        case "$answer" in
            1)
                if [[ $boot == unknown ]]; then warn '无法确定开机状态，请先检查服务管理器。'; continue; fi
                run_menu_action --autostart "$(opposite "$boot")"
                ;;
            2)
                target=$(opposite "$debug")
                ask "$(switch_label "$target") DEBUG 会短暂启动或重启服务，继续？[y/N]："
                if [[ $answer == [Yy] ]]; then run_menu_action --debug "$target"; fi
                ;;
            3)
                awk '/^export GO/ {sub(/^export /,""); print "     " $0} /^unset GOMAXPROCS/ {print "     GOMAXPROCS=auto"}' "$xray_runner"
                ask '1 自动选档  2 手动配置  0 返回：'
                case "$answer" in
                    1) run_menu_action --tune ;;
                    2) run_menu_action --tune custom ;;
                esac
                ;;
            4|5)
                if (( lxc_mode )); then warn '此项由宿主机管理。'; continue; fi
                if [[ $answer == 5 ]]; then
                    run_menu_action --swap "$(opposite "$swap")"
                elif [[ $tcp == bbr ]]; then
                    run_menu_action --bbr off
                else
                    run_menu_action --bbr on
                fi
                ;;
            0|q|Q) return ;;
            *) warn '请选择菜单中的编号。' ;;
        esac
    done
}

versions_menu() {
    local options=() component
    printf '\n  1  升级 Node     2  升级 Xray\n  3  回滚 Node     4  回滚 Xray\n  5  回滚配置      0  返回\n'
    ask '选择操作：'
    case "$answer" in
        1|2)
            if [[ $answer == 1 ]]; then component=node; else component=xray; fi
            if [[ -n $cache_dir ]]; then options+=(--cache-dir "$cache_dir"); fi
            ask "升级 $component 会短暂启动或重启节点，继续？[y/N]："
            if [[ $answer == [Yy] ]]; then run_menu_action "--upgrade-$component" "${options[@]}"; fi
            ;;
        3|4|5)
            case "$answer" in 3) component=node ;; 4) component=xray ;; 5) component=config ;; esac
            ask "恢复上一版 $component 并检查服务？[y/N]："
            if [[ $answer == [Yy] ]]; then run_menu_action --rollback "$component"; fi
            ;;
        0|q|Q) return ;;
        *) warn '请选择菜单中的编号。' ;;
    esac
}

maintenance_menu() {
    local status=已停止 operation=启动 rest api
    if service_active; then status=运行中; operation=停止; fi
    printf '\n  Node %s  ·  %s  ·  自启%s  ·  DEBUG %s\n' \
        "$(current_node_version)" "$status" "$(switch_label "$(autostart_state)")" "$(switch_label "$(config_value DEBUG)")"
    rest=$(config_value SERVICE_HOST)
    api=$(config_value XRAY_API_HOST)
    printf '  REST  %s / %s  ·  API  %s / %s\n\n' "${rest:-0.0.0.0}" "$(config_value SERVICE_PORT)" \
        "${api:-0.0.0.0}" "$(config_value XRAY_API_PORT)"
    printf '  1  详细状态      2  最近日志\n  3  %s Node     4  重启并检查\n' "$operation"
    printf '  5  节点配置      6  功能开关\n  7  升级与回滚    8  备份配置\n  9  环境预检     10  卸载 Node\n  0  退出\n'
    ask_main_action
    case "$answer" in
        1) run_menu_action --status ;;
        2) run_menu_action --logs ;;
        3)
            if [[ $operation == 停止 ]]; then
                ask '停止 Node 会断开当前连接，继续？[y/N]：'
                if [[ $answer == [Yy] ]]; then run_menu_action --stop; fi
            else
                run_menu_action --start
            fi
            ;;
        4)
            ask '重启会短暂断开连接，继续？[y/N]：'
            if [[ $answer == [Yy] ]]; then run_menu_action --restart; fi
            ;;
        5) run_menu_action --settings ;;
        6) switches_menu ;;
        7) versions_menu ;;
        8) run_menu_action --backup ;;
        9)
            local checks=()
            if [[ -n $cache_dir ]]; then checks+=(--cache-dir "$cache_dir"); fi
            if [[ $rest == :: ]]; then checks+=(--ipv6); elif [[ $rest == 0.0.0.0 ]]; then checks+=(--ipv4); fi
            run_menu_action --preflight "${checks[@]}"
            ;;
        10) run_menu_action --uninstall ;;
        r|R) run_menu_action --relay ;;
        p|P) run_menu_action --panel ;;
        u|U) update_from_menu ;;
        0|q|Q) exit 0 ;;
        *) warn '请选择菜单中的编号。' ;;
    esac
}

main_menu() {
    autostart_option=on
    debug_option=off
    while true; do
        show_machine
        if ! runtime_ready; then warn '未检测到可用的服务管理器，安装前请先运行预检。'; fi
        if (( EUID != 0 )); then warn '安装和维护请使用 root 运行 sh mzn.sh。'; fi
        if managed_install; then
            maintenance_menu
        else
            installation_menu
        fi
    done
}
