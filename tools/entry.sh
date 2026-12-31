#!/bin/sh
# shellcheck shell=bash
# 低配 VPS 原生 Marzban Node 与 Realm 中转管理工具。
MZN_VERSION=1.3.1
if [ "$#" = 1 ] && { [ "$1" = --version ] || [ "$1" = -V ]; }; then
    printf 'mzn.sh v%s\n' "$MZN_VERSION"
    exit 0
fi
if [ "$#" = 1 ] && { [ "$1" = --help ] || [ "$1" = -h ]; }; then
    cat <<'HELP'
用法：sh mzn.sh [操作] [选项]
直接运行 sh mzn.sh 进入中文菜单，查看机器配置和节点状态。输入 0 返回或退出。

  --version                   查看管理脚本版本
  --menu                      打开 Node 菜单（纯中转机默认进 Realm）
  --plain                     使用普通数字菜单，放在操作前
  --relay [操作]               独立 Realm Slim 中转管理（默认菜单）
  --relay help                 查看规则、安装和维护命令
  --install                   安装原生 Marzban Node
  --preflight                 检查资源、监听地址和下载连通性
  --prepare-cache DIR         在能访问 GitHub 的 Linux 准备新装缓存和 wheels.lock
  --cache-dir DIR             使用已下载的安装缓存
  --target-arch amd64|arm64   指定缓存的目标架构，默认使用当前机器架构
  --lxc                       使用 LXC 低配模式，Xray 的 GOMAXPROCS=1
  --ipv6 | --ipv4             为新装或 --configure 指定管理端口的监听地址族
  --status                    查看版本、端口、证书和服务状态
  --logs                      查看最近节点日志
  --start | --stop            启动或停止节点
  --restart                   重启节点并检查管理端口
  --autostart on|off          开启或关闭开机自启，也可用于 --install
  --debug on|off              开启或关闭调试日志，也可用于 --install
  --settings                  按项编辑监听、端口、入站 Tag 和证书，保存后应用
  --configure                 修改监听地址族、端口、入站 Tag、DEBUG 或面板证书
  --set-panel-cert [PEM路径]   单独更换面板证书
  --upgrade-node [版本]        更新 Node，缺省为 GitHub 最新正式版
  --upgrade-xray [版本]        更新 Xray，缺省为 GitHub 最新正式版
  --rollback [node|xray|config] 恢复该项的上一个版本
  --backup                    备份节点配置、证书、服务文件和状态
  --uninstall                 确认并备份后卸载本脚本安装的节点
  --tune [custom]             自动选档或交互设置 Xray 内存和 CPU 参数
  --bbr [on|off]              启用 BBR 或恢复本脚本记录的原参数
  --swap on|off               开关本脚本管理的 512 MiB Swap 文件

IPv6 LXC：sh mzn.sh --install --lxc --ipv6
新装缓存可放同名 Node 源码、Xray ZIP、独立 Python 压缩包及 wheels/。
HELP
    exit 0
fi
if [ "${1:-}" = --panel ]; then
    printf '%s\n' '面板工具已独立，请在面板宿主机运行 panel/mzn-panel.sh，或单独下载 mzn-panel.sh。' >&2
    exit 2
fi
if [ -z "${BASH_VERSION:-}" ]; then
    if [ -x /bin/bash ]; then
        exec /bin/bash -- "$0" "$@"
    fi
    bootstrap_bash=1
    for arg do
        case "$arg" in --preflight|--prepare-cache) bootstrap_bash=0 ;; esac
    done
    if [ "$bootstrap_bash" = 1 ] && [ -x /sbin/apk ] && [ "$(id -u)" = 0 ] && [ -t 0 ]; then
        /sbin/apk add --no-cache bash || exit 1
        exec /bin/bash -- "$0" "$@"
    fi
    printf '%s\n' '请在交互式终端以 root 运行，或先安装 bash。' >&2
    exit 1
fi
set -Eeuo pipefail
umask 077
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
if (( BASH_VERSINFO[0] < 4 )); then printf "需要 Bash 4 或更高版本。\n" >&2; exit 1; fi
if (( BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4 )); then set +u; fi

die() { printf '错误：%s\n' "$*" >&2; exit 1; }
warn() { printf '提示：%s\n' "$*" >&2; }

