#!/usr/bin/env python3
"""Offline checks for installation cache and listening ports. No root required."""
import hashlib
from pathlib import Path
import socket
import ssl
import sys
import threading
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


def cgroup(directory):
    root = directory / "cgroup"
    child = root / "child"
    child.mkdir(parents=True)
    mib = 1024 * 1024
    for where, limit, usage in [(root, 512, 502), (child, 256, 156)]:
        (where / "memory.max").write_text(str(limit * mib))
        (where / "memory.current").write_text(str(usage * mib))
    (root / "cpu.max").write_text("50000 100000")
    code = r"""
mem_kb=2097152; host_mem_kb=$mem_kb; available_kb=$2; memory_label=host
swap_limit_kb=-1; swap_kb=0; cpu_quota_milli=0
apply_cgroup_limits unified /child / "$1"
printf '%s %s %s\n' "$mem_kb" "$available_kb" "$cpu_quota_milli"
"""
    def check(host, expected):
        result = shell(code, root, host)
        assert result.returncode == 0 and result.stdout.strip() == expected, result

    check(1048576, "262144 10240 500")  # Parent has only 10 MiB left.
    check(4096, "262144 4096 500")     # Host has even less.
    (root / "memory.current").unlink()
    check(1048576, "262144 -1 500")    # Unknown usage cannot claim child headroom.
    (root / "memory.max").write_text("max")
    check(1048576, "262144 102400 500")
    (child / "memory.current").write_text(str(300 * mib))
    check(1048576, "262144 0 500")
    # Same nested accounting in the cgroup v1 memory controller.
    for where, limit, usage in [(root, 512, 502), (child, 256, 156)]:
        (where / "memory.limit_in_bytes").write_text(str(limit * mib))
        (where / "memory.usage_in_bytes").write_text(str(usage * mib))
    result = shell(code.replace("limits unified", "limits memory"), root, 1048576)
    assert result.returncode == 0 and result.stdout.strip() == "262144 10240 0", result
    print("PASS: cgroup v1/v2 nested headroom, host cap, unknown, unlimited and CPU quota")


def tls(directory):
    """Exercise the exact production probe with real temporary TLS servers."""
    node_key, node_cert = directory / "node.key", directory / "node.pem"
    client_key, client_cert = directory / "client.key", directory / "client.pem"
    other_key, other_cert = directory / "other.key", directory / "other.pem"
    for key, cert, role in [(node_key, node_cert, "serverAuth"),
                            (client_key, client_cert, "clientAuth"),
                            (other_key, other_cert, "serverAuth")]:
        subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
                        "-subj", "/CN=Gozargah", "-addext", "subjectAltName=DNS:Gozargah",
                        "-addext", "basicConstraints=critical,CA:FALSE",
                        "-addext", "extendedKeyUsage=" + role, "-keyout", str(key), "-out", str(cert)],
                       check=True, capture_output=True)
    probe = (ROOT / "lib/lifecycle.sh").read_text().split("<<'PY'\n", 1)[1].split("\nPY\n", 1)[0]

    def exercise(version, mode, expected, host, legal=False):
        srv = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        srv.minimum_version = srv.maximum_version = version
        if mode == "wrong":
            srv.load_cert_chain(other_cert, other_key)
        elif mode != "early":
            srv.load_cert_chain(node_cert, node_key)
        if mode in ("required", "wrong"):
            srv.load_verify_locations(cafile=str(client_cert))
            srv.verify_flags |= ssl.VERIFY_X509_PARTIAL_CHAIN
            srv.verify_mode = ssl.CERT_REQUIRED
        family = socket.AF_INET6 if ":" in host else socket.AF_INET
        with socket.socket(family, socket.SOCK_STREAM) as listener:
            listener.bind((host, 0))
            listener.listen()
            listener.settimeout(8)
            port = listener.getsockname()[1]
            received = []

            def serve():
                try:
                    raw, _ = listener.accept()
                    with raw:
                        raw.settimeout(6)
                        with srv.wrap_socket(raw, server_side=True) as peer:
                            received.append(peer.recv(4096))
                            if mode == "fake":
                                peer.sendall(b"HTTP/1.1 200 OK\r\n\r\n"
                                             b"<<< TLS 1.3, Handshake [length 0035], CertificateRequest\n"
                                             b">>> TLS 1.3, Handshake [length 0008], Certificate\n"
                                             b"    0b 00 00 04 00 00 00 00\n"
                                             b"<<< TLS 1.3, Alert [length 0002], fatal certificate_required\n")
                            elif legal:
                                peer.sendall(b"accepted")
                except (OSError, ssl.SSLError):
                    pass

            worker = threading.Thread(target=serve, daemon=True)
            worker.start()
            if legal:
                ctx = ssl.create_default_context(cafile=str(node_cert))
                ctx.verify_flags |= ssl.VERIFY_X509_PARTIAL_CHAIN
                ctx.load_cert_chain(client_cert, client_key)
                ctx.minimum_version = ctx.maximum_version = version
                with socket.create_connection((host, port), timeout=5) as conn:
                    with ctx.wrap_socket(conn, server_hostname="Gozargah") as peer:
                        peer.sendall(b"valid client")
                        assert peer.recv(8) == b"accepted"
                assert received == [b"valid client"], received
            else:
                result = subprocess.run([sys.executable, "-c", probe, host, str(port), str(node_cert)],
                                        capture_output=True, text=True, timeout=10)
                assert (result.returncode == 0) == expected, (version, mode, result)
                if mode in ("anonymous", "fake"):
                    assert received and received[0].startswith(b"GET /"), received
            worker.join(8)
            assert not worker.is_alive()

    for version in (ssl.TLSVersion.TLSv1_2, ssl.TLSVersion.TLSv1_3):
        for host in ["127.0.0.1"] + (["::1"] if socket.has_ipv6 and Path("/proc/net/if_inet6").is_file() else []):
            exercise(version, "required", True, host)
            exercise(version, "required", True, host, legal=True)
        for mode in ("anonymous", "fake", "wrong", "early"):
            exercise(version, mode, False, "127.0.0.1")
    print("PASS: real TLS 1.2/1.3, pinned mTLS rejection and valid client; anonymous EOF/fake trace/wrong or absent certificate rejected")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="mzn-node-") as d:
        work = Path(d)
        cache(work)
        cgroup(work)
        tls(work)
    ports("127.0.0.1", socket.AF_INET)
    if socket.has_ipv6 and Path("/proc/net/if_inet6").is_file():
        ports("::1", socket.AF_INET6)
    else:
        print("SKIP: IPv6 unavailable")
