# shellcheck shell=bash
probe_tls() {
    local host=$service_host
    case "$host" in
        0.0.0.0) host=127.0.0.1 ;;
        ::) host=::1 ;;
    esac
    "$app_dir/venv/bin/python" - "$host" "$service_port" "$conf_dir/node.pem" <<'PY'
import os
import re
import selectors
import ssl
import subprocess
import sys
import time

host, port, cert = sys.argv[1:]
endpoint = f"[{host}]:{port}" if ":" in host else f"{host}:{port}"
# s_client's decoded trace lets us authenticate the server even when TLS 1.2
# aborts its handshake before Python's SSLSocket.getpeercert() is available.
cmd = ["openssl", "s_client", "-connect", endpoint, "-servername", "Gozargah",
       "-CAfile", cert, "-partial_chain", "-verify_return_error",
       "-verify_hostname", "Gozargah", "-showcerts", "-msg", "-ign_eof"]
with open(cert, encoding="ascii") as source:
    pinned = ssl.PEM_cert_to_DER_cert(source.read())

def trace():
    # Keep decoded handshake records on a separate pipe: an anonymous HTTP
    # response must never be able to forge a line of the TLS transcript.
    read_fd, write_fd = os.pipe()
    expires = time.monotonic() + 6
    buffers = [bytearray(), bytearray()]
    with os.fdopen(read_fd, "rb") as wire:
        try:
            proc = subprocess.Popen(cmd + ["-msgfile", f"/proc/self/fd/{write_fd}"],
                                    stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                    stderr=subprocess.STDOUT, pass_fds=(write_fd,),
                                    env=dict(os.environ, LC_ALL="C"))
        finally:
            os.close(write_fd)
        with proc:
            try:
                try:
                    proc.stdin.write(b"GET / HTTP/1.1\r\nHost: Gozargah\r\nConnection: close\r\n\r\n")
                    proc.stdin.close()
                except BrokenPipeError:
                    pass
                with selectors.DefaultSelector() as sel:
                    sel.register(proc.stdout, selectors.EVENT_READ, 0)
                    sel.register(wire, selectors.EVENT_READ, 1)
                    while sel.get_map():
                        remaining = expires - time.monotonic()
                        if remaining <= 0:
                            raise RuntimeError("TLS 检查超时")
                        events = sel.select(remaining)
                        if not events:
                            raise RuntimeError("TLS 检查超时")
                        for event, _ in events:
                            chunk = os.read(event.fd, 8192)
                            if not chunk:
                                sel.unregister(event.fileobj)
                                continue
                            buffers[event.data].extend(chunk)
                            if sum(map(len, buffers)) > 128 * 1024:
                                raise RuntimeError("TLS 检查输出异常")
                code = proc.wait(timeout=max(0.1, expires - time.monotonic()))
                return (code, *(value.decode("utf-8", errors="replace") for value in buffers))
            finally:
                if proc.poll() is None:
                    proc.kill()

code, result, wire = trace()
# A default "verify return code 0" without a verified certificate is not proof.
if (not re.search(r"^\s*verify return:1\s*$", result, re.M)
        or not re.search(r"^\s*Verify return code: 0 \(ok\)\s*$", result, re.M)):
    raise SystemExit("节点服务端证书未通过固定证书与主机名校验")

def leaf_from_trace(match, version):
    # Parse the first DER certificate from the actual incoming Certificate
    # message, not from s_client's ordinary output (which includes HTTP data).
    data = re.match(r"\n(?:[ \t]+[0-9a-fA-F]{2}(?: [0-9a-fA-F]{2})*[ \t]*\n)+",
                    wire[match.end():])
    if not data:
        return b""
    raw = bytes.fromhex(data[0])
    if len(raw) < 7 or raw[0] != 0x0b or int.from_bytes(raw[1:4], "big") != len(raw)-4:
        return b""
    pos = 4 if version == "1.2" else 5+raw[4]
    if pos+6 > len(raw) or int.from_bytes(raw[pos:pos+3], "big") != len(raw)-pos-3:
        return b""
    size = int.from_bytes(raw[pos+3:pos+6], "big")
    if size <= 0 or pos+6+size > len(raw):
        return b""
    return raw[pos+6:pos+6+size]
# A generic handshake failure is meaningful only after the authentic server
# requested the certificate and our client actually sent an empty list.
for version, empty, alert in (("1.2", "0b 00 00 03 00 00 00", "handshake_failure"),
                              ("1.3", "0b 00 00 04 00 00 00 00", "certificate_required")):
    v = re.escape(version)
    request = re.search(rf"^<<< TLS {v}, Handshake \[length [0-9a-fA-F]+\], CertificateRequest[ \t]*$", wire, re.M)
    server_cert = re.search(rf"^<<< TLS {v}, Handshake \[length [0-9a-fA-F]+\], Certificate[ \t]*$", wire, re.M)
    client = re.search(rf"^>>> TLS {v}, Handshake \[length [0-9a-fA-F]+\], Certificate[ \t]*\n[ \t]+{empty}[ \t]*$", wire, re.M)
    fatal = re.search(rf"^<<< TLS {v}, Alert \[length 0002\], fatal {alert}[ \t]*$", wire, re.M)
    if (code != 0 and request and server_cert and client and fatal
            and leaf_from_trace(server_cert, version) == pinned
            and max(request.start(), server_cert.start()) < client.start() < fatal.start()
            and not re.search(r"^<<< .*Alert .*fatal ", wire[:client.start()], re.M)):
        sys.exit(0)
raise SystemExit("节点未明确拒绝无客户端证书的 TLS 请求")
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
