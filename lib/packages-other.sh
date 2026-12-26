# shellcheck shell=bash
install_other_packages() {
    local -a packages=()
    case "$pkg_manager" in
        dnf|microdnf|yum)
            packages=(ca-certificates openssl iproute tar gzip coreutils util-linux shadow-utils)
            if ! command -v curl >/dev/null; then packages+=(curl); fi
            if [[ $init != systemd ]] && (( ! lxc_mode )); then packages+=(libcap); fi
            "$pkg_manager" -y install "${packages[@]}"
            ;;
        pacman)
            pacman -S --needed --noconfirm ca-certificates curl iproute2 openssl coreutils tar gzip \
                util-linux shadow libcap python python-virtualenv
            ;;
        zypper)
            zypper --non-interactive install --no-recommends ca-certificates curl iproute2 openssl \
                coreutils tar gzip util-linux shadow
            ;;
        xbps-install)
            xbps-install -Sy ca-certificates curl iproute2 openssl coreutils tar gzip util-linux \
                shadow python3 python3-virtualenv
            ;;
        emerge)
            emerge --noreplace app-misc/ca-certificates net-misc/curl sys-apps/iproute2 dev-libs/openssl \
                sys-apps/coreutils app-arch/tar app-arch/gzip sys-apps/util-linux sys-apps/shadow dev-python/virtualenv
            ;;
        manual)
            printf '使用本机已有的工具和 Python 环境。\n'
            ;;
    esac
}
