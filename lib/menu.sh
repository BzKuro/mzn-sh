# shellcheck shell=bash
opposite() {
    case "$1" in
        on|true|1|yes) printf off ;;
        *) printf on ;;
    esac
}

# Each maintenance command acquires its own lock. Never hold it at the dashboard.
menu_tools() {
    tools=('i|系统信息|CPU / 内存 / 网络')
    if declare -F mzn_update >/dev/null; then
        if [[ -e $mzn_root/lib/main.sh || -e $mzn_root/.git ]]; then
            tools+=('u|检查脚本更新|完整源码')
        else
            tools+=('u|更新管理脚本|保留旧入口')
        fi
    fi
}

update_from_menu() {
    local before
    if ! declare -F mzn_update >/dev/null; then
        ui_message '单文件版请手动替换脚本。'
        return
    fi
    if [[ -e $mzn_root/lib/main.sh || -e $mzn_root/.git ]]; then
        ui_run '检查脚本更新' --check-update
        return
    fi
    before=$(sha256sum <"$0")
    ui_run '更新管理脚本' --update
    if [[ $(sha256sum <"$0") != "$before" ]]; then
        exec /bin/bash -- "$0"
    fi
}

machine_page() {
    ui_output '系统信息'
    show_machine
    ui_pause
}

choose_cache() {
    ui_output '安装缓存'
    ask '输入已有缓存目录（回车保留，- 改用在线下载）：'
    case "$answer" in
        '') return ;;
        -) cache_dir= ;;
        *)
            if [[ -d $answer ]]; then
                cache_dir=$(cd -- "$answer" && pwd -P)
            else
                ui_message '缓存目录不存在。'
            fi
            ;;
    esac
}

prepare_from_menu() {
    local target
    local -a ui_info=('按目标 VPS 的架构准备下载')
    ui_menu cache '安装缓存' 返回 '1|amd64|x86_64' '2|arm64|aarch64'
    case "$ui_choice" in
        1) target=amd64 ;;
        2) target=arm64 ;;
        0) return ;;
        *) ui_message '架构选项无效。'; return ;;
    esac
    ui_output '安装缓存'
    ask '缓存输出目录 [./node-cache]：'
    ui_run '准备安装缓存' --prepare-cache "${answer:-./node-cache}" --target-arch "$target"
}

installation_menu() {
    local family mode=自动 options=()
    select_listen_hosts
    if [[ $service_host == :: ]]; then family=IPv6; else family=IPv4; fi
    if [[ -z $listen_family ]]; then family="自动 / $family"; else options+=("--$listen_family"); fi
    if (( lxc_mode )); then mode=开启; options+=(--lxc); fi
    if [[ -n $cache_dir ]]; then options+=(--cache-dir "$cache_dir"); fi
    ui_info+=("Node 未安装    Realm $relay_brief" "$summary")
    if ! runtime_ready; then ui_info+=('未检测到服务管理器，请先预检'); fi
    if (( EUID != 0 )); then ui_info+=('安装和维护需要 root'); fi
    ui_menu setup 'Node 安装' 退出 \
        "1|安装 Node|$node_baseline" '2|环境预检' "3|管理端口监听|$family" \
        "4|LXC 低配模式|$mode" "5|开机自启|$(switch_label "$autostart_option")" \
        "6|DEBUG 日志|$(switch_label "$debug_option")" "7|安装缓存|${cache_dir:-在线下载}" \
        '8|准备安装缓存' "r|Realm 中转|$relay_brief" "${tools[@]}"
    case "$ui_choice" in
        1) ui_run '安装 Node' --install "${options[@]}" --autostart "$autostart_option" --debug "$debug_option" ;;
        2) ui_run '环境预检' --preflight "${options[@]}" ;;
        3) listen_menu setup ;;
        4)
            case "$virtualization" in
                lxc|lxc-libvirt) ui_message '已识别 LXC，安装时使用容器模式。' ;;
                *) lxc_mode=$((1 - lxc_mode)) ;;
            esac
            ;;
        5) autostart_option=$(opposite "$autostart_option") ;;
        6) debug_option=$(opposite "$debug_option") ;;
        7) choose_cache ;;
        8) prepare_from_menu ;;
        *) node_common ;;
    esac
}

node_common() {
    case "$ui_choice" in
        i) machine_page ;;
        r) ui_run 'Realm 中转' --relay ;;
        u) update_from_menu ;;
        f) ;;
        0) exit 0 ;;
        *) ui_message '请选择菜单中的编号。' ;;
    esac
}

tuning_menu() {
    local -a ui_info=('下次 Xray 启动时生效')
    local line
    while IFS= read -r line; do ui_info+=("$line"); done < <(
        awk '/^export GO/ {sub(/^export /,""); print} /^unset GOMAXPROCS/ {print "GOMAXPROCS=auto"}' "$xray_runner")
    ui_menu tune 'Xray 资源调优' 返回 '1|自动选档' '2|手动配置'
    case "$ui_choice" in
        1) ui_run '自动调优' --tune ;;
        2) ui_run '手动配置' --tune custom ;;
    esac
}

switches_menu() {
    local boot debug target tcp swap
    local -a entries ui_info
    while managed_install; do
        boot=$(autostart_state)
        debug=$(config_value DEBUG)
        ui_info=('Node 运行设置')
        entries=("1|开机自启|$(switch_label "$boot")" "2|DEBUG 日志|$(switch_label "$debug")" '3|Xray 资源调优')
        if (( lxc_mode )); then
            ui_info+=('LXC 的 BBR 和 Swap 由宿主机管理')
        else
            tcp=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || printf 未知)
            swap=off
            if swap_active; then swap=on; fi
            entries+=("4|TCP BBR|$tcp" "5|专用 Swap|$(switch_label "$swap")")
        fi
        ui_menu switches '功能开关' 返回 "${entries[@]}"
        case "$ui_choice" in
            1)
                if [[ $boot == unknown ]]; then ui_message '无法确定开机状态，请先检查服务管理器。'; continue; fi
                ui_run '开机自启' --autostart "$(opposite "$boot")" ;;
            2)
                target=$(opposite "$debug")
                if ui_confirm "$(switch_label "$target") DEBUG 日志" '将短暂启动或重启服务'; then
                    ui_run 'DEBUG 日志' --debug "$target"
                fi ;;
            3) tuning_menu ;;
            4|5)
                if (( lxc_mode )); then ui_message '此项由宿主机管理。'; continue; fi
                if [[ $ui_choice == 5 ]]; then
                    ui_run '专用 Swap' --swap "$(opposite "$swap")"
                elif [[ $tcp == bbr ]]; then
                    ui_run 'TCP BBR' --bbr off
                else
                    ui_run 'TCP BBR' --bbr on
                fi ;;
            f) ;;
            0) return ;;
            *) ui_message '请选择菜单中的编号。' ;;
        esac
    done
}

versions_menu() {
    local options=() component
    local -a ui_info=("Node  $(current_node_version)" '升级和回滚会短暂中断连接')
    ui_menu versions '升级与回滚' 返回 '1|升级 Node' '2|升级 Xray' '3|回滚 Node' '4|回滚 Xray' '5|回滚配置'
    case "$ui_choice" in
        1|2)
            if [[ $ui_choice == 1 ]]; then component=node; else component=xray; fi
            if [[ -n $cache_dir ]]; then options+=(--cache-dir "$cache_dir"); fi
            if ui_confirm "升级 $component" '将短暂启动或重启节点'; then
                ui_run "升级 $component" "--upgrade-$component" "${options[@]}"
            fi ;;
        3|4|5)
            case "$ui_choice" in 3) component=node ;; 4) component=xray ;; 5) component=config ;; esac
            if ui_confirm "恢复上一版 $component" '将短暂启动或重启节点'; then
                ui_run '恢复并检查' --rollback "$component"
            fi ;;
        0) return ;;
        *) ui_message '请选择菜单中的编号。' ;;
    esac
}

maintenance_menu() {
    local status=已停止 operation=启动 rest api api_state=未知 port rest_port version boot
    if service_active; then status=运行中; operation=停止; fi
    version=$(current_node_version)
    boot=$(switch_label "$(autostart_state)")
    ui_info+=("Node $status    $version    自启$boot")
    rest=
    if [[ -r $conf_dir/node.env && ! -L $conf_dir/node.env ]]; then
        rest=$(config_value SERVICE_HOST); rest=${rest//\"/}
        api=$(config_value XRAY_API_HOST); api=${api//\"/}
        port=$(config_value XRAY_API_PORT); rest_port=$(config_value SERVICE_PORT)
        if [[ $port =~ ^[1-9][0-9]{0,4}$ ]] && (( port <= 65535 )); then
            if port_taken "$port"; then api_state=已监听; elif [[ $? == 1 ]]; then api_state=未监听; fi
        fi
        ui_info+=("REST ${rest_port:-?}    Xray API ${port:-?} $api_state" "Realm $relay_brief    DEBUG $(switch_label "$(config_value DEBUG)")")
        if (( ! ui_full )); then printf '  REST %s / API %s\n' "${rest:-0.0.0.0}" "${api:-0.0.0.0}"; fi
    else
        ui_info+=('配置异常，请检查 node.env')
    fi
    ui_info+=("$summary")
    ui_menu node 'Node 维护' 退出 \
        '1|状态与证书|REST / TLS' '2|最近日志' "3|$operation Node" '4|重启并检查' \
        '5|节点配置|监听 / 端口 / Tag' '6|功能开关' '7|升级与回滚' '8|备份配置' \
        '9|环境预检' '10|卸载 Node' "r|Realm 中转|$relay_brief" "${tools[@]}"
    case "$ui_choice" in
        1) ui_run '状态与证书' --status ;;
        2) ui_run '最近日志' --logs ;;
        3)
            if [[ $operation == 停止 ]]; then
                if ui_confirm '停止 Node' '将断开当前连接'; then ui_run '停止 Node' --stop; fi
            else
                ui_run '启动 Node' --start
            fi ;;
        4)
            if ui_confirm '重启 Node 并检查' '将短暂断开当前连接'; then ui_run '重启并检查' --restart; fi ;;
        5) ui_run '节点配置' --settings ;;
        6) switches_menu ;;
        7) versions_menu ;;
        8) ui_run '备份配置' --backup ;;
        9)
            local checks=()
            if [[ -n $cache_dir ]]; then checks+=(--cache-dir "$cache_dir"); fi
            if [[ $rest == :: ]]; then checks+=(--ipv6); elif [[ $rest == 0.0.0.0 ]]; then checks+=(--ipv4); fi
            ui_run '环境预检' --preflight "${checks[@]}" ;;
        10) ui_run '卸载 Node' --uninstall ;;
        *) node_common ;;
    esac
}

# Reuse the local service manager on mixed hosts. A missing or outdated Realm
# module must not prevent offline maintenance of an otherwise healthy Node.
menu_relay_status() {
    if [[ ! -f /opt/mzn-relay/managed || -L /opt/mzn-relay/managed || ! -x /opt/mzn-relay/realm ]] ||
       ! grep -qxF '# Managed by mzn-relay installer.' /opt/mzn-relay/managed 2>/dev/null; then
        relay_brief=未安装
    elif [[ $init == unknown ]]; then
        relay_brief=已安装
    elif init_service_active mzn-relay mzn-relay.service /etc/init.d/mzn-relay; then
        relay_brief=运行中
    else
        relay_brief=已停止
    fi
}

main_menu() {
    local summary host relay_brief
    local -a ui_info tools
    ui_init
    menu_tools
    autostart_option=on
    debug_option=off
    host=$(hostname 2>/dev/null || printf VPS)
    menu_relay_status
    if [[ $relay_brief != 未安装 && ${auto_home:-0} == 1 ]] && (( EUID == 0 )) && ! managed_install; then
        mzn_load relay
        relay_paths
        if relay_installed; then relay_menu home; fi
    fi
    while true; do
        if (( ! ui_full )); then show_machine; else detect_resources; fi
        summary="$cpu_count CPU    $((mem_kb/1024)) MiB    $python_arch"
        if (( ui_full && ui_width >= 62 && available_kb >= 0 )); then
            summary+="    $memory_label $((available_kb/1024)) MiB"
        fi
        ui_info=("$host    $ID $VERSION_ID    $init")
        menu_relay_status
        if managed_install; then maintenance_menu; else installation_menu; fi
    done
}
