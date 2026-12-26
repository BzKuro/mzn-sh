# shellcheck shell=bash
install_apt_packages() {
    local package missing=()
    local packages=(ca-certificates curl iproute2 openssl tar gzip coreutils passwd)
    if [[ $init != systemd ]] && (( ! lxc_mode )); then packages+=(libcap2-bin); fi
    local apt_options=(-o Acquire::Languages=none -o Acquire::Retries=2 -o Acquire::http::Timeout=30 -o Acquire::https::Timeout=30)
    case "$ID:$VERSION_ID" in
        debian:10) ;;
        debian:11) packages+=(libcrypt1) ;;
        ubuntu:18.04|ubuntu:20.04|ubuntu:22.04) ;;
        *) packages+=(python3-venv) ;;
    esac
    for package in "${packages[@]}"; do
        if ! dpkg-query -W -f='${db:Status-Status}\n' "$package" 2>/dev/null | grep -qx installed; then
            missing+=("$package")
        fi
    done
    if (( ${#missing[@]} )); then
        local apt_work=$stage
        if (( lxc_mode )); then
            apt_stage=$(mktemp -d /var/lib/marzban-node-apt.XXXXXX)
            apt_work=$apt_stage
            chmod 0711 "$apt_work"
            mkdir -m 0755 "$apt_work/lists" "$apt_work/archives"
            apt_options+=(-o "Dir::State::lists=$apt_work/lists" -o "Dir::Cache::archives=$apt_work/archives"
                -o 'Dir::Cache::pkgcache=' -o 'Dir::Cache::srcpkgcache=' -o Acquire::GzipIndexes=true)
        fi
        if [[ $ID:$VERSION_ID == debian:10 ]]; then
            printf '%s\n' \
                'deb [check-valid-until=no] http://archive.debian.org/debian buster main' \
                'deb [check-valid-until=no] http://archive.debian.org/debian-security buster/updates main' >"$apt_work/buster.list"
            if (( ! lxc_mode )); then
                mkdir "$apt_work/lists"
                apt_options+=(-o "Dir::State::lists=$apt_work/lists")
            fi
            apt_options+=(-o "Dir::Etc::sourcelist=$apt_work/buster.list" -o Dir::Etc::sourceparts=-)
        fi
        apt-get "${apt_options[@]}" update
        DEBIAN_FRONTEND=noninteractive apt-get "${apt_options[@]}" \
            install -y --no-install-recommends "${missing[@]}"
        if [[ -n $apt_stage ]]; then
            rm -rf -- "$apt_stage"
            apt_stage=
        fi
    fi
}
