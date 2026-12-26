# shellcheck shell=bash
read_port() {
    local label=$1 default=$2 other=$3 minimum=1
    if (( lxc_mode )) || [[ $init != systemd && -z $other ]]; then
        minimum=1024
        if [[ -r /proc/sys/net/ipv4/ip_unprivileged_port_start ]]; then
            minimum=$(</proc/sys/net/ipv4/ip_unprivileged_port_start)
        fi
        if (( minimum < 1 )); then minimum=1; fi
    fi
    while true; do
        ask "$label [$default]："
        port=${answer:-$default}
        if [[ ! $port =~ ^[1-9][0-9]{0,4}$ ]] || (( port > 65535 )) ||
           { (( port < minimum )) && [[ $port != "$default" || $action == install ]]; }; then
            warn "请输入 $minimum–65535 的端口。"
        elif [[ $port == "$other" ]] || { [[ $port != "${existing_service_port:-}" && $port != "${existing_api_port:-}" ]] && port_taken "$port"; }; then
            warn '端口已被占用或与另一个管理端口重复。'
        else
            return 0
        fi
    done
}

read_panel_cert() {
    local line answer=${1:-}
    if [[ -z $answer ]]; then
        ask '面板证书 PEM 路径（回车后直接粘贴）：'
    fi
    if [[ -n $answer ]]; then
        [[ -f $answer && -r $answer ]] || die '证书文件不存在或不可读。'
        [[ $(stat -Lc %s -- "$answer") -le 65536 ]] || die '证书文件过大。'
        cp -- "$answer" "$stage/panel-input.pem"
        return
    fi
    printf '请粘贴从 BEGIN CERTIFICATE 到 END CERTIFICATE 的整段内容。\n' >&8
    while IFS= read -r line <&8; do
        line=${line%$'\r'}
        printf '%s\n' "$line" >>"$stage/panel-input.pem"
        [[ $line == '-----END CERTIFICATE-----' ]] && return
        [[ $(stat -c %s "$stage/panel-input.pem") -le 65536 ]] || die '证书内容过大。'
    done
    die '证书粘贴不完整。'
}

validate_panel_cert() {
    awk '
        { sub(/\r$/, "") }
        /^[[:space:]]*$/ { next }
        /^-----BEGIN CERTIFICATE-----$/ { if (state != 0) exit 1; state = 1; next }
        /^-----END CERTIFICATE-----$/ { if (state != 1) exit 1; state = 2; next }
        { if (state != 1 || $0 !~ /^[A-Za-z0-9+\/=]+$/) exit 1 }
        END { if (state != 2) exit 1 }
    ' "$stage/panel-input.pem" || die '请输入面板「显示证书」中的完整 CERTIFICATE PEM。'
    openssl x509 -in "$stage/panel-input.pem" -out "$stage/panel.pem" ||
        die '无法解析面板证书。'
    openssl verify -purpose sslclient -partial_chain -trusted "$stage/panel.pem" "$stage/panel.pem" ||
        die '面板证书无法用于客户端认证，请检查证书和服务器时间。'
}

check_inbounds() {
    [[ $1 != *'"'* && $1 != *\\* && $1 != *$'\r'* && $1 != *$'\n'* ]] ||
        die '入站 Tag 中不能含双引号、反斜杠或换行。'
}

rewrite_node_env() {
    local dest=$1 old_line key
    local -A values=(
        [SERVICE_PORT]="$service_port" [XRAY_API_PORT]="$api_port"
        [INBOUNDS]="\"$inbounds\"" [DEBUG]="$debug"
    )
    if [[ -n $listen_family ]]; then
        values[SERVICE_HOST]=$service_host
        values[XRAY_API_HOST]=$api_host
    fi
    while IFS= read -r old_line || [[ -n $old_line ]]; do
        key=${old_line%%=*}
        case "$key" in
            SERVICE_HOST|XRAY_API_HOST)
                if [[ -z $listen_family ]]; then
                    printf '%s\n' "$old_line"
                    continue
                fi
                ;;
            SERVICE_PORT|XRAY_API_PORT|INBOUNDS|DEBUG) ;;
            *) printf '%s\n' "$old_line"; continue ;;
        esac
        if [[ ${values[$key]+present} ]]; then
            printf '%s=%s\n' "$key" "${values[$key]}"
            unset 'values[$key]'
        fi
    done <"$conf_dir/node.env" >"$dest"
    for key in "${!values[@]}"; do printf '%s=%s\n' "$key" "${values[$key]}"; done >>"$dest"
}

edit_ports() {
    read_port '面板连接端口 Service Port' "$service_port" ''
    service_port=$port
    read_port 'Xray API Port' "$api_port" "$service_port"
    api_port=$port
}

edit_inbounds() {
    ask "入站 Tag，逗号分隔（回车保留 [${inbounds:-全部}]，输入 - 使用全部）："
    if [[ $answer == - ]]; then inbounds=; elif [[ -n $answer ]]; then inbounds=$answer; fi
    check_inbounds "$inbounds"
}

edit_settings() {
    local certificate=沿用当前证书
    while true; do
        printf '\n  节点配置  ·  统一保存后生效\n'
        printf '  1  监听地址     REST %s，API %s\n' "$service_host" "$api_host"
        printf '  2  管理端口     REST %s，API %s\n' "$service_port" "$api_port"
        printf '  3  入站 Tag     %s\n' "${inbounds:-全部}"
        printf '  4  面板证书     %s\n' "$certificate"
        printf '  s  保存并检查   0  放弃修改并返回\n'
        ask '选择配置：'
        case "$answer" in
            1)
                ask '监听地址  1 IPv4（0.0.0.0）  2 IPv6（::）  0 返回：'
                case "$answer" in
                    1) listen_family=ipv4 ;;
                    2) listen_family=ipv6 ;;
                    0|'') continue ;;
                    *) warn '请选择 1 或 2。'; continue ;;
                esac
                select_listen_hosts
                ;;
            2) edit_ports ;;
            3) edit_inbounds ;;
            4)
                rm -f -- "$stage/panel-input.pem"
                read_panel_cert
                validate_panel_cert
                certificate=$(openssl x509 -in "$stage/panel.pem" -noout -enddate)
                printf '已验证面板证书。\n'
                ;;
            s|S)
                ask '保存并短暂启动或重启节点进行 TLS 检查？[y/N]：'
                if [[ $answer == [Yy] ]]; then return 0; fi
                ;;
            0|q|Q) printf '已放弃本次修改。\n'; exit 0 ;;
            *) warn '请选择菜单中的编号或 s。' ;;
        esac
    done
}

configure_node() {
    read_node_endpoints
    local existing_service_port=$service_port existing_api_port=$api_port
    local inbounds debug
    cp -a "$conf_dir/node.env" "$conf_dir/panel.pem" "$stage/"
    inbounds=$(config_value INBOUNDS)
    inbounds=${inbounds#\"}
    inbounds=${inbounds%\"}
    debug=$(config_value DEBUG)
    debug=${debug:-false}
    case "$action" in
        configure)
            edit_ports
            edit_inbounds
            ask "DEBUG [$debug]，输入 true 或 false："
            debug=${answer:-$debug}
            [[ $debug == true || $debug == false ]] || die 'DEBUG 只能是 true 或 false。'
            if [[ -n $listen_family ]]; then select_listen_hosts; fi
            ask '同时替换面板证书？[y/N]：'
            if [[ $answer == [Yy] ]]; then read_panel_cert; validate_panel_cert; fi
            rewrite_node_env "$stage/node.env"
            ;;
        settings)
            edit_settings
            rewrite_node_env "$stage/node.env"
            ;;
        debug)
            if [[ $debug_option == on ]]; then debug=true; else debug=false; fi
            awk -v debug="$debug" '
                /^DEBUG=/ {if (!found++) print "DEBUG=" debug; next}
                {print}
                END {if (!found) print "DEBUG=" debug}
            ' "$conf_dir/node.env" >"$stage/node.env"
            ;;
        set-panel-cert)
            read_panel_cert "$argument"
            validate_panel_cert
            ;;
    esac
    chgrp "$service_user" "$stage/node.env" "$stage/panel.pem"
    chmod 0640 "$stage/node.env" "$stage/panel.pem"
    if cmp -s "$stage/node.env" "$conf_dir/node.env" && cmp -s "$stage/panel.pem" "$conf_dir/panel.pem"; then
        printf '配置与证书当前已一致。\n'
        return
    fi
    apply_change config "$stage"
    printf '面板端请使用 REST，填写控制端口 %s 和 API 端口 %s。\n' "$service_port" "$api_port"
}

write_xray_runner() {
    runner_tmp=$(mktemp "$app_dir/xray/.xray-runner.XXXXXX")
    {
        printf '%s\n' '#!/bin/sh' "$managed_marker"
        printf 'export GOMEMLIMIT=%sMiB GOGC=%s\n' "$go_limit" "$go_gc"
        if [[ $go_procs == auto ]]; then
            printf '%s\n' 'unset GOMAXPROCS'
        else
            printf 'export GOMAXPROCS=%s\n' "$go_procs"
        fi
        printf 'exec %s/xray/xray "$@"\n' "$app_dir"
    } >"$runner_tmp"
    chmod 0755 "$runner_tmp"
    "$runner_tmp" version | awk 'NR == 1 { ok = ($1 == "Xray" && $2 ~ /^[0-9]+\.[0-9]+\.[0-9]+$/) } END { exit !ok }' ||
        die 'Xray 包装程序执行校验失败。'
    mv -fT -- "$runner_tmp" "$xray_runner"
    runner_tmp=
}

read_tuning() {
    local upper=$((mem_kb / 1024))
    while true; do
        ask "GOMEMLIMIT 内存软目标，单位 MiB [$go_limit]："
        answer=${answer:-$go_limit}
        if [[ $answer =~ ^[1-9][0-9]{0,8}$ ]] && (( answer <= upper )); then go_limit=$answer; break; fi
        warn "请输入 1–$upper 的整数。"
    done
    while true; do
        ask "GOGC 垃圾回收目标，单位 % [$go_gc]："
        answer=${answer:-$go_gc}
        if [[ $answer =~ ^[1-9][0-9]{0,4}$ ]]; then go_gc=$answer; break; fi
        warn '请输入正整数。'
    done
    while true; do
        ask "GOMAXPROCS 并行度，输入 auto 或正整数 [$go_procs]："
        answer=${answer:-$go_procs}
        if [[ $answer == auto ]] || { [[ $answer =~ ^[1-9][0-9]{0,5}$ ]] && (( answer <= cpu_count )); }; then
            go_procs=$answer
            break
        fi
        warn "请输入 auto 或 1–$cpu_count 的整数。"
    done
    ask "保存 $go_limit MiB、GOGC=$go_gc、GOMAXPROCS=$go_procs？[y/N]："
    [[ $answer == [Yy] ]] || exit 0
}
