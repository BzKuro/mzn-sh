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
    if compgen -G "$mzn_cache/panel-*.py" >/dev/null; then
        local panel_pin
        panel_pin=$(sed -n 's/^readonly mzn_panel_hash=//p' "$next")
        if [[ -n $panel_pin ]]; then
            [[ $panel_pin =~ ^[a-f0-9]{64}$ ]] || die '面板模块校验值异常。'
            mzn_cache_module panel "$panel_pin" panel/ipv6.py py
        fi
    fi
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
