# Realm Slim 独立中转

本模块可以单独使用，也可以和原生 Marzban Node 同机运行。不会安装 Python、Docker 或第二个 Xray，不修改 Node、面板、全局路由、BBR、Swap、防火墙或安全组。只有显式安装、添加规则时才新增自己的服务和监听端口。

固定使用官方 Realm Slim v2.9.6 musl 安装包（amd64 / arm64），下载前后校验 SHA-256。更新管理脚本不升级已运行的 Realm；执行 `upgrade` 才切换至当前脚本固定的版本。安装包与按需加载脚本模块是两类不同缓存。

## 交互菜单与快速启动

已有按需加载版：在原脚本目录执行 `sh mzn.sh --update`（确认版本），再执行 `sh mzn.sh`。只有 Realm 的机器会直接进入中转菜单，在 Node 首页输入 **R** 再按 Enter 也能进入。完整源码目录需要同步整个仓库。单文件版替换为同版本新文件。

全屏菜单中用方向键选择，按 Enter 确认。输入 `L` 再按 Enter 查看全部规则，输入 `6` 可选择单条或全部检测。编辑、删除、启用和禁用可直接选规则。输入 `N` 可从纯中转机首页进入 Node 安装菜单。用 `sh mzn.sh --plain --relay` 可切换到普通数字菜单。

也可直接运行：

```sh
sh mzn.sh --relay
sh mzn.sh --relay help
```

新增监听端口会在停止旧服务前预查冲突，切换时仍会复查。重复启用或原样保存已启用规则会保留顺序和回滚历史。名称按文本匹配，`01` 和 `1` 可以分别管理。连通性检查会同时查看服务状态和监听进程，容器隐藏进程时会说明无法核对归属。TCP 建连成功仅证明目标端口接受连接。

安装时仅建立独立服务，不监听端口。第一条启用的规则通过检查后启动服务并开启自启。编辑、启用、禁用或删除规则可能短暂中断 Realm 内的全部中转连接；Node 不会被重启。修改过程中失败会尝试恢复之前的规则、程序和运行状态；如果恢复未完成，会保留旧文件及事务，阻止后续修改，确认后用 repair 重试。禁用或删除最后一条启用规则时，自动停止并关闭自启；已手动停止的中转在修改其他规则后仍保持停止。

无需安装 Node 即可使用：

```sh
sh mzn.sh --relay install
# 名称 / 本地监听地址 / 本地端口 / 固定目标地址 / 目标端口 / 协议
sh mzn.sh --relay add test-v6 :: 41441 2001:db8::20 31441 tcp
sh mzn.sh --relay list
sh mzn.sh --relay check test-v6
```

以上 `2001:db8::20` 是文档示例地址，请换成实际目标。

| 操作 | 说明 |
|---|---|
| `add` / `edit` | 支持 IPv4、IPv6、域名作为目标；固定端口 TCP、UDP 或 both |
| `enable` / `disable` / `remove` | 启用、暂停或删除某一规则 |
| `dns auto\|ipv4\|ipv6` | 全部域名规则的解析地址族（IPv6-only VPS 可用 ipv6） |
| `check [名称]` | 查看本机监听、尝试建立目标 TCP 连接；UDP 需实际业务验证 |
| `status` / `logs` | 服务状态、版本、自启、规则及最近日志 |
| `start` / `stop` / `restart` | 独立控制 Realm |
| `autostart on\|off` | 选择自启，和当前运行状态分别控制 |
| `backup` / `rollback` / `repair` | 备份、恢复上一份规则，或确认后从当前规则重建生成配置 |
| `upgrade [缓存目录]` / `rollback-binary` | 更新到脚本固定的二进制，或恢复上一版 |
| `uninstall` | 交互确认、备份并卸载 Realm，不影响 Node |

监听地址可用 `0.0.0.0`（所有 IPv4 接口）、`::`（仅 IPv6）、`dual`（IPv4/IPv6 双栈）、具体本机 IP。IPv6 格式自动添加方括号；也可输入带方括号的 IPv6。域名支持 ASCII，包括 punycode。为避免通配监听冲突，启用规则不能复用数字监听端口，即使绑定不同地址或使用不同协议；同端口同时转发 TCP 和 UDP 使用 `both`。

中转以专用非特权用户运行，不在 LXC 里申请额外权限；监听端口须满足系统的 `net.ipv4.ip_unprivileged_port_start`（通常 >=1024）。目标端口不受此限制。纯 IPv6 机器不会凭空获得 IPv4 出口，请选择可达的目标 IPv6、AAAA 记录，或既有可用的 IPv4 overlay / NAT64。不要将未授权的管理面板、62050/62051 或开放代理转发到公网；仅在安全组和已有防火墙上按需放通明确的业务端口。

## 纯 IPv6 小鸡 → IIJ 实验

目标示例是已运行的 VLESS + XHTTP + REALITY 入站端口 31441；其他服务、协议、目标端口也可以使用同一工具。

1. IIJ 端先检查实际监听情况，不修改共享 Xray 入站：

   ```sh
   ip -6 addr show scope global
   ss -6 -ltnp 'sport = :31441'
   ss -4 -ltnp 'sport = :31441'
   ```

   如果 IIJ 已在可达 IPv6 上监听 31441，且安全组允许小鸡的 IPv6 到该端口，IIJ 无需增添程序或修改 Xray。

2. 在小鸡端 R 菜单安装 Realm。以 **独立、不冲突的 41441** 作为实验入口，协议 TCP，目标为实际 IIJ IPv6 和 31441。命令示例（请替换地址）：

   ```sh
   sh mzn.sh --relay add iij-test :: 41441 2001:db8::20 31441 tcp
   sh mzn.sh --relay check iij-test
   ```

   如果旧 41441 端口已使用，请换另一个空闲端口。仅放通小鸡的该 TCP 入站。请勿将现有 Node 管理端口或其它 Xray 入站覆盖。

3. 客户端手动复制原 IIJ 节点，只改服务器地址为小鸡公网 IPv6（需要时加方括号）和端口为 41441。UUID、REALITY 公钥、SNI、shortId、XHTTP path、host 等保持与原 IIJ 入站一致。用真实业务连接验证出口 IP 仍为 IIJ，比对直连与中转的延迟及吞吐。此中转本身没有改写 VLESS/REALITY 协议，也不会自动改变 Marzban 订阅。

4. 如果 IIJ 的 31441 **只监听 IPv4**，优先保留当前 Node/Xray 与面板原配置。可选在 IIJ 同样安装 Realm，增加不同的 IPv6 监听端口（如 42441），固定转发到 IIJ 本机 IPv4 的 31441：

   ```sh
   # 在 IIJ 上操作，先确认 42441 未被占用、127.0.0.1:31441 可达
   sh mzn.sh --relay add v6-local :: 42441 127.0.0.1 31441 tcp
   ```

   然后小鸡的目标端口改为 42441，且只在 IIJ 安全组放通小鸡源 IPv6。此方式多一层本地转发，但不改现有 Xray 或订阅。已有可达 overlay 也可直接使用该 overlay 地址，避免额外监听。

## 离线安装与兼容范围

如小鸡无法下载 GitHub Release，在能下载的 Linux 机器上准备：

```sh
sh mzn.sh --relay prepare-cache ./relay-cache amd64
# arm64 则将 amd64 改为 arm64。将 relay-cache 传到目标机。
sh mzn.sh --relay install ./relay-cache
```

如连脚本模块也无法在线获取，请把同一版本 **完整源码目录**（入口与 lib/）传到小鸡，再用上述缓存安装。单文件版也可独立使用。

Realm 独立安装所需 Bash 4+、ss、flock、sha256sum、tar/gzip、install、getent、timeout；在线下载安装需 curl 或 wget。Debian/Ubuntu 通常可由 iproute2、util-linux、coreutils、tar、gzip、ca-certificates、curl 提供，Alpine 使用相应软件包（有的版本将 ss 单独打包）。只会检查依赖，不自动升级系统包。

支持运行中的 systemd、OpenRC（supervise-daemon）、runit（/var/service）和 Debian 风格 SysVinit。systemd、OpenRC、runit 由相应 supervisor 负责自动恢复；SysVinit 仅提供启动、停止、自启和日志，不保证崩溃后自动恢复。非 systemd 若系统提供 /etc/logrotate.d，安装器写入自己的日志轮转配置；实际轮转取决于系统是否运行 logrotate，请定期检查日志磁盘占用。

| 位置 | 内容 |
|---|---|
| /opt/mzn-relay | 独立二进制、上一版二进制、安装标记 |
| /etc/mzn-relay | rules.tsv、生成的 config.toml、上一版规则 |
| /var/lib/mzn-relay | 非 systemd 日志 |
| /var/backups/mzn-relay | 卸载前与手动备份 |

请从菜单或 CLI 修改规则，不要手工修改生成的 TOML；工具发现规则与 TOML 不一致会阻止修改及启动，防止覆盖。先备份，再选择 `repair` 从有效规则重建缺失或损坏的生成配置，或 `rollback` 恢复可信上一份规则。存在待恢复事务时，确认 `repair` 会先恢复旧文件；若旧服务无法启动，可先用 `stop` 保持停止再修复。停止和日志不依赖规则或生成配置完整；备份包含仍存在的安全文件。历史自循环规则需先停机、备份后修正或移除，不能重新启动已知不安全的规则。运行中的服务负责保持配置不变，只有管理操作才短暂停止/启动自己的服务。

## 验证

在源码目录运行（测试脚本需要 Python 3.11+，目标 VPS 运行中转不需要 Python）：

```sh
python3 tools/build.py
python3 tools/test-relay.py
# 可选：对已校验的 Realm Slim v2.9.6 二进制进行真正的本地转发测试（Python 3.11+）
python3 tools/test-relay.py --realm /path/to/realm
```

测试包含规则格式、端口/名称冲突、配置事务回滚；真实二进制测试覆盖 IPv4、IPv6、IPv6→IPv4、双栈、TCP、UDP、同时 TCP/UDP 和禁用规则。实际 VPS 的运行管理器、网络路线、ARM64 与 LXC 权限仍需要实例实测。小鸡到 IIJ 的 TCP 建连不代表完整 VLESS 认证成功，最终以客户端真实连接为准。
