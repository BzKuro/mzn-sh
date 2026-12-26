# shellcheck shell=bash
change_autostart() {
    local target=$1
    case "$init" in
        systemd)
            if [[ $target == on ]]; then systemctl enable "$service"; else systemctl disable "$service"; fi
            ;;
        openrc)
            if [[ $target == on ]]; then rc-update add "$rc_name" default; else rc-update del "$rc_name" default; fi
            ;;
        runit)
            if [[ $target == on ]]; then rm -f -- "${service_file%/*}/down"; else touch "${service_file%/*}/down"; fi
            ;;
        sysv)
            if [[ $target == on ]]; then update-rc.d "$rc_name" enable; else update-rc.d "$rc_name" disable; fi
            ;;
    esac
}

set_autostart() {
    local target=$1
    if [[ $(autostart_state) != "$target" ]]; then
        change_autostart "$target"
    fi
    [[ $(autostart_state) == "$target" ]] || die '开机自启设置未通过检查，请检查服务管理器。'
    printf '开机自启已%s。\n' "$(switch_label "$target")"
}

show_service_logs() {
    if [[ $init == systemd ]]; then
        journalctl -u "$service" -n 35 --no-pager
    elif [[ -f $state_dir/node.log ]]; then
        tail -n 35 "$state_dir/node.log"
    fi
}

remove_account() {
    if getent passwd "$service_user" >/dev/null; then
        if command -v userdel >/dev/null; then userdel "$service_user"; else deluser "$service_user"; fi
    fi
    if getent group "$service_user" >/dev/null; then
        if command -v groupdel >/dev/null; then groupdel "$service_user"; else delgroup "$service_user"; fi
    fi
    created_group=0
}

remove_service() {
    if [[ $init == systemd ]] || service_active; then service_control stop; fi
    case "$init" in
        systemd)
            systemctl disable "$service"
            systemctl reset-failed "$service" 2>/dev/null || true
            ;;
        openrc)
            if [[ $(autostart_state) == on ]]; then change_autostart off; fi
            ;;
        sysv) update-rc.d -f "$rc_name" remove ;;
        runit)
            if [[ $(readlink "/var/service/$rc_name" || true) == "${service_file%/*}" ]]; then
                rm -f -- "/var/service/$rc_name"
            fi
            rm -f -- "${service_file%/*}/down"
            ;;
    esac
    rm -f -- "$service_file"
    if [[ $init == systemd ]]; then systemctl daemon-reload; fi
    if [[ $init == runit ]]; then
        rm -rf -- "${service_file%/*}/supervise"
        rmdir -- "${service_file%/*}" || warn '服务目录中有额外文件，已保留。'
    fi
}

set_xray_permissions() {
    chgrp "$service_user" "$1"
    chmod 0750 "$1"
    if (( lxc_mode )); then return; fi
    if ! setcap cap_net_bind_service=ep "$1"; then
        warn '无法授权 Xray 监听低位端口。若面板使用 443 等端口，请核对主机权限。'
    fi
}
