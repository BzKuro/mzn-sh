# shellcheck shell=bash
install_packages() {
    local dependency
    case "$pkg_manager" in
        apt-get) install_apt_packages ;;
        apk) install_apk_packages ;;
        *) install_other_packages ;;
    esac
    hash -r
    for dependency in curl openssl ss tar gzip sha256sum install getent; do
        command -v "$dependency" >/dev/null || die "缺少 $dependency，请用本机的软件源安装后重试。"
    done
}

create_venv() {
    local target=$1 python release=20261026 archive home_dir=$app_dir/python
    # 优先用本机已安装的标准 CPython，兼容分离打包的 venv 与 virtualenv。
    for python in /usr/bin/python3 /usr/bin/python3.{12,13,11,14,15} /usr/local/bin/python3; do
        [[ -x $python ]] || continue
        if ! "$python" -c 'import ssl,sys,sysconfig; sys.exit(not (sys.implementation.name=="cpython" and (3,11) <= sys.version_info[:2] <= (3,15) and not sysconfig.get_config_var("Py_GIL_DISABLED")))' 2>/dev/null; then
            continue
        fi
        if "$python" -c 'import virtualenv' 2>/dev/null; then
            "$python" -m virtualenv --no-download "$target" && return 0
        elif "$python" -c 'import venv,ensurepip' 2>/dev/null; then
            "$python" -m venv "$target" && return 0
        else
            continue
        fi
        # 目标仅为本次新建的虚拟环境，清理失败的半成品。
        rm -rf -- "${target:?}"
    done
    if compgen -G '/lib/ld-musl-*.so.1' >/dev/null; then
        die 'musl 系统需要 CPython 3.11–3.15 及对应的 virtualenv，请检查软件源。'
    fi
    archive="cpython-3.12.16+${release}-${python_arch}-unknown-linux-gnu-install_only_stripped.tar.gz"
    if [[ ! -x $home_dir/bin/python3.12 ]]; then
        printf '使用独立 CPython 3.12，安装在 %s。\n' "$home_dir"
        fetch_checked "$archive" "$python_hash" "https://github.com/astral-sh/python-build-standalone/releases/download/$release/$archive"
        mkdir "$stage/python"
        tar -xzf "$stage/$archive" --strip-components=1 --no-same-owner --no-same-permissions -C "$stage/python"
        "$stage/python/bin/python3.12" -c 'import ssl,venv,ensurepip' || die '独立 Python 与本机系统库不兼容。'
        mv -T -- "$stage/python" "$home_dir"
        rm -f -- "$stage/$archive"
    fi
    "$home_dir/bin/python3.12" -m venv "$target"
}

install_locked_wheels() {
    local python=$1
    local source=(--index-url https://pypi.org/simple)
    if [[ -n $cache_dir && -d $cache_dir/wheels ]]; then
        source=(--no-index --find-links "$cache_dir/wheels")
    fi
    write_wheel_lock
    install_wheels "$python" "${source[@]}" --require-hashes --no-deps -r "$stage/wheels.lock"
}

install_wheels() {
    local python=$1
    shift
    local ca_bundle cert_args=()
    for ca_bundle in /etc/ssl/certs/ca-certificates.crt /etc/pki/tls/certs/ca-bundle.crt /etc/ssl/ca-bundle.pem /etc/ssl/cert.pem; do
        if [[ -s $ca_bundle ]]; then cert_args=(--cert "$ca_bundle"); break; fi
    done
    PIP_CONFIG_FILE=/dev/null "$python" -m pip --isolated --disable-pip-version-check install \
        --no-input --no-cache-dir --no-compile --only-binary=:all: \
        "${cert_args[@]}" --timeout 25 --retries 3 "$@"
    PIP_CONFIG_FILE=/dev/null "$python" -m pip --isolated --disable-pip-version-check check
}
