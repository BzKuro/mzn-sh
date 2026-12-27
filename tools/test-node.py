#!/usr/bin/env python3
"""Offline checks for installation cache and listening ports. No root required."""
import hashlib
from pathlib import Path
import socket
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]


def shell(script, *args):
    return subprocess.run(["bash", "-c", "set -eu -o pipefail; . lib/machine.sh; . lib/downloads.sh; "
                           "warn(){ echo \"$*\" >&2; }; die(){ warn \"$*\"; exit 1; }; " + script,
                           "_", *map(str, args)], cwd=ROOT, capture_output=True, text=True, timeout=10)


def ports(host, family):
    def probe(expected):
        for prefix in ("", "ss(){ return 1; }; "):
            result = shell(prefix + 'if port_taken "$1"; then exit 0; else exit $?; fi', port)
            assert result.returncode == expected, (host, result)
    with socket.socket(family, socket.SOCK_STREAM) as listener:
        listener.bind((host, 0))
        port = listener.getsockname()[1]
        probe(1)
        listener.listen()
        probe(0)
    print("PASS: TCP bind/listen via ss and procfs on", host)


def cache(directory):
    archive = directory / "test.zip"
    archive.write_bytes(b"test asset")
    expected = hashlib.sha256(archive.read_bytes()).hexdigest()
    code = r'''
cache_dir=$1
curl(){ echo 'unexpected network call' >&2; exit 9; }
check_download_endpoint 'test' 'unused' test.zip "$2"
'''
    ok = shell(code, directory, expected)
    assert ok.returncode == 0 and "校验通过" in ok.stdout
    archive.write_bytes(b"incomplete")
    bad = shell(code, directory, expected)
    assert bad.returncode == 2 and "test.zip" in bad.stderr
    # The real CLI must identify both bad files without trying to install them.
    for name in ("marzban-node-v0.5.2.tar.gz", "Xray-linux-64.zip", "Xray-linux-arm64-v8a.zip"):
        (directory / name).write_bytes(b"incomplete")
    result = subprocess.run(["sh", "mzn.sh", "--preflight", "--cache-dir", str(directory)],
                            cwd=ROOT, text=True, capture_output=True, timeout=10)
    assert result.returncode == 1 and result.stderr.count("本地缓存校验失败") == 2, result
    assert "\033" not in result.stdout + result.stderr
    print("PASS: valid cache, incorrect cache and preflight error reporting")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="mzn-node-") as d:
        cache(Path(d))
    ports("127.0.0.1", socket.AF_INET)
    if socket.has_ipv6 and Path("/proc/net/if_inet6").is_file():
        ports("::1", socket.AF_INET6)
    else:
        print("SKIP: IPv6 unavailable")
