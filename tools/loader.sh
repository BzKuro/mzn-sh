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

# INSERT_UPDATER

mzn_panel() {
    command -v python3 >/dev/null || die '面板工具需要 Python 3.8+。'
    mzn_file=$mzn_root/panel/ipv6.py
    if [[ -e $mzn_file || -L $mzn_file ]]; then
        mzn_verify "$mzn_file" "$mzn_panel_hash" || die '面板模块校验失败，请同步同一版本的入口和 panel 目录。'
    else
        mzn_origin
        mzn_cache_module panel "$mzn_panel_hash" panel/ipv6.py py
        mzn_remember
    fi
    exec python3 -I "$mzn_file" "$@"
}

if [[ ${1:-} == --panel ]]; then shift; mzn_panel "$@"; fi

mzn_resolve main
# shellcheck disable=SC1090
. "$mzn_file"
