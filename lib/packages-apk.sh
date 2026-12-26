# shellcheck shell=bash
install_apk_packages() {
    local package missing=()
    local apk_options=(--no-cache)
    local alpine_branch=${VERSION_ID#3.}
    alpine_branch=3.${alpine_branch%%.*}
    # 小型镜像常只启用 main，virtualenv 在同版本的 community。
    if [[ $ID == alpine && $VERSION_ID =~ ^3\.[0-9]+ ]] &&
       ! apk info -e py3-virtualenv >/dev/null 2>&1 &&
       ! grep -Eq "^[[:space:]]*[^#@[:space:]][^[:space:]]*/v${alpine_branch//./[.]}/community/?([[:space:]]|$)" /etc/apk/repositories; then
        apk_options+=(--repository "https://dl-cdn.alpinelinux.org/alpine/v$alpine_branch/community")
    fi
    local packages=(ca-certificates coreutils curl iproute2 iproute2-tc musl-utils openssl python3 py3-virtualenv tar)
    if (( ! lxc_mode )); then packages+=(libcap-setcap); fi
    for package in "${packages[@]}"; do
        if ! apk info -e "$package" >/dev/null 2>&1; then missing+=("$package"); fi
    done
    if (( ${#missing[@]} )); then apk add "${apk_options[@]}" "${missing[@]}"; fi
}
