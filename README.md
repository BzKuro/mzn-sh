# mzn.sh

面向低配 Linux VPS 的模块化中文管理工具：安装、配置、升级和卸载原生 [Marzban Node](https://github.com/Gozargah/Marzban-node)，以及独立的 [Realm Slim 中转](relay/README.md)。新机器打开 Node 菜单只加载 3 个模块。已安装原生节点时进入维护菜单，只装了 Realm 的中转机直接进入中转菜单。Docker 节点与面板本体由原部署工具维护。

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

从 v1.3.0 起，Node、Realm 和独立 Panel 默认使用全屏菜单。菜单按终端大小自动调整，短屏可以滚动。查看结果、日志或粘贴证书时会回到普通终端，便于复制和回看。退出菜单会恢复原来的终端画面。

| 操作 | 按键 |
| --- | --- |
| 选择并执行 | ↑ / ↓ 移动，Enter 确认。也可以输入编号或字母再按 Enter，支持 `10`、`11`、`12` |
| 快速移动 | Home / End，Page Up / Page Down |
| 返回或退出 | Esc、Q，或输入 `0` 后按 Enter |
| 刷新首页 | F |
| 系统详情 | Node 首页输入 `I` 再按 Enter |
| 查看完整列表 | Realm 或 Panel 首页输入 `L` 再按 Enter |

在纯中转机选择 `N` 进入 Node 安装菜单，也可直接执行 `sh mzn.sh --menu`。Node 首页显示本机状态，Xray API 的监听信息只表示端口状态。CPU 型号、cgroup 配额、内存及余量、Swap、磁盘、网卡和 TCP 算法可在系统详情中查看。NAT 环境下可能显示内网地址。

终端小于 30 列或 9 行、`TERM=dumb` 等情况下会使用普通菜单。兼容模式也可手动开启。

```sh
sh mzn.sh --plain
sh mzn.sh --plain --relay
sh mzn-panel.sh --plain
```

`MZN_PLAIN=1` 可关闭全屏模式，`NO_COLOR=1` 可关闭颜色。交互菜单需要分配 TTY。命令行操作如 `--status`、`--relay check` 和 Panel 的 `--list` 保持文本输出。

### Node 选项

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
| `I` | 系统信息 | 系统信息 |
| `R` | [Realm 中转管理](relay/README.md) | [Realm 中转管理](relay/README.md) |
| `U` | 检查管理脚本更新 | 检查管理脚本更新 |
| `0` | 退出 | 退出 |

### 首次安装

1. 先按 `2` 检查机器资源和下载连通性。指定本地缓存时会预先核对现有 Node、Xray 安装包的 SHA-256，损坏时会列出文件名并停止预检。纯 IPv6 的 LXC 可按 `3` 选择 IPv6，并核对 LXC 模式。该模式限制 Xray 的 Go 并行度并跳过宿主机层面的 Swap 和 BBR 配置。
2. 按 `1` 开始。默认管理端口是 TCP 62050（REST）和 62051（Xray API）。入站 Tag 留空会使用面板下发的全部入站。
3. 从 Marzban 面板「节点设置 → 添加节点 → 显示证书」复制完整的证书 PEM，按提示粘贴或填写证书文件路径。请勿上传面板私钥。
4. 确认安装并等待本机 REST/TLS 检查（固定服务端证书与明确拒绝无客户端证书的请求）。面板添加节点时选 REST，填写相同的两个端口。面板下发配置后，Xray 才会开始监听 API 和代理入站。

**管理端口应仅允许面板实际出口 IP 访问。** 请在服务商安全组和系统防火墙中限制来源，并按需要放行代理入站。首次安装使用 Marzban Node `v0.5.2` 和 [Xray](https://github.com/XTLS/Xray-core) `v26.10.31`。

### 日常维护

- 已识别的节点若缺少配置、面板证书或 Xray 启动文件，仍可用 `--logs` 查看日志、用 `--stop` 停止服务。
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

在 `lib/` 中修改节点模块，`lib/relay.sh` 为独立中转模块，在 `panel/ipv6.py` 中维护面板转发，全屏菜单的 Bash 实现在 `tools/tui.sh`，构建时直接写入入口，不增加下载模块。入口、加载器和更新逻辑在 `tools/` 中维护。发布时在 `tools/entry.sh` 中调整 `MZN_VERSION`，保留 LF 换行。在仓库根目录运行下方命令，将源码与生成的 `mzn.sh`、`mzn.sh.sha256`、`panel/mzn-panel.sh` 和 `panel/mzn-panel.sh.sha256` 一起提交。两个入口互不依赖。

```sh
python3 tools/build.py
```

可选生成不需要在线下载脚本模块的 Node/Realm 单文件版。输出路径应在仓库外，单文件版手动替换更新。Panel 入口始终是独立单文件，不会被嵌入 Node 单文件版。

```sh
python3 tools/build.py --standalone ../dist/mzn.sh
```


### 本地回归测试

在未部署 Node 和 Realm 的 Linux 测试环境运行。开发机需要 Python 3.11+ 和 OpenSSL，终端交互测试另需 `pexpect`。Node 和 Realm 的菜单本身仅使用 Bash 和常见系统命令。下面的测试使用临时文件和回环端口，不安装服务。

```sh
python3 tools/test-menu.py
python3 tools/test-node.py
python3 tools/test-relay.py
python3 tools/test-panel.py
```

如测试机装有 OpenSSL、`systemd-socket-activate` 和 `systemd-socket-proxyd` 且 IPv6 回环可用，可运行 `python3 tools/test-panel.py --loopback` 验证两路 TLS 端口。使用已校验的 Realm 二进制进行真实中转测试见 [Realm 测试说明](relay/README.md)。
