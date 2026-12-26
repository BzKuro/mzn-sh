# mzn.sh

面向低配 Linux VPS 的模块化中文管理工具：安装、配置、升级和卸载原生 [Marzban Node](https://github.com/Gozargah/Marzban-node)，以及独立的 [Realm Slim 中转](relay/README.md)。首次启动只下载首页需要的 3 个模块。已有同路径旧版原生节点会直接进入维护菜单。Docker 节点与面板本体由原部署工具维护。

**独立中转**：主菜单按 `R`，或运行 `sh mzn.sh --relay`。可单独安装 Realm，也可与已有 Node 并存；支持 IPv4/IPv6/域名目标、TCP/UDP、规则冲突检查、离线缓存和独立启停/回滚。详见 [中转说明及 IPv6 → IIJ 实验](relay/README.md)。

**面板端工具独立部署**：面板宿主机添加纯 IPv6 节点报 `[Errno -9]` 时，仅下载并运行 [panel/mzn-panel.sh](panel/mzn-panel.sh)，无需安装 Node 管理脚本。每台节点分配不同的本机回环地址，可复用 `62050/62051`。详见 [IPv6 接入说明和多节点示例](panel/README.md)。

**面板在线，VLESS 订阅却少了节点？** 使用本机转发时，脚本里输入 `2001:db8::20`，Nodes 填分配的 `127.0.0.x`。在 **Hosts → Address** 填公网 IPv6 时要加英文方括号，例如 `[2001:db8::20]`。详见 [VLESS 订阅的 IPv6 填法](panel/README.md#vless-订阅的-ipv6-填法)。

## 快速开始

在对应服务器的 root SSH 终端中执行所需命令。两套脚本完全独立，无需同时下载；一键命令只打开各自的交互菜单，安装或修改服务需在菜单中确认。

### Node 端：节点 VPS

安装、维护原生 Node 和 Xray，也可管理独立 Realm 中转。

```sh
curl -fsSL https://raw.githubusercontent.com/BzKuro/mzn-sh/main/mzn.sh -o mzn.sh && sh mzn.sh
```

仅有 wget 时：

```sh
wget -O mzn.sh https://raw.githubusercontent.com/BzKuro/mzn-sh/main/mzn.sh && sh mzn.sh
```

以后在同一目录执行 `sh mzn.sh`。需要更新管理工具时按 `U`，已有配置和节点服务保持不变。

### Panel 端：面板宿主机

独立管理纯 IPv6 节点的本地 IPv4 回环转发。已有面板可直连的节点无需使用此工具。

```sh
curl -fsSL https://raw.githubusercontent.com/BzKuro/mzn-sh/main/panel/mzn-panel.sh -o mzn-panel.sh && sh mzn-panel.sh
```

仅有 wget 时：

```sh
wget -O mzn-panel.sh https://raw.githubusercontent.com/BzKuro/mzn-sh/main/panel/mzn-panel.sh && sh mzn-panel.sh
```

以后在同一目录执行 `sh mzn-panel.sh`。更新时单独下载并替换此脚本即可，既有转发无需重建。需要 Python 3.8+ 和 systemd；支持原生面板和 Docker host 网络。详见 [Panel 端说明](panel/README.md)。

两端脚本应分别保存在各自服务器的 root 管理目录。

## 菜单

首页显示系统与架构、CPU 型号和可见的 cgroup 配额、内存及余量、Swap、磁盘余量、网卡地址、TCP 算法和节点状态。NAT 环境下可能显示内网地址。

| 按键 | 新机器 | 已安装原生节点 |
| --- | --- | --- |
| `1` | 安装 Node | 查看状态与证书 |
| `2` | 环境预检 | 最近日志 |
| `3` | 管理端口监听 IPv4 / IPv6 / 自动 | 启动或停止 |
| `4` | LXC 低配模式 | 重启并检查 |
| `5` | 开机自启 | 修改监听、端口、Tag 和面板证书 |
| `6` | DEBUG 日志 | 自启、DEBUG、Xray 调优、BBR 和 Swap |
| `7` | 指定本地安装包目录 | 升级 Node 或 Xray，回滚程序或配置 |
| `8` | 准备安装包缓存 | 备份 |
| `9` | — | 环境预检 |
| `10` | — | 卸载 |
| `R` | [Realm 中转管理](relay/README.md) | [Realm 中转管理](relay/README.md) |
| `U` | 检查管理脚本更新 | 检查管理脚本更新 |
| `0` | 退出 | 退出 |

### 首次安装

1. 先按 `2` 检查机器资源和下载连通性。纯 IPv6 的 LXC 可按 `3` 选择 IPv6，并核对 LXC 模式。该模式限制 Xray 的 Go 并行度并跳过宿主机层面的 Swap 和 BBR 配置。
2. 按 `1` 开始。默认管理端口是 TCP 62050（REST）和 62051（Xray API）。入站 Tag 留空会使用面板下发的全部入站。
3. 从 Marzban 面板「节点设置 → 添加节点 → 显示证书」复制完整的证书 PEM，按提示粘贴或填写证书文件路径。请勿上传面板私钥。
4. 确认安装并等待本机 REST/TLS 检查。面板添加节点时选 REST，填写相同的两个端口。面板下发配置后，Xray 才会开始监听 API 和代理入站。

**管理端口应仅允许面板实际出口 IP 访问。** 请在服务商安全组和系统防火墙中限制来源，并按需要放行代理入站。首次安装使用 Marzban Node `v0.5.2` 和 [Xray](https://github.com/XTLS/Xray-core) `v26.10.31`。

### 日常维护

- 节点配置页按 `s` 统一保存，按 `0` 放弃。应用配置或升级可能短暂影响连接。检查失败时脚本会尝试恢复。Node、Xray、配置各保留上一次可回滚版本。
- 开机自启和当前运行状态分别控制。Xray 资源参数可自动选档或手动设置，下次启动 Xray 时生效。BBR、Swap 是系统级选项，专用 Swap 关闭后保留文件。
- 输入 `UNINSTALL` 确认卸载，脚本会先备份再移除原生节点。备份在 `/var/backups/marzban-node-native/`，内含节点私钥。系统软件包、BBR、Swap 与脚本缓存会保留。
- 节点配置在 `/etc/marzban-node-native/node.env`，程序和 Xray 在 `/opt/marzban-node-native/`。请勿把配置、私钥或备份提交到仓库。

## 管理脚本更新

```sh
sh mzn.sh --version
sh mzn.sh --check-update
sh mzn.sh --update
```

`--check-update` 只检查版本与内容差异。`--update` 等同于按需加载版首页的 `U`，会展示来源、版本和校验值，确认后再准备新菜单与之前用过的模块。通过 SHA-256 和 Bash 语法检查后替换入口，旧入口保存在 `mzn.sh.previous`。遇到问题可用 `sh mzn.sh.previous` 打开旧菜单。更新管理脚本不会自动升级 Node、Xray 或 Realm。

默认来源为 `BzKuro/mzn-sh` 的 `main` 分支。入口与校验文件来自同一仓库，哈希用于识别损坏或版本错配。请先确认下载来源可信。若需要锁定到某个提交，在下方命令中填入完整提交号。脚本更新也会跟随选定的来源。

```sh
ref='填写完整提交号'
curl -fsSL "https://raw.githubusercontent.com/BzKuro/mzn-sh/$ref/mzn.sh" -o mzn.sh &&
sh mzn.sh --repo BzKuro/mzn-sh --ref "$ref"
```

可用 `sh mzn.sh --repo BzKuro/mzn-sh --ref main --update` 切回主分支。指定其他来源时，将 `--repo OWNER/REPO` 和 `--ref REF` 放在其他参数之前。完整源码目录只检查更新，请用 Git 或重新下载整个目录同步版本。查看全部选项用 `sh mzn.sh --help`。

## 缓存与低配机器

管理入口优先读取同目录的 `lib/`，然后查找本地缓存，缺失时才按需下载。每个模块在执行前均与入口内的 SHA-256 比对。root 的模块缓存位于 `/var/cache/mzn/`。在线新装会缓存常用维护模块，之后即使 GitHub 临时不可用，也能启停、改配置、备份和卸载。若下载入口就有困难，可从 [完整源码包](https://github.com/BzKuro/mzn-sh/archive/refs/heads/main.zip) 解压，进入包含 `lib/` 和 `mzn.sh` 的目录后直接运行 `sh mzn.sh`。

Node 和 Xray 安装包缓存独立于管理模块。可以先在能访问 GitHub 的 Linux 上运行下面的命令，再把 `node-cache` 传到节点，在新装菜单中按 `7` 指定目录。

```sh
sh mzn.sh --prepare-cache ./node-cache --target-arch amd64
```

ARM64 目标将 `amd64` 换成 `arm64`。默认还需要系统软件源和 PyPI。可在 Python 版本、架构和 libc 均与目标机兼容的环境预下载 Python 依赖。存在 `wheels/` 目录时仅使用该目录的包。

```sh
python3 -m pip download --only-binary=:all: --require-hashes --no-deps -r node-cache/wheels.lock -d node-cache/wheels
```

## 兼容范围

| 项目 | 要求 |
| --- | --- |
| CPU | 提供 amd64 和 arm64 安装包，其他架构可查看机器配置和预检 |
| 运行环境 | Bash 4+、sha256sum，按需下载需要 curl 或 wget。精简 Alpine 在交互式 root 环境下可用 apk 补装 Bash |
| 服务 | systemd、OpenRC、runit（`/var/service`、sv、chpst）或带 update-rc.d 和 start-stop-daemon 的 SysVinit |
| 包管理 | 自动选择 apt-get、apk、dnf、microdnf、yum、zypper、pacman、xbps-install 或 emerge。未识别时检查本机已有工具 |
| Python | 优先使用 CPython 3.11–3.15 及 venv 或 virtualenv。glibc 系统可尝试独立 Python 3.12。musl 系统需提供匹配的 Python、virtualenv 及二进制依赖 |

发行版软件源、系统库和 Python wheel 可用性可能影响安装。官方 Node 和 Xray 已在隔离的 amd64 环境中验证 IPv6 双向 TLS、启停和 gRPC 统计。包管理器和服务管理器分支使用模拟命令测试，尚未逐一在全部发行版及 ARM64 实机验证。

## 维护源码

在 `lib/` 中修改节点模块，`lib/relay.sh` 为独立中转模块，在 `panel/ipv6.py` 中维护面板转发，在 `tools/` 中修改入口、加载器和更新逻辑。发布时在 `tools/entry.sh` 中调整 `MZN_VERSION`，保留 LF 换行。在仓库根目录运行下方命令，将源码与生成的 `mzn.sh`、`mzn.sh.sha256`、`panel/mzn-panel.sh` 和 `panel/mzn-panel.sh.sha256` 一起提交。两个入口互不依赖。

```sh
python3 tools/build.py
```

可选生成不需要在线下载脚本模块的 Node/Realm 单文件版。输出路径应在仓库外，单文件版手动替换更新。Panel 入口始终是独立单文件，不会被嵌入 Node 单文件版。

```sh
python3 tools/build.py --standalone ../dist/mzn.sh
```
