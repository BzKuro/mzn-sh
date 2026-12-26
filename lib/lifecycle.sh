# shellcheck shell=bash
probe_tls() {
    local host=$service_host
    case "$host" in
        0.0.0.0) host=127.0.0.1 ;;
        ::) host=::1 ;;
    esac
    "$app_dir/venv/bin/python" - "$host" "$service_port" "$conf_dir/node.pem" <<'PY'
import socket
import ssl
import sys

host, port, cert = sys.argv[1], int(sys.argv[2]), sys.argv[3]
context = ssl.create_default_context(cafile=cert)
# node.pem is the exact locally pinned server certificate, a self-signed leaf.
context.verify_flags |= ssl.VERIFY_X509_PARTIAL_CHAIN
with socket.create_connection((host, port), timeout=4) as tcp:
    try:
        with context.wrap_socket(tcp, server_hostname="Gozargah") as tls:
            try:
                tls.sendall(b"GET / HTTP/1.1\r\nHost: Gozargah\r\nConnection: close\r\n\r\n")
                if tls.recv(1) == b"":
                    sys.exit(0)
            except (BrokenPipeError, ConnectionResetError):
                # With TLS 1.3 the server can reject the client after the
                # client has verified the server certificate.
                sys.exit(0)
    except ssl.SSLError as error:
        if error.reason in {"TLSV13_ALERT_CERTIFICATE_REQUIRED", "SSLV3_ALERT_HANDSHAKE_FAILURE"}:
            sys.exit(0)
        raise
    raise SystemExit("节点未按预期拒绝无客户端证书的 HTTPS 请求")
PY
}

make_stage() {
    (umask 022; mkdir -p /var/lib)
    stage=$(mktemp -d /var/lib/marzban-node-setup.XXXXXX)
}

read_node_endpoints() {
    service_port=$(config_value SERVICE_PORT)
    api_port=$(config_value XRAY_API_PORT)
    service_host=$(config_value SERVICE_HOST)
    api_host=$(config_value XRAY_API_HOST)
    service_host=${service_host#\"}
    service_host=${service_host%\"}
    api_host=${api_host#\"}
    api_host=${api_host%\"}
    service_host=${service_host:-0.0.0.0}
    api_host=${api_host:-0.0.0.0}
    local value
    for value in "$service_port" "$api_port"; do
        if [[ ! $value =~ ^[1-9][0-9]{0,4}$ ]] || (( value > 65535 )); then
            die "无法识别 $conf_dir/node.env 中的管理端口。"
        fi
    done
}

check_ready() {
    local attempt
    for ((attempt=0; attempt<30; attempt++)); do
        if service_active && port_taken "$service_port" && probe_tls >"$stage/probe.log" 2>&1; then
            return 0
        fi
        sleep 1
    done
    show_service_logs >&2 || true
    if [[ -s $stage/probe.log ]]; then cat "$stage/probe.log" >&2; fi
    return 1
}

component_paths() {
    case "$1" in
        config) component_root=$conf_dir; component_files=(node.env panel.pem) ;;
        node) component_root=$app_dir; component_files=(app venv) ;;
        xray) component_root=$app_dir; component_files=(xray) ;;
        *) die '回滚项必须是 node、xray 或 config。' ;;
    esac
    component_history=$component_root/.maintenance
}

restore_transaction() {
    local pending=$1 component=${1##*/.pending-} file moved=0
    [[ -d $pending ]] || return 0
    component_paths "$component"
    warn "正在恢复 $component 修改前的文件。"
    for file in "${component_files[@]}"; do
        if [[ -e $pending/prior/$file || -L $pending/prior/$file ]]; then moved=1; fi
    done
    if (( moved )); then
        if [[ $init == systemd ]] || service_active; then service_control stop || return 1; fi
        for file in "${component_files[@]}"; do
            if [[ -e $pending/prior/$file || -L $pending/prior/$file ]]; then
                rm -rf -- "${component_root:?}/${file:?}" || return 1
                mv -T -- "$pending/prior/$file" "$component_root/$file" || return 1
            fi
        done
    fi
    if [[ -d $pending/older ]]; then
        mv -T -- "$pending/older" "$component_history/previous-$component" || return 1
    fi
    if [[ -f $pending/was-active ]] && ! service_active; then
        if ! service_control start; then
            warn "旧文件已恢复，服务启动失败。请运行 $status_command。"
        fi
    fi
    rm -rf -- "$pending" || return 1
    transaction=
}

recover_pending_changes() {
    local component pending
    for component in config node xray; do
        component_paths "$component"
        pending=$component_history/.pending-$component
        if [[ -d $pending ]]; then
            restore_transaction "$pending" || die "自动恢复失败，请检查 $pending 和节点日志。"
        fi
    done
}

prune_node_generations() {
    local active previous directory
    active=$(readlink -f "$app_dir/app" || true)
    previous=$(readlink -f "$app_dir/.maintenance/previous-node/prior/app" || true)
    for directory in "$app_dir/.node-releases"/v*; do
        [[ -d $directory && ! -L $directory ]] || continue
        if [[ $active != "$directory/app" && $previous != "$directory/app" ]]; then
            rm -rf -- "$directory" || warn "无法清理 $directory。"
        fi
    done
}

apply_change() {
    local component=$1 candidate=$2 file pending previous
    component_paths "$component"
    install -d -m 0700 "$component_history"
    pending=$component_history/.pending-$component
    previous=$component_history/previous-$component
    mkdir -- "$pending"
    transaction=$pending
    mkdir "$pending/prior" "$pending/candidate"
    for file in "${component_files[@]}"; do
        if [[ $candidate == "$stage" ]]; then
            mv -T -- "$candidate/$file" "$pending/candidate/$file"
        else
            cp -a -- "$candidate/$file" "$pending/candidate/$file"
        fi
    done
    if service_active; then touch "$pending/was-active"; fi
    if [[ $init == systemd || -f $pending/was-active ]]; then service_control stop; fi
    for file in "${component_files[@]}"; do
        mv -T -- "$component_root/$file" "$pending/prior/$file"
        mv -T -- "$pending/candidate/$file" "$component_root/$file"
    done
    read_node_endpoints
    service_control start
    check_ready || die '新版本或配置未通过本机 TLS 检查，将恢复原来的文件。'
    if [[ ! -f $pending/was-active ]]; then service_control stop; fi
    if [[ -d $previous ]]; then mv -T -- "$previous" "$pending/older"; fi
    mv -T -- "$pending" "$previous"
    transaction=
    generation=
    rm -rf -- "$previous/older" "$previous/candidate" || warn '无法清理更早的回滚文件。'
    if [[ $component == node ]]; then prune_node_generations; fi
    printf '已通过本机 REST/TLS 检查。可用 --rollback %s 撤销本次更改。\n' "$component"
}

current_xray_version() {
    local output
    output=$("$xray_runner" version)
    awk 'NR == 1 && $1 == "Xray" {print "v" $2}' <<<"$output"
}

show_status() {
    read_node_endpoints
    printf 'Node %s，Xray %s\n' "$(current_node_version)" "$(current_xray_version)"
    printf 'REST 监听 %s，端口 %s。Xray API 监听 %s，端口 %s。\n' "$service_host" "$service_port" "$api_host" "$api_port"
    printf '开机自启 %s，DEBUG %s，入站 %s。\n' "$(switch_label "$(autostart_state)")" "$(switch_label "$(config_value DEBUG)")" "$(config_value INBOUNDS)"
    printf '面板证书\n'
    openssl x509 -in "$conf_dir/panel.pem" -noout -subject -enddate -fingerprint -sha256
    if service_active; then
        printf '节点服务正在运行。\n'
        if probe_tls; then
            printf '本机 REST/TLS 正常，要求面板客户端证书。\n'
        else
            warn '服务进程存在，但本机 REST/TLS 检查未通过。请查看日志和证书。'
        fi
    else
        printf '节点服务已停止或启动失败。\n'
    fi
    ss -ltn "( sport = :$service_port or sport = :$api_port )"
    if ! port_taken "$api_port"; then
        printf '面板下发配置并启动 Xray 后，API 端口才会监听。\n'
    fi
    printf '面板连接状态和代理流量请在面板端验证。\n'
}

rollback_component() {
    if [[ -z $argument ]]; then
        ask '恢复哪一项？[node/xray/config]：'
        argument=$answer
    fi
    component_paths "$argument"
    local previous=$component_history/previous-$argument/prior file
    for file in "${component_files[@]}"; do
        [[ -e $previous/$file ]] || die "没有可回滚的 $argument 版本。"
    done
    apply_change "$argument" "$previous"
}

save_backup() {
    local archive path
    [[ ! -L $backup_dir ]] || die "备份目录 $backup_dir 是符号链接。"
    install -d -m 0700 "$backup_dir"
    archive=$(mktemp "$backup_dir/node-$(date +%Y%m%d-%H%M%S).XXXXXX")
    local paths=("${conf_dir#/}/node.env" "${conf_dir#/}/node.pem" "${conf_dir#/}/node.key"
        "${conf_dir#/}/panel.pem" "${service_file#/}")
    for path in "$state_dir"/*; do
        if [[ -e $path && $path != "$state_dir/node.log" ]]; then paths+=("${path#/}"); fi
    done
    if ! tar -czf "$archive" -C / "${paths[@]}"; then
        rm -f -- "$archive"
        die '备份失败。'
    fi
    mv -- "$archive" "$archive.tar.gz"
    printf '备份已保存到 %s.tar.gz，包含节点私钥，请妥善保管。\n' "$archive"
}

uninstall_node() {
    printf '将停止并删除此原生节点及其本地配置，保存备份。请在面板删除对应节点。\n'
    ask '请输入 UNINSTALL 确认卸载：'
    [[ $answer == UNINSTALL ]] || { printf '卸载已取消。\n'; return; }
    save_backup
    remove_service
    rm -rf -- "$app_dir" "$conf_dir" "$state_dir"
    remove_account
    printf '原生节点已卸载。Swap、BBR、系统依赖包保留。\n'
}
