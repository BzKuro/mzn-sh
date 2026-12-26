# shellcheck shell=bash
install_non_systemd_service() {
    # 用 dotenv 的解析器读取 node.env，避免在 root shell 执行用户输入。
    cat >"$stage/openrc-launch.py" <<'OPENRC_LAUNCH'
import os
import sys

from dotenv import dotenv_values

node_env = dotenv_values("/etc/marzban-node-native/node.env", interpolate=False)
os.environ.update({key: value for key, value in node_env.items() if value is not None})
os.environ.update(PYTHONUNBUFFERED="1", PYTHONDONTWRITEBYTECODE="1", WEB_CONCURRENCY="1")
os.umask(0o077)
if len(sys.argv) == 2:
    with open(sys.argv[1], "ab", buffering=0) as log:
        os.dup2(log.fileno(), 1)
        os.dup2(log.fileno(), 2)
os.execv(sys.executable, [sys.executable, "/opt/marzban-node-native/app/main.py"])
OPENRC_LAUNCH
    install -m 0644 "$stage/openrc-launch.py" "$app_dir/app/openrc-launch.py"
    case "$init" in
        runit)
            mkdir -m 0755 -- "${service_file%/*}"
            created_unit=1
            cat >"$stage/$rc_name" <<RUNIT_FILE
#!/bin/sh
cd "$app_dir/app" || exit 1
exec chpst -u "$service_user:$service_user" "$app_dir/venv/bin/python" "$app_dir/app/openrc-launch.py" "$state_dir/node.log"
RUNIT_FILE
            install -m 0755 "$stage/$rc_name" "$service_file"
            change_autostart "$autostart_option"
            ln -sT -- "${service_file%/*}" "/var/service/$rc_name"
            # runsvdir 发现新服务目录可能需要数秒。
            local attempt
            for ((attempt=0; attempt<15; attempt++)); do
                if [[ -p ${service_file%/*}/supervise/control ]]; then break; fi
                sleep 1
            done
            service_control start
            return
            ;;
        sysv)
            cat >"$stage/$rc_name" <<SYSV_FILE
#!/bin/sh
### BEGIN INIT INFO
# Provides:          $rc_name
# Required-Start:    \$remote_fs \$network
# Required-Stop:     \$remote_fs \$network
# Default-Start:     2 3 4 5
# Default-Stop:      0 1 6
# Short-Description: Marzban Node
### END INIT INFO
pid=/run/$rc_name.pid
user=$service_user
python=$app_dir/venv/bin/python
launcher=$app_dir/app/openrc-launch.py
log=$state_dir/node.log
SYSV_FILE
            cat >>"$stage/$rc_name" <<'SYSV_ACTIONS'
case "$1" in
    start)
        start-stop-daemon --start --oknodo --background --make-pidfile --pidfile "$pid" \
            --chuid "$user" --user "$user" --chdir "${launcher%/*}" --startas "$python" \
            -- "$launcher" "$log"
        ;;
    stop)
        start-stop-daemon --stop --oknodo --retry TERM/15/KILL/5 --pidfile "$pid" --user "$user" --remove-pidfile
        ;;
    restart) "$0" stop && "$0" start ;;
    status) start-stop-daemon --status --pidfile "$pid" --user "$user" ;;
    *) exit 2 ;;
esac
SYSV_ACTIONS
            install -m 0755 "$stage/$rc_name" "$service_file"
            created_unit=1
            if [[ $autostart_option == on ]]; then
                update-rc.d "$rc_name" defaults
            else
                update-rc.d "$rc_name" defaults-disabled
            fi
            service_control start
            return
            ;;
    esac
    cat >"$stage/$rc_name" <<OPENRC_FILE
#!/sbin/openrc-run
description="Marzban Node native service"
command="$app_dir/venv/bin/python"
command_args="$app_dir/app/openrc-launch.py"
command_user="$service_user:$service_user"
directory="$app_dir/app"
supervisor=supervise-daemon
respawn_delay=3
respawn_max=5
respawn_period=60
retry="TERM/15/KILL/5"
output_log="$state_dir/node.log"
error_log="$state_dir/node.log"

depend() {
    need localmount
    use net
    after sysctl
}

start_pre() {
    checkpath --file --mode 0640 --owner "$service_user:$service_user" "$state_dir/node.log"
}
OPENRC_FILE
    install -m 0755 "$stage/$rc_name" "$service_file"
    created_unit=1
    # OpenRC 从当前进程启动 supervisor，避免后台进程继承安装锁和终端。
    if [[ $autostart_option == on ]]; then rc-update add "$rc_name" default 8>&- 9>&-; fi
    rc-service "$rc_name" start 8>&- 9>&-
}

create_account() {
    if command -v useradd >/dev/null; then
        useradd --system --user-group --no-create-home --home-dir "$state_dir" --shell /bin/false "$service_user"
    else
        addgroup -S "$service_user"
        created_group=1
        adduser -S -D -H -h "$state_dir" -s /bin/false -G "$service_user" "$service_user"
    fi
    created_user=1
}

for path in "$app_dir" "$conf_dir" "$state_dir" "$service_file"; do
    [[ ! -e $path && ! -L $path ]] || die "已有 $path。已安装的节点请直接运行脚本进入维护菜单。"
done
if [[ $init == systemd ]]; then
    unit_state=$(systemctl show "$service" -p LoadState --value 2>/dev/null || true)
    if [[ -z $unit_state ]]; then unit_state=$(systemctl show "$service" -p LoadState | cut -d= -f2); fi
    [[ $unit_state == not-found ]] || die "已存在 $service 或服务管理器不可用。"
elif [[ $init == runit ]]; then
    [[ ! -e ${service_file%/*} && ! -L ${service_file%/*} && ! -e /var/service/$rc_name && ! -L /var/service/$rc_name ]] ||
        die 'runit 已有同名服务目录或链接。'

fi
if getent passwd "$service_user" >/dev/null || getent group "$service_user" >/dev/null; then
    die "系统账号或组 $service_user 已存在。"
fi

autostart_option=${autostart_option:-on}
debug=false
if [[ $debug_option == on ]]; then debug=true; fi
printf 'Marzban Node v0.5.2 + Xray %s | REST | 原生 %s 安装\n' "$xray_version" "$init"
select_listen_hosts
read_port '面板连接端口 Service Port' 62050 ''
service_port=$port
read_port 'Xray API Port' 62051 "$service_port"
api_port=$port
ask '仅启动指定入站的 Tag（半角逗号分隔，回车使用面板下发的全部入站）：'
inbounds=$answer
check_inbounds "$inbounds"

make_stage
printf '在 Marzban 面板「节点设置 → 添加节点 → 显示证书」复制证书。只需要证书 PEM。\n'
read_panel_cert

printf '请在 VPS 安全组或现有防火墙中，将 TCP %s 和 %s 的来源限制为面板实际出口 IP。\n' \
    "$service_port" "$api_port"
printf '两个管理端口的绑定地址为 %s。代理入站按面板配置另行放行。\n' "$service_host"
printf '入站 %s，开机自启 %s，DEBUG %s。\n' "${inbounds:-全部}" "$(switch_label "$autostart_option")" "$(switch_label "$debug")"
ask '继续安装？[y/N]：'
[[ $answer == [Yy] ]] || exit 0

use_bbr=0
if (( lxc_mode )); then
    printf 'LXC 模式。跳过 Swap、BBR 和额外端口能力配置。请使用容器允许运行的端口。\n'
else
    enable_low_memory_swap
    ask '启用 TCP BBR，并在适用时设置默认 fq？[y/N]：'
    if [[ $answer == [Yy] ]]; then use_bbr=1; fi
fi
printf '检查系统软件包。\n'
install_packages
(umask 022; mkdir -p /opt)
if port_taken "$service_port" || port_taken "$api_port"; then die '管理端口已被占用，请换端口重试。'; fi

validate_panel_cert

printf '下载并校验上游 Node 源码。\n'
fetch_checked "$node_archive" "$node_hash" "$node_url"

mkdir -m 0755 -- "$app_dir"
created_app=1
(
    umask 022
    mkdir "$app_dir/app" "$app_dir/xray"
    unpack_node "$stage/$node_archive" "$app_dir/app" "$node_baseline"
    rm -f -- "$stage/$node_archive"
    create_venv "$app_dir/venv"
    printf '安装锁定的 Python wheels。\n'
    install_locked_wheels "$app_dir/venv/bin/python"
    install -m 0644 "$stage/wheels.lock" "$app_dir/requirements.lock"
    printf '下载并校验 Xray。\n'
    fetch_checked "$xray_archive" "$xray_hash" "$xray_url"
    unpack_xray "$stage/$xray_archive" "$app_dir/xray"
    rm -f -- "$stage/$xray_archive"
)

# 上游 XRayCore.start() 会重建子进程环境，Go 参数在 Xray 包装程序内生效。
write_xray_runner
verify_xray_version "$xray_runner" "$xray_version" || die 'Xray 二进制版本不匹配。'

# 现有面板通过 Gozargah 作为 Xray gRPC 的 TLS 名称。SAN 同时兼容较严格的证书校验。
cat >"$stage/node-cert.cnf" <<'CERT_CONFIG'
[req]
distinguished_name = dn
x509_extensions = node_cert
prompt = no

[dn]
CN = Gozargah

[node_cert]
subjectAltName = DNS:Gozargah
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature,keyEncipherment
extendedKeyUsage = serverAuth
subjectKeyIdentifier = hash
CERT_CONFIG
openssl req -x509 -newkey rsa:2048 -nodes -sha256 -days 3650 \
    -config "$stage/node-cert.cnf" \
    -keyout "$stage/node.key" -out "$stage/node.pem" 2>"$stage/openssl.log" ||
    { cat "$stage/openssl.log" >&2; die '节点服务端证书生成失败。'; }
openssl verify -purpose sslserver -verify_hostname Gozargah -trusted "$stage/node.pem" "$stage/node.pem" ||
    die '节点服务端证书未通过校验。'

create_account
install -d -m 0750 -g "$service_user" "$conf_dir"
created_conf=1
install -d -m 0750 -o "$service_user" -g "$service_user" "$state_dir"
created_state=1
for file in node.key node.pem panel.pem; do
    install -m 0640 -g "$service_user" "$stage/$file" "$conf_dir/$file"
done

cat >"$stage/node.env" <<ENV_FILE
SERVICE_PROTOCOL=rest
SERVICE_HOST=$service_host
SERVICE_PORT=$service_port
XRAY_API_HOST=$api_host
XRAY_API_PORT=$api_port
XRAY_EXECUTABLE_PATH=$xray_runner
XRAY_ASSETS_PATH=$app_dir/xray
SSL_CERT_FILE=$conf_dir/node.pem
SSL_KEY_FILE=$conf_dir/node.key
SSL_CLIENT_CERT_FILE=$conf_dir/panel.pem
DEBUG=$debug
MZN_LXC=$lxc_mode
INBOUNDS="$inbounds"
ENV_FILE
install -m 0640 -g "$service_user" "$stage/node.env" "$conf_dir/node.env"

if [[ $init != systemd ]]; then
    set_xray_permissions "$app_dir/xray/xray"
    install_non_systemd_service
else
    capabilities='CapabilityBoundingSet='
    if (( ! lxc_mode )); then
        capabilities=$'CapabilityBoundingSet=CAP_NET_BIND_SERVICE\nAmbientCapabilities=CAP_NET_BIND_SERVICE'
    fi
    cat >"$stage/$service" <<UNIT_FILE
[Unit]
Description=Marzban Node native service
Documentation=https://github.com/Gozargah/Marzban-node
After=network.target

[Service]
Type=simple
User=$service_user
Group=$service_user
WorkingDirectory=$app_dir/app
EnvironmentFile=$conf_dir/node.env
Environment=PYTHONUNBUFFERED=1 PYTHONDONTWRITEBYTECODE=1 WEB_CONCURRENCY=1
ExecStart=$app_dir/venv/bin/python $app_dir/app/main.py
Restart=on-failure
RestartSec=3s
TimeoutStopSec=15s
UMask=0077
LimitNOFILE=16384
$capabilities
NoNewPrivileges=yes
MemoryAccounting=yes

[Install]
WantedBy=multi-user.target
UNIT_FILE
    install -m 0644 "$stage/$service" "$service_file"
    created_unit=1
    systemctl daemon-reload
    if [[ $autostart_option == on ]]; then
        systemctl enable --now "$service"
    else
        service_control start
    fi
fi

printf '验证本机节点 TLS 和客户端证书要求。\n'
check_ready || die '节点未通过启动验收，将回滚本次安装。'

if (( use_bbr )) && ! enable_bbr; then
    warn '节点已安装。当前主机的 BBR 设置未完成。'
fi

cat <<DONE

安装完成。本机 REST/TLS 检查通过。
在 Marzban 面板添加节点。协议 REST，端口 $service_port，API 端口 $api_port。
面板连接并下发配置后，Xray 才会启动并监听 $api_port 及代理入站端口。
服务状态：$status_command
实时日志：$logs_command
配置文件：$conf_dir/node.env
DONE
if [[ $service_host == :: ]]; then
    printf '若面板的节点探测使用 IPv4，请从面板侧 IPv4 回环地址转发到本 VPS 的两个 IPv6 管理端口。\n'
    printf '客户端的订阅主机仍使用本 VPS 的公网 IPv6 或直连 AAAA 域名。\n'
else
    printf '面板节点地址填此 VPS 的 IPv4 地址或域名。\n'
fi
