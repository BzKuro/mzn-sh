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
  --check-update              只检查管理脚本更新
  --update                    确认后更新按需加载版，备份旧入口
  --repo OWNER/REPO [--ref REF]  可选，放在操作之前，默认 BzKuro/mzn-sh 的 main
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


# shellcheck shell=bash
# Built into the entry point. In particular, updating an older cached installation
# must not introduce an extra download on the first offline menu invocation.
ui_full=0
ui_active=0
ui_dirty=0
declare -A ui_last=()

ui_size() {
    local dims
    dims=$(stty size 2>/dev/null) || return 1
    read -r ui_height ui_width <<< "$dims"
    [[ $ui_height =~ ^[1-9][0-9]{0,4}$ && $ui_width =~ ^[1-9][0-9]{0,4}$ ]] || return 1
    (( ui_height >= 9 && ui_width >= 30 ))
}

ui_init() {
    local sample=中
    [[ -t 0 ]] || die '交互菜单需要终端，请在 SSH 中分配 TTY 或使用命令行参数。'
    ui_full=0
    [[ ${MZN_PLAIN:-0} != 1 && -t 1 && ${TERM:-dumb} != dumb ]] || return 0
    ui_size || return 0
    # A byte-oriented shell cannot safely truncate Chinese text.
    if (( ${#sample} != 1 )); then
        if (export LC_ALL=C.UTF-8; (( ${#sample} == 1 ))) 2>/dev/null; then
            export LC_ALL=C.UTF-8
        else
            return 0
        fi
    fi
    ui_full=1
    ui_reset=$'\033[0m'
    ui_title=$'\033[1;36m'
    ui_select=$'\033[1;30;106m'
    ui_muted=$'\033[2m'
    ui_good=$'\033[32m'
    ui_bad=$'\033[33m'
    if [[ -n ${NO_COLOR:-} ]]; then
        ui_title=$'\033[1m'; ui_select=$'\033[7m'; ui_muted=; ui_good=; ui_bad=
    fi
    trap 'ui_dirty=1' WINCH
    trap 'exit 129' HUP
}

ui_leave() {
    if (( ui_active )); then
        ui_active=0
        printf '\033[0m\033[?25h\033[?1049l'
    fi
}

# Keep verbose commands, paste and free-text input on the normal terminal.
# Returning to the menu preserves the output in terminal scrollback.
ui_output() {
    if (( ui_full )); then
        ui_leave
        printf '\n%s  MZN   /   %s%s\n\n' "$ui_title" "$1" "$ui_reset"
    fi
}

ui_pause() {
    local unused
    if (( ui_full )); then
        printf '\n%s  按 Enter 返回菜单%s ' "$ui_title" "$ui_reset"
        IFS= read -r unused || exit 0
    fi
}

ui_message() {
    ui_output '提示'
    warn "$1"
    ui_pause
}

ui_run() {
    local label=$1
    shift
    if [[ $1 == --relay && $# == 1 ]]; then ui_leave; else ui_output "$label"; fi
    if ! /bin/bash -- "$0" "$@"; then
        warn '操作未完成，请检查上方提示。'
    elif [[ $1 == --relay && $# == 1 ]]; then
        return 0
    fi
    ui_pause
}

# Set ui_text and ui_len. Bound work even for long names and pasted tags.
# Menu glyphs are ASCII or Chinese. Use a conservative width for other Unicode.
ui_fit() {
    local s=${1:0:$2} limit=$2 i ch width cut=0 cut_width=0
    s=${s//[[:cntrl:]]/ }
    ui_text=; ui_len=0
    for (( i=0; i<${#s}; i++ )); do
        ch=${s:i:1}
        if [[ $ch == [\ -~] ]]; then width=1; else width=2; fi
        if (( ui_len + width > limit )); then break; fi
        ui_text+=$ch; ui_len=$((ui_len+width))
        if (( ui_len <= limit-2 )); then cut=$((i+1)); cut_width=$ui_len; fi
    done
    if (( i < ${#1} && limit >= 2 )); then
        ui_text="${ui_text:0:cut}.."; ui_len=$((cut_width+2))
    fi
}

ui_pad() {
    local fill
    printf -v fill '%*s' "$(($1-ui_len))" ''
    ui_text+=$fill
}

# One frame per keypress. No external commands in the navigation loop.
ui_draw() {
    local width=$((ui_width-1)) x y n i item tone frame='' row line value left
    local hint pos count=${#keys[@]} h=${#ui_info[@]} tail="v$MZN_VERSION  "
    (( width <= 96 )) || width=96
    x=$(((ui_width-width)/2+1))
    if (( ! ui_active )); then
        ui_active=1
        frame+=$'\033[?1049h\033[?25l'
    fi
    if (( ui_dirty )); then frame+=$'\033[2J'; ui_dirty=0; fi
    ui_fit "  MZN  /  $title" "$((width-${#tail}))"; ui_pad "$((width-${#tail}))"
    frame+=$'\033['"1;${x}H$ui_title$ui_text$tail$ui_reset"
    # Preserve at least three selectable lines on very short phone screens.
    (( h <= ui_height-7 )) || h=$((ui_height-7))
    for ((i=0; i<h; i++)); do
        item=${ui_info[i]}; tone=
        case "$item" in
            *未运行*|*已停止*|*未安装*|*异常*|*未检测*|*未识别*|*失败*|*无法*|*断开*) tone=$ui_bad ;;
            *运行中*|*已监听*|*已启用*) tone=$ui_good ;;
        esac
        ui_fit "  $item" "$width"
        frame+=$'\033['"$((i+2));${x}H$tone$ui_text$ui_reset"
    done
    y=$((h+2))
    printf -v line '%*s' "$((width-4))" ''
    line=${line// /─}
    frame+=$'\033['"$y;${x}H$ui_muted  $line$ui_reset"
    space=$((ui_height-y-2))
    (( space <= count )) || space=$count
    if (( index < offset )); then offset=$index; fi
    if (( index >= offset+space )); then offset=$((index-space+1)); fi
    if (( offset > count-space )); then offset=$((count-space)); fi
    for (( i=offset; i<offset+space; i++ )); do
        y=$((y+1))
        printf -v row ' %s %2s  ' ' ' "${keys[i]^^}"
        tone=
        if (( i == index )); then
            tone=$ui_select; row=" >${row:2}"
        elif [[ ${names[i]} == *卸载* || ${names[i]} == *删除* ]]; then
            tone=$ui_bad
        fi
        ui_fit "$row${names[i]}" "$((width-1))"
        left=$ui_len; row=$ui_text
        value=${values[i]}
        if [[ -n $value ]] && (( width-left >= 8 )); then
            ui_fit "$value" "$((width-left-4))"
            printf -v hint '%*s%s  ' "$((width-left-ui_len-2))" '' "$ui_text"
            if (( i != index )); then hint="$ui_muted$hint"; fi
            row+=$hint
        else
            ui_text=$row; ui_pad "$width"; row=$ui_text
        fi
        frame+=$'\033['"$y;${x}H$tone$row$ui_reset"
    done
    pos="$((index+1))/$count  "
    if [[ -n $digits ]]; then pos="[$digits]  "; fi
    if [[ -n $error ]]; then
        hint=$error
    elif (( width >= 59 )); then
        hint="↑↓ 选择   Enter 确认   Esc $back   编号跳转"
        if [[ $refresh == yes && $width -ge 68 ]]; then hint+="   F 刷新"; fi
    elif (( width >= 37 )); then
        hint="↑↓ 选择  Enter 确认  0 $back"
    else
        hint="↑↓  Enter  0 $back"
    fi
    ui_fit "  $hint" "$((width-${#pos}))"
    frame+=$'\033['"$((ui_height-1));${x}H$ui_muted  $line$ui_reset"
    frame+=$'\033['"$ui_height;${x}H"$'\033[K'"$ui_title$ui_text"$'\033['"$ui_height;$((x+width-${#pos}))H$pos$ui_reset"
    printf '%s' "$frame"
}

ui_key() {
    local c code='' rc
    key=
    if IFS= read -rsn1 -t 1 c; then
        key=${c:-enter}
    else
        rc=$?
        if (( rc <= 128 )); then exit 0; fi
        return 0
    fi
    [[ $key == $'\033' ]] || return 0
    if ! IFS= read -rsn1 -t 0.18 c; then key=back; return 0; fi
    key=ignore
    [[ $c == '[' || $c == O ]] || return 0
    while (( ${#code} < 16 )) && IFS= read -rsn1 -t 0.18 c; do
        code+=$c
        [[ $c == [0-9\;] ]] || break
    done
    case "$code" in
        A) key=up ;; B) key=down ;; C) key=enter ;; D) key=back ;;
        H|1~|7~) key=home ;; F|4~|8~) key=end ;;
        5~) key=pgup ;; 6~) key=pgdown ;;
    esac
}

# Caller provides ui_info[] and "key|action|value" arguments. Return by
# variable so the cursor state survives nested menus without a subshell.
ui_menu() {
    local id=$1 title=$2 back=$3 refresh=no
    shift 3
    local -a keys=() names=() values=()
    local index=0 offset=0 space=1 digits='' error='' k name val key i count=$# hit
    local ui_text ui_len
    case "$id" in setup|node|relay|relay_setup|switches) refresh=yes ;; esac
    for i in "$@"; do
        IFS='|' read -r k name val <<< "$i"
        if [[ $id != confirm && ${ui_last[$id]:-} == "$k" ]]; then index=${#keys[@]}; fi
        keys+=("$k"); names+=("$name"); values+=("$val")
    done
    ui_dirty=1
    while (( ui_full )); do
        if (( ui_dirty )) && ! ui_size; then ui_leave; ui_full=0; break; fi
        ui_draw
        while :; do
            ui_key
            if [[ -n $key ]] || (( ui_dirty )); then break; fi
        done
        error=
        case "$key" in
            '') continue ;;
            back|q|Q|$'\004') ui_choice=0; return 0 ;;
            enter|$'\r')
                if [[ $digits == 0 ]]; then ui_choice=0; return 0; fi
                if [[ -n $digits && $digits != "${keys[index]}" ]]; then
                    error='编号无效'; digits=; continue
                fi
                ui_choice=${keys[index]}
                ui_last[$id]=$ui_choice
                return 0 ;;
            up|k) index=$(((index+count-1)%count)) ;;
            down|j) index=$(((index+1)%count)) ;;
            home) index=0 ;;
            end) index=$((count-1)) ;;
            pgup) index=$((index>space ? index-space : 0)) ;;
            pgdown) index=$((index+space<count ? index+space : count-1)) ;;
            f|F) if [[ $refresh == yes ]]; then ui_choice=f; return 0; fi ;;
            $'\177'|$'\b') digits=; continue ;;
            [0-9a-zA-Z])
                if [[ $key == [0-9] && $digits == [1-9]* && ${#digits} -lt 5 ]]; then
                    digits+=$key
                else
                    digits=${key,,}
                fi
                if [[ $digits == 0 ]]; then error="Enter $back"; continue; fi
                hit=no
                for ((i=0; i<count; i++)); do
                    if [[ ${keys[i]} == "$digits" ]]; then index=$i; hit=yes; break; fi
                done
                if [[ $hit != yes ]]; then error='编号无效'; fi
                continue ;;
            *) continue ;;
        esac
        digits=
    done
    printf '\n  %s\n' "$title"
    for i in "${ui_info[@]}"; do printf '  %s\n' "$i"; done
    for ((i=0; i<count; i++)); do
        printf '  %2s  %s  %s\n' "${keys[i]^^}" "${names[i]}" "${values[i]}"
    done
    printf '   0  %s\n选择操作：' "$back"
    IFS= read -r ui_choice || exit 0
    ui_choice=${ui_choice,,}
    if [[ $ui_choice == q || -z $ui_choice ]]; then ui_choice=0; fi
}

ui_confirm() {
    local -a ui_info=("$1")
    if [[ -n ${2:-} ]]; then ui_info+=("$2"); fi
    # The complete target of a potentially destructive operation must be visible.
    local ui_text ui_len
    if (( ui_full )); then ui_fit "$1" "$((ui_width-3))"; fi
    if (( ui_full )) && [[ $ui_text == "$1" ]]; then
        ui_menu confirm '操作确认' '取消' 'n|取消|默认' 'y|确认执行'
        [[ $ui_choice == y ]]
    else
        ui_leave
        printf '%s ' "${ui_info[@]}"
        printf '[y/N]：'
        IFS= read -r ui_choice || exit 0
        [[ $ui_choice == [Yy] ]]
    fi
}

declare -Ar mzn_hash=(
    [downloads]=6c564f42febf0719efc84c12ff812dca9b6f759a9040c9822721aab11af6a457
    [install]=283b275d599e50ad6f8bab60bca21b3f34fda2fe1c61e43b22e74adcdab5c725
    [lifecycle]=57b9c763ba12ff52866511bc68f06e7766275224786c51d9922f6401636637ba
    [machine]=a1cee70c9818fe7bf22b8d6aa2103668f91fea0d2c9ca30ed6f8e1f34deeccd7
    [main]=7eb35a6a3ae7802b4a8d149ad54efd484c9bf7a8e6eff07fbd131c08fa5e6e42
    [menu]=802119a2ad540f1dec18433fa88202edde8e216292669f72e3bcc940696d4cea
    [network]=cabe87c3368112a8c11f759dd3ff8eeae3be72d18d5dacb91ee801eccfb395f2
    [packages-apk]=07189dc383cd303c49135c6ee39edefe94e03a0b7566bdcd1f6317377ce7876c
    [packages-apt]=01cf45fd5aa53a60deabdd0b5d2fb521fffe6b9e458f9ef68b64a7475aee4c75
    [packages-other]=6899c714a076f07a83c3095671d70fa2154e08d5c397de80787a4269e7a52f6c
    [relay]=b1394703195479330f16f2ff29fb1befbcff5ec74703e197f1e66774a89fccd1
    [runtime]=fd006c8a2a6cb2c4990f100e77c6f054f83fd705354067c4846523b9d6e58ffd
    [services]=1fba9ad81c650326a6c5624bc05d87dfff048a7f79cf80b10f645840f75e16b9
    [settings]=27dc1e38c519dafea6db2279e59c0c0760e6002a94b7db9c29f954aa9ca349cf
    [upgrade]=05a456b465699000f78f1b50352fea73b718cbbaebbc87aa0c36935edfab5af8
    [wheels]=b3917f12f5786d43270c9ec8263044c9d784900ab0c2d98f12764a2930543f04
)
# 使用入口内固定的模块摘要。远端更新时，旧入口只接受它对应的版本。
mzn_repo=${MZN_REPO:-}
mzn_ref=${MZN_REF:-}
while (( $# )); do
    case "$1" in
        --repo|--ref)
            [[ $# -gt 1 && $2 != --* ]] || die "$1 缺少参数。"
            if [[ $1 == --repo ]]; then mzn_repo=$2; else mzn_ref=$2; fi
            shift 2
            ;;
        *) break ;;
    esac
done
if [[ $mzn_repo && ! $mzn_ref ]]; then mzn_ref=main; fi
if [[ $# == 1 && ( $1 == --help || $1 == -h ) ]]; then exec /bin/bash -- "$0" --help; fi

mzn_root=$(cd -- "$(dirname -- "$0")" && pwd -P)
if (( EUID == 0 )); then
    mzn_cache=/var/cache/mzn
else
    mzn_cache=${XDG_CACHE_HOME:-$HOME/.cache}/mzn
fi
command -v sha256sum >/dev/null || die '需要 sha256sum 来校验模块。'

mzn_verify() {
    local sum
    [[ -f $1 && ! -L $1 ]] || return 1
    sum=$(sha256sum <"$1") || return 1
    [[ ${sum%% *} == "$2" ]]
}

mzn_fetch() {
    local url=$1 destination=$2
    if command -v curl >/dev/null; then
        curl -fsSL --proto '=https' --proto-redir '=https' --retry 2 --connect-timeout 8 \
            --max-time 35 --output "$destination" "$url"
    elif command -v wget >/dev/null; then
        wget -q -T 30 -O "$destination" "$url"
    else
        warn '在线加载需要 curl 或 wget。也可以将整个仓库传到本机。'
        return 1
    fi
}

mzn_origin() {
    if [[ ${mzn_origin_ready:-} == yes ]]; then return; fi
    mkdir -p -- "$mzn_cache"
    [[ -d $mzn_cache && -O $mzn_cache && ! -L $mzn_cache ]] || die "缓存目录属主异常或是符号链接：$mzn_cache"
    chmod 0700 "$mzn_cache"
    mzn_saved_repo=
    mzn_saved_ref=
    if [[ -f $mzn_cache/source && -O $mzn_cache/source && ! -L $mzn_cache/source ]]; then
        read -r mzn_saved_repo mzn_saved_ref <"$mzn_cache/source" || true
    fi
    mzn_repo=${mzn_repo:-${mzn_saved_repo:-BzKuro/mzn-sh}}
    mzn_ref=${mzn_ref:-${mzn_saved_ref:-main}}
    [[ $mzn_repo =~ ^[A-Za-z0-9_-]+/[A-Za-z0-9_.-]+$ && $mzn_repo != */.. && $mzn_repo != */. ]] ||
        die '仓库名无效。请使用 --repo 用户名/仓库名。'
    [[ $mzn_ref =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*$ && $mzn_ref != *..* ]] ||
        die '请指定分支名、标签或提交号（支持字母、数字、点、下划线和短横线）。'
    mzn_base="https://raw.githubusercontent.com/$mzn_repo/$mzn_ref"
    mzn_origin_ready=yes
}

mzn_remember() {
    local tmp
    if [[ $mzn_repo != "$mzn_saved_repo" || $mzn_ref != "$mzn_saved_ref" ]]; then
        tmp=$(mktemp "$mzn_cache/.source.XXXXXX")
        printf '%s %s\n' "$mzn_repo" "$mzn_ref" >"$tmp"
        mv -fT -- "$tmp" "$mzn_cache/source"
        mzn_saved_repo=$mzn_repo
        mzn_saved_ref=$mzn_ref
    fi
}

mzn_cache_module() {
    local name=$1 expected=$2 src=${3:-lib/$1.sh} ext=${4:-sh} tmp
    mzn_file=$mzn_cache/$name-$expected.$ext
    if ! mzn_verify "$mzn_file" "$expected"; then
        printf '加载模块 %s …\n' "$name" >&2
        tmp=$(mktemp "$mzn_cache/.fetch.XXXXXX")
        if ! mzn_fetch "$mzn_base/$src" "$tmp" || ! mzn_verify "$tmp" "$expected"; then
            rm -f -- "$tmp"
            die "模块 $name 下载或校验失败。请核对 $mzn_repo@$mzn_ref 的连通性与版本，或运行 sh mzn.sh --update。"
        fi
        mv -fT -- "$tmp" "$mzn_file"
    fi
}

mzn_resolve() {
    local name=$1 expected=${mzn_hash[$1]}
    mzn_file=$mzn_root/lib/$name.sh
    if [[ -e $mzn_file || -L $mzn_file ]]; then
        mzn_verify "$mzn_file" "$expected" || die "本地模块 $name 校验失败，请同步同一版本的入口和 lib 目录。"
        return
    fi
    mzn_origin
    mzn_cache_module "$name" "$expected"
    mzn_remember
}

mzn_origin_ready=no
export MZN_REPO=$mzn_repo MZN_REF=$mzn_ref
mzn_load() {
    local module
    for module in "$@"; do
        mzn_resolve "$module"
        # shellcheck disable=SC1090
        . "$mzn_file"
    done
}

# 随入口分发，旧模块暂时不可用时仍能独立更新。
mzn_update() (
    local mode=$1 entry=$mzn_root/${0##*/} work next digest label current version line name
    local -A pins=()
    [[ -f $entry && ! -L $entry ]] || die '请通过入口文件的真实路径运行更新。'
    if [[ $mode == --update ]]; then
        [[ ! -e $mzn_root/lib/main.sh && ! -e $mzn_root/.git ]] ||
            die '这是完整源码目录。请同步整个版本，在 Git 工作区可运行 git pull --ff-only。'
        [[ -O $entry && -w $mzn_root ]] || die '请使用入口文件所有者的账号，并确保所在目录可写。'
    fi
    mzn_origin
    current=$(sha256sum <"$entry")
    printf '当前 mzn.sh v%s  ·  更新源 %s@%s\n' "$MZN_VERSION" "$mzn_repo" "$mzn_ref"
    if [[ $mode == --update ]]; then
        work=$(mktemp -d "$mzn_root/.mzn-update.XXXXXX")
    else
        work=$(mktemp -d "$mzn_cache/.mzn-update.XXXXXX")
    fi
    trap 'rm -rf -- "$work"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    mzn_fetch "$mzn_base/mzn.sh.sha256" "$work/checksum" || die '获取脚本校验值失败，原入口保持不变。'
    read -r digest label <"$work/checksum" || die '校验文件不完整。'
    [[ $digest =~ ^[0-9a-f]{64}$ && $label == mzn.sh ]] || die '校验文件格式异常。'
    if [[ ${current%% *} == "$digest" ]]; then
        if [[ $mode == --update ]]; then mzn_remember; fi
        printf '本地入口与更新源一致。\n'
        exit 0
    fi
    next=$work/mzn.sh
    mzn_fetch "$mzn_base/mzn.sh" "$next" && mzn_verify "$next" "$digest" &&
        /bin/bash -n -- "$next" || die '新入口下载、校验或语法检查失败，原入口保持不变。'
    version=$(sed -n 's/^MZN_VERSION=//p' "$next")
    [[ $version =~ ^[0-9]+[.][0-9]+[.][0-9]+$ ]] || die '无法识别远端脚本版本。'
    printf '远端 mzn.sh v%s  ·  SHA-256 %s\n' "$version" "$digest"
    if [[ $mode == --check-update ]]; then
        printf '入口内容有变化。按需加载版可运行 sh mzn.sh --update。\n'
        exit 0
    fi
    [[ -t 0 ]] || die '更新须在交互式终端中确认。'
    printf '确认信任以上来源并替换管理脚本？节点和 Xray 继续运行。[y/N]：'
    IFS= read -r answer || exit 1
    if [[ $answer != [Yy] ]]; then printf '已取消更新。\n'; exit 0; fi

    # 按文本读取候选入口内的摘要。在切换之前准备菜单和之前用过的模块。
    while IFS= read -r line; do
        if [[ $line =~ ^[[:space:]]+\[([a-z][a-z0-9-]*)\]=([a-f0-9]{64})$ ]]; then
            pins[${BASH_REMATCH[1]}]=${BASH_REMATCH[2]}
        fi
    done <"$next"
    for name in main machine menu; do
        [[ -n ${pins[$name]:-} ]] || die "缺少必要模块 $name 的校验值。"
    done
    for name in "${!pins[@]}"; do
        case "$name" in
            main|machine|menu) ;;
            *) compgen -G "$mzn_cache/$name-*.sh" >/dev/null || continue ;;
        esac
        mzn_cache_module "$name" "${pins[$name]}"
        /bin/bash -n -- "$mzn_file" || die "模块 $name 语法检查失败。"
    done
    if [[ -e $entry.previous || -L $entry.previous ]]; then
        [[ -f $entry.previous && -O $entry.previous && ! -L $entry.previous ]] &&
            grep -q '^MZN_VERSION=' "$entry.previous" || die "请先检查已有的 $entry.previous 文件。"
    fi
    mzn_verify "$entry" "${current%% *}" || die '入口已被其他进程修改，已停止更新。'
    cp -p -- "$entry" "$work/previous"
    chmod 0755 "$next"
    mzn_remember
    mv -fT -- "$work/previous" "$entry.previous"
    mv -fT -- "$next" "$entry"
    printf '已更新到 v%s，旧入口保存在 %s.previous。\n' "$version" "$entry"
)

if [[ ${1:-} == --update || ${1:-} == --check-update ]]; then
    [[ $# == 1 ]] || die '请单独执行脚本更新命令。'
    mzn_update "$1"
    exit 0
fi


mzn_resolve main
# shellcheck disable=SC1090
. "$mzn_file"
