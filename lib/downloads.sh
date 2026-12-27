# shellcheck shell=bash
https_get() {
    curl --fail --location --silent --show-error --proto '=https' --proto-redir '=https' \
        --retry 3 --connect-timeout 12 --max-time 240 "$@"
}

archive_matches() {
    local digest
    digest=$(sha256sum <"$1") || return 1
    [[ ${digest%% *} == "${2,,}" ]]
}

fetch_checked() {
    local filename=$1 hash=$2 url=$3 cached=${4:-$1}
    if [[ -n $cache_dir && -f $cache_dir/$cached ]]; then
        cp -- "$cache_dir/$cached" "$stage/$filename"
    else
        https_get --output "$stage/$filename" "$url" ||
            die "下载 $filename 失败。新装可在能访问 GitHub 的机器用 --prepare-cache 准备缓存，也可下载对应文件后用 --cache-dir。来源 $url"
    fi
    archive_matches "$stage/$filename" "$hash" ||
        die "$filename 的 SHA-256 与固定版本不符。"
}

prepare_cache_asset() {
    local name=$1 digest=$2 url=$3 destination=$4
    if [[ -e $destination/$name || -L $destination/$name ]]; then
        [[ ! -L $destination/$name && -f $destination/$name ]] && archive_matches "$destination/$name" "$digest" ||
            die "已有 $destination/$name，校验不符。请选择其他输出目录。"
    else
        fetch_checked "$name" "$digest" "$url"
        mv -T -- "$stage/$name" "$destination/$name"
    fi
}

prepare_cache() {
    local destination
    command -v curl >/dev/null || die '准备缓存需要 curl。'
    mkdir -p -- "$argument"
    destination=$(cd -- "$argument" && pwd -P)
    stage=$(mktemp -d "$destination/.download.XXXXXX")
    prepare_cache_asset "$node_archive" "$node_hash" "$node_url" "$destination"
    prepare_cache_asset "$xray_archive" "$xray_hash" "$xray_url" "$destination"
    write_wheel_lock
    if [[ -f $destination/wheels.lock && ! -L $destination/wheels.lock ]] &&
       archive_matches "$destination/wheels.lock" a7d2c013110b9ac08e9479de06f96c4bbb00cc0c65ebe94a13bac4cbe55bc84b; then
        # 第 8 版的原始清单。扩充可接受的 CPython 与 libc 平台。
        mv -T -- "$stage/wheels.lock" "$destination/wheels.lock"
    elif [[ -e $destination/wheels.lock || -L $destination/wheels.lock ]]; then
        [[ ! -L $destination/wheels.lock ]] && cmp -s "$stage/wheels.lock" "$destination/wheels.lock" ||
            die "已有 $destination/wheels.lock，内容不同。请选择其他输出目录。"
    else
        mv -T -- "$stage/wheels.lock" "$destination/wheels.lock"
    fi
    printf '已校验 %s 的 Node 源码和 Xray 安装文件。把目录传到目标机，用 --cache-dir 指向它。\n' "$python_arch"
    printf 'wheels.lock 可用于预下载 Python 依赖。目标机能访问 PyPI 时可直接在线安装依赖。\n'
}

check_download_endpoint() {
    local name=$1 url=$2 cached=${3:-} expected=${4:-}
    if [[ -n $cache_dir && -n $cached && -f $cache_dir/$cached ]]; then
        if archive_matches "$cache_dir/$cached" "$expected"; then
            printf '%s 本地缓存 SHA-256 校验通过。\n' "$name"
        else
            warn "$name 本地缓存校验失败，请重新准备 $cached。"
            return 2
        fi
    elif ! command -v curl >/dev/null; then
        warn "未安装 curl，跳过 $name 在线检查。"
        return 0
    elif curl --fail --location --silent --head --proto '=https' --proto-redir '=https' \
        --connect-timeout 4 --max-time 9 --output /dev/null "$url"; then
        printf '%s 可访问。\n' "$name"
    else
        warn "$name 连通性检查失败。"
        return 1
    fi
}

show_preflight() {
    local github_available=1 path cached_error=0 rc
    printf '系统 %s %s，架构 %s，服务管理器 %s，包管理器 %s。\n' "$ID" "$VERSION_ID" "$python_arch" "$init" "$pkg_manager"
    if ! runtime_ready; then warn '安装需要 systemd、OpenRC、runit 或带 update-rc.d 的 SysVinit。'; fi
    detect_resources
    print_resource_plan
    if (( lxc_mode )); then printf 'LXC 模式。新装跳过 Swap、BBR 和额外端口能力配置。\n'; fi
    select_listen_hosts
    if managed_install && [[ -r $conf_dir/node.env ]]; then
        local rest api
        rest=$(config_value SERVICE_HOST)
        api=$(config_value XRAY_API_HOST)
        printf '当前节点 REST %s / %s，Xray API %s / %s。\n' "${rest:-0.0.0.0}" "$(config_value SERVICE_PORT)" \
            "${api:-0.0.0.0}" "$(config_value XRAY_API_PORT)"
        service_host=${rest:-0.0.0.0}
    else
        printf '管理端口绑定地址 %s，默认 REST 62050、Xray API 62051。\n' "$service_host"
    fi
    if [[ $service_host == :: ]] && ! has_global_ipv6; then warn '当前没有检测到全局 IPv6 地址，请检查容器网卡。'; fi
    printf '文件系统可用空间\n'
    for path in /opt /var/lib; do
        if [[ -d $path ]]; then df -Ph -- "$path"; fi
    done
    if [[ -z $xray_archive ]]; then warn '此架构暂缺已校验的 Node 依赖和 Xray 安装包。'; return; fi
    check_download_endpoint 'Node 源码' "$node_url" "$node_archive" "$node_hash" || {
        rc=$?; if (( rc == 2 )); then cached_error=1; else github_available=0; fi
    }
    check_download_endpoint 'Xray 发布文件' "$xray_url" "$xray_archive" "$xray_hash" || {
        rc=$?; if (( rc == 2 )); then cached_error=1; else github_available=0; fi
    }
    if (( cached_error )); then die '安装缓存损坏或版本不匹配，预检未通过。'; fi
    if (( ! github_available )); then
        warn 'GitHub 不可达时，在有 GitHub 出口的机器运行 --prepare-cache，再在 VPS 使用 --cache-dir。'
    fi
    if [[ -n $cache_dir && -d $cache_dir/wheels ]]; then
        printf '检测到 wheels 缓存，安装将使用该目录。\n'
    else
        check_download_endpoint PyPI 'https://pypi.org/simple/uvicorn/' ||
            warn '如需离线 Python 依赖，请使用与目标 Python ABI 匹配的 wheels 目录。'
    fi
}

unpack_node() {
    local archive=$1 target=$2 tag=$3
    tar -xzf "$archive" --strip-components=1 --no-same-owner --no-same-permissions -C "$target"
    [[ -f $target/main.py && -f $target/rest_service.py && -f $target/requirements.txt ]] ||
        die '这个 Node 版本没有预期的 REST 程序和依赖文件。'
    printf '%s\n' "$tag" >"$target/.node-version"
}

verify_xray_version() {
    local version_info
    version_info=$("$1" version)
    awk -v v="${2#v}" 'NR == 1 {ok = ($1 == "Xray" && $2 == v)} END {exit !ok}' <<<"$version_info"
}

unpack_xray() {
    "$app_dir/venv/bin/python" - "$1" "$2" <<'PY'
from shutil import disk_usage
from zipfile import ZipFile
import sys

target = sys.argv[2]
with ZipFile(sys.argv[1]) as archive:
    assets = [archive.getinfo(name) for name in ("xray", "geoip.dat", "geosite.dat")]
    required = sum(asset.file_size for asset in assets)
    free = disk_usage(target).free
    if free < required:
        raise SystemExit(f"磁盘空间不足，解包 Xray 至少需要 {required / 2**20:.1f} MiB，目前剩余 {free / 2**20:.1f} MiB。")
    for asset in assets:
        archive.extract(asset, target)
PY
    chmod 0644 "$2/geoip.dat" "$2/geosite.dat"
    chmod 0755 "$2/xray"
}
