# shellcheck shell=bash
resolve_release() {
    local repo=$1 tag=${2:-latest} url
    if [[ $tag == latest ]]; then
        url=$(https_get -o /dev/null -w '%{url_effective}' "https://github.com/$repo/releases/latest") ||
            die "无法查询 $repo 的最新版本。"
        [[ $url == "https://github.com/$repo/releases/tag/"* ]] || die '上游仓库未返回正式版本。'
        tag=${url##*/}
    fi
    [[ $tag =~ ^v[0-9]+[.][0-9]+[.][0-9]+([.][0-9]+)?$ ]] ||
        die '请使用正式版本号 vX.Y.Z 或 latest。'
    printf '%s\n' "$tag"
}

upgrade_node() {
    local repo=Gozargah/Marzban-node tag current archive commit source
    tag=$(resolve_release "$repo" "$argument")
    current=$(current_node_version)
    if [[ $tag == "$current" ]]; then printf 'Node 已是 %s。\n' "$tag"; return; fi
    printf '准备 Node %s → %s。\n' "$current" "$tag"
    archive="marzban-node-$tag.tar.gz"
    source="https://codeload.github.com/$repo/tar.gz"
    case "$tag" in
        "$node_baseline")
            fetch_checked "$archive" "$node_hash" "$source/$node_commit"
            ;;
        v0.5.1)
            fetch_checked "$archive" '014f5d25ccead1c0b465456fe29f845d720644944f2bcdc5c4e5f38dd68a8588' \
                "$source/2ca925198817bb83afe8b9c59755ef8ae4950192"
            ;;
        *)
            if https_get "https://api.github.com/repos/$repo/commits/$tag" -o "$stage/node-release.json"; then
                commit=$("$app_dir/venv/bin/python" -c 'import json, sys; print(json.load(sys.stdin)["sha"])' <"$stage/node-release.json")
                [[ $commit =~ ^[a-f0-9]{40}$ ]] || die '无法读取 Node 对应的上游 Git 提交。'
                printf '上游提交 %s\n' "$commit"
                https_get "$source/$commit" -o "$stage/$archive"
            else
                warn 'GitHub API 暂不可用，从同一个官方仓库按发布标签下载。'
                https_get "$source/refs/tags/$tag" -o "$stage/$archive"
            fi
            ;;
    esac
    install -d -m 0755 "$app_dir/.node-releases"
    generation=$(mktemp -d "$app_dir/.node-releases/$tag.XXXXXX")
    chmod 0755 "$generation"
    (
        umask 022
        mkdir "$generation/app"
        unpack_node "$stage/$archive" "$generation/app" "$tag"
        if [[ $init != systemd ]]; then
            cp "$app_dir/app/openrc-launch.py" "$generation/app/"
        fi
        create_venv "$generation/venv"
        # v0.5.1 和 v0.5.2 的上游依赖清单一致，继续使用已经锁定的 wheels。
        if [[ $tag == "$node_baseline" || $tag == v0.5.1 ]]; then
            install_locked_wheels "$generation/venv/bin/python"
        else
            # 只接受 PyPI 的包名和版本约束，拒绝 URL、pip 参数和可编辑安装。
            "$generation/venv/bin/python" - "$generation/app/requirements.txt" <<'PY'
from pathlib import Path
from pip._vendor.packaging.requirements import Requirement
import sys

for line in Path(sys.argv[1]).read_text().splitlines():
    line = line.partition("#")[0].strip()
    if line and Requirement(line).url is not None:
        raise SystemExit("Node requirements contain a direct package URL")
PY
            install_wheels "$generation/venv/bin/python" --index-url https://pypi.org/simple \
                -r "$generation/app/requirements.txt"
        fi
        "$generation/venv/bin/python" -m py_compile "$generation/app/main.py" "$generation/app/rest_service.py"
    )
    ln -s -- "$generation/app" "$stage/app"
    ln -s -- "$generation/venv" "$stage/venv"
    apply_change node "$stage"
}

upgrade_xray() {
    local repo=XTLS/Xray-core tag current hash url
    tag=$(resolve_release "$repo" "$argument")
    current=$(current_xray_version)
    if [[ $tag == "$current" ]]; then printf 'Xray 已是 %s。\n' "$tag"; return; fi
    [[ $(config_value XRAY_EXECUTABLE_PATH) == "$xray_runner" ]] ||
        die 'node.env 配置了其他 Xray 路径。'
    printf '准备 Xray %s → %s。\n' "$current" "$tag"
    url="https://github.com/$repo/releases/download/$tag/$xray_archive"
    if [[ $tag == "$xray_version" ]]; then
        fetch_checked "$xray_archive" "$xray_hash" "$url"
    else
        hash=
        if https_get "https://api.github.com/repos/$repo/releases/tags/$tag" -o "$stage/xray-release.json"; then
            hash=$("$app_dir/venv/bin/python" - "$xray_archive" "$stage/xray-release.json" <<'PY'
import json
import sys

with open(sys.argv[2]) as source:
    assets = json.load(source)["assets"]
for asset in assets:
    if asset["name"] == sys.argv[1] and (asset.get("digest") or "").startswith("sha256:"):
        print(asset["digest"].split(":", 1)[1])
        break
PY
)
        fi
        if [[ -z $hash ]]; then
            https_get "$url.dgst" -o "$stage/xray-digest"
            hash=$(awk '$1 == "SHA2-256=" {print $2}' "$stage/xray-digest")
        fi
        [[ $hash =~ ^[0-9a-fA-F]{64}$ ]] || die '上游 Xray 校验文件没有有效的 SHA-256。'
        fetch_checked "$xray_archive" "$hash" "$url" "$tag-$xray_archive"
    fi
    mkdir -m 0755 "$stage/xray"
    unpack_xray "$stage/$xray_archive" "$stage/xray"
    rm -f -- "$stage/$xray_archive"
    cp -p "$xray_runner" "$stage/xray/xray-low-memory"
    verify_xray_version "$stage/xray/xray" "$tag" || die 'Xray 二进制版本不匹配。'
    printf '%s\n' '{"outbounds":[{"protocol":"freedom"}]}' >"$stage/xray-test.json"
    XRAY_LOCATION_ASSET="$stage/xray" "$stage/xray/xray" run -test -config "$stage/xray-test.json"
    if [[ $init != systemd ]]; then set_xray_permissions "$stage/xray/xray"; fi
    apply_change xray "$stage"
}
