#!/usr/bin/env python3
"""Rebuild independent Node and Panel entry points; optionally bundle Node modules."""
import argparse
import hashlib
import re
from pathlib import Path
import shlex
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parent.parent
TOOLS = ROOT / "tools"
LIB = ROOT / "lib"


def syntax_check(path):
    subprocess.run(["bash", "-n", str(path)], check=True)


def write_script(path, text):
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=path.parent, delete=False) as out:
        out.write(text)
    tmp = Path(out.name)
    try:
        syntax_check(tmp)
        tmp.chmod(0o755)
        tmp.replace(path)
    finally:
        if tmp.exists():
            tmp.unlink()


def build():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--standalone", type=Path, help="Also write a standalone Node/Realm script outside the repository")
    args = parser.parse_args()
    entry = (TOOLS / "entry.sh").read_text(encoding="utf-8")
    entry += "\n" + (TOOLS / "tui.sh").read_text(encoding="utf-8") + "\n"
    panel = (ROOT / "panel/ipv6.py").read_bytes()
    compile(panel, "panel/ipv6.py", "exec")
    modules = {p.stem: p for p in sorted(LIB.glob("*.sh"))}
    pins = ["declare -Ar mzn_hash=("]
    for name, path in modules.items():
        syntax_check(path)
        digest = hashlib.sha256(path.read_bytes()).hexdigest()
        pins.append(f"    [{name}]={digest}")
    pins.extend([")", ""])
    flags = (
        "  --check-update              只检查管理脚本更新\n"
        "  --update                    确认后更新按需加载版，备份旧入口\n"
        "  --repo OWNER/REPO [--ref REF]  可选，放在操作之前，默认 BzKuro/mzn-sh 的 main\n"
    )
    online = entry.replace("  --menu ", flags + "  --menu ")
    loader = (TOOLS / "loader.sh").read_text(encoding="utf-8")
    updater = (TOOLS / "update.sh").read_text(encoding="utf-8")
    if loader.count("# INSERT_UPDATER") != 1:
        raise RuntimeError("Missing updater insertion point")
    online += "\n".join(pins) + loader.replace("# INSERT_UPDATER", updater)
    write_script(ROOT / "mzn.sh", online)
    digest = hashlib.sha256((ROOT / "mzn.sh").read_bytes()).hexdigest()
    (ROOT / "mzn.sh.sha256").write_text(f"{digest}  mzn.sh\n", encoding="ascii")

    # Panel has its own portable shell entry and requires no Node modules.
    # The Python source is the sole implementation; the generated wrapper is offline.
    version = re.search(r"^MZN_VERSION=([0-9.]+)$", entry, re.M)
    if version is None:
        raise RuntimeError("Missing MZN_VERSION")
    panel_entry = (
        "#!/bin/sh\n"
        "# Marzban 面板宿主机 IPv6 接入管理；独立于 Node。\n"
        "MZN_PANEL_VERSION=" + version.group(1) + "\n"
        'if [ "$#" = 1 ] && { [ "$1" = --version ] || [ "$1" = -V ]; }; then\n'
        "    printf 'mzn-panel.sh v%s\\n' \"$MZN_PANEL_VERSION\"\n"
        '    exit 0\n'
        'fi\n'
        "command -v python3 >/dev/null 2>&1 || { printf '%s\\n' '面板工具需要 Python 3.8+。' >&2; exit 1; }\n"
        'export MZN_PANEL_VERSION\n'
        'exec python3 -I -c ' + shlex.quote(panel.decode("utf-8")) + ' "$@"\n'
    )
    panel_path = ROOT / "panel/mzn-panel.sh"
    write_script(panel_path, panel_entry)
    digest = hashlib.sha256(panel_path.read_bytes()).hexdigest()
    panel_path.with_suffix(".sh.sha256").write_text(f"{digest}  mzn-panel.sh\n", encoding="ascii")

    if args.standalone:
        path = args.standalone.resolve()
        if ROOT in path.parents:
            parser.error("Choose an output path outside the repository.")
        # All modules except the two dispatchers contain functions only.
        code = [entry, "mzn_load() { :; }\n"]
        for name in list(modules):
            if name not in ("main", "install"):
                code.append(modules[name].read_text(encoding="utf-8"))
        code.append(modules["main"].read_text(encoding="utf-8"))
        code.append(modules["install"].read_text(encoding="utf-8"))
        write_script(path, "\n".join(code))


if __name__ == "__main__":
    build()
