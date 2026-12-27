#!/usr/bin/env python3
"""Rootless tests for the relay manager; pass the verified Realm Slim binary for real socket tests."""
import argparse
from pathlib import Path
import socket
import socketserver
import subprocess
import tempfile
import threading
import time
import tomllib

ROOT = Path(__file__).resolve().parents[1]
MODULE = ROOT / "lib/relay.sh"
HEADER = "# mzn-relay rules v1\n# dns=ipv4_and_ipv6\n"


def shell(code, *args, check=True):
    return subprocess.run(
        ["bash", "-c", 'set -Eeuo pipefail; die(){ echo "$*" >&2; exit 1; }; warn(){ echo "$*" >&2; }; . "$1"; shift; ' + code,
         "test", str(MODULE), *map(str, args)],
        text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=check,
    )


def rules_file(path, rows):
    path.write_text(HEADER + "".join("\t".join(map(str, r)) + "\n" for r in rows))


def render(path):
    return shell('relay_validate "$1"; relay_render "$1"', path).stdout


class TCPHandler(socketserver.BaseRequestHandler):
    def handle(self):
        self.request.settimeout(3)
        data = self.request.recv(4096)
        if data:
            self.request.sendall(data)


class UDPHandler(socketserver.BaseRequestHandler):
    def handle(self):
        data, sock = self.request
        sock.sendto(data, self.client_address)


class TCP6(socketserver.ThreadingTCPServer):
    address_family = socket.AF_INET6


class UDP6(socketserver.ThreadingUDPServer):
    address_family = socket.AF_INET6


def echo(cls, address, handler):
    server = cls((address, 0), handler)
    server.daemon_threads = True
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    return server


def free_port(family, socktype, used):
    while True:
        with socket.socket(family, socktype) as s:
            s.bind(("::1" if family == socket.AF_INET6 else "127.0.0.1", 0))
            p = s.getsockname()[1]
        if p not in used:
            used.add(p)
            return p


def tcp_test(host, port, payload=b"realm-tcp-test"):
    with socket.create_connection((host, port), timeout=2) as s:
        s.sendall(payload)
        data = b""
        while len(data) < len(payload):
            fragment = s.recv(4096)
            if not fragment:
                break
            data += fragment
        assert data == payload, (host, port, data)


def udp_test(host, port):
    family = socket.AF_INET6 if ":" in host else socket.AF_INET
    with socket.socket(family, socket.SOCK_DGRAM) as s:
        s.settimeout(3)
        s.sendto(b"realm-udp-test", (host, port))
        data, _ = s.recvfrom(4096)
        assert data == b"realm-udp-test"


def real_test(binary, work):
    servers = [
        echo(socketserver.ThreadingTCPServer, "127.0.0.1", TCPHandler),
        echo(TCP6, "::1", TCPHandler),
        echo(UDP6, "::1", UDPHandler),
        echo(socketserver.ThreadingUDPServer, "127.0.0.1", UDPHandler),
    ]
    # A fifth and sixth backend share one numeric port, but distinct protocols.
    servers.append(echo(socketserver.ThreadingTCPServer, "127.0.0.1", TCPHandler))
    both_backend = socketserver.ThreadingUDPServer(("127.0.0.1", servers[4].server_address[1]), UDPHandler)
    both_backend.daemon_threads = True
    threading.Thread(target=both_backend.serve_forever, daemon=True).start()
    servers.append(both_backend)
    used = {s.server_address[1] for s in servers}
    ports = [free_port(socket.AF_INET6 if i in (1, 2, 3, 4) else socket.AF_INET,
                       socket.SOCK_DGRAM if i in (3, 5) else socket.SOCK_STREAM, used) for i in range(8)]
    p4, p6, p64, u6, dual, u4, disabled, both = ports
    f = work / "real.tsv"
    rules_file(f, [
        ("tcp4", 1, "127.0.0.1", p4, "127.0.0.1", servers[0].server_address[1], "tcp"),
        ("tcp6", 1, "::1", p6, "::1", servers[1].server_address[1], "tcp"),
        ("tcp64", 1, "::1", p64, "127.0.0.1", servers[0].server_address[1], "tcp"),
        ("udp6", 1, "::1", u6, "::1", servers[2].server_address[1], "udp"),
        ("dual", 1, "dual", dual, "127.0.0.1", servers[0].server_address[1], "tcp"),
        ("udp4", 1, "127.0.0.1", u4, "127.0.0.1", servers[3].server_address[1], "udp"),
        ("both", 1, "127.0.0.1", both, "127.0.0.1", servers[4].server_address[1], "both"),
        ("disabled", 0, "127.0.0.1", disabled, "127.0.0.1", servers[0].server_address[1], "tcp"),
    ])
    conf = work / "real.toml"
    # Limit the test's dual-stack listener to an ephemeral port; never leave the process running.
    text = render(f)
    parsed = tomllib.loads(text)
    assert len(parsed["endpoints"]) == 7
    assert parsed["endpoints"][1]["network"]["ipv6_only"] is True
    assert parsed["endpoints"][3]["network"]["no_tcp"] is True
    assert parsed["endpoints"][4]["network"]["ipv6_only"] is False
    conf.write_text(text)
    log = work / "realm.log"
    with log.open("w+") as out:
        proc = subprocess.Popen([str(binary), "-c", str(conf)], stdout=out, stderr=subprocess.STDOUT)
        try:
            for _ in range(30):
                if proc.poll() is not None:
                    raise RuntimeError("Realm exited: " + log.read_text())
                try:
                    tcp_test("127.0.0.1", p4)
                    break
                except OSError:
                    time.sleep(.1)
            else:
                raise RuntimeError("Realm never listened: " + log.read_text())
            for host, port in [("::1", p6), ("::1", p64), ("::1", dual), ("127.0.0.1", dual)]:
                tcp_test(host, port)
            udp_test("::1", u6)
            udp_test("127.0.0.1", u4)
            tcp_test("127.0.0.1", both)
            udp_test("127.0.0.1", both)
            check = shell('relay_socket tcp "$1" realm; relay_socket udp "$2" realm', p4, u6)
            assert check.returncode == 0
            proc_status = Path(f"/proc/{proc.pid}/status").read_text()
            print("Realm sample:", ", ".join(line.strip() for line in proc_status.splitlines() if line.startswith(("VmRSS:", "Threads:"))))
            try:
                socket.create_connection(("127.0.0.1", disabled), timeout=.5)
            except OSError:
                pass
            else:
                raise AssertionError("Disabled rule unexpectedly listened")
            print("PASS: real Realm TCP IPv4/IPv6/IPv6→IPv4/dual, UDP IPv4/IPv6, mixed TCP+UDP, disabled rule")
        finally:
            proc.terminate()
            try:
                proc.wait(timeout=4)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()
            for server in servers:
                server.shutdown()
                server.server_close()


def validation_test(work):
    f = work / "valid.tsv"
    r = ("demo", 1, "::", 41441, "2001:db8::20", 31441, "tcp")
    rules_file(f, [r])
    assert tomllib.loads(render(f))["endpoints"][0]["remote"] == "[2001:db8::20]:31441"
    for label, entries in [
        ("duplicate-port", [r, ("two", 1, "0.0.0.0", 41441, "example.org", 443, "udp")]),
        ("duplicate-name", [r, ("demo", 0, "::", 41442, "example.org", 443, "tcp")]),
        ("bad-ip", [("bad", 1, "999.1.1.1", 41441, "host.test", 443, "tcp")]),
        ("bad-v6", [("bad", 1, "2001:::1", 41441, "host.test", 443, "tcp")]),
        ("bad-host", [("bad", 1, "::", 41441, 'host\"evil', 443, "tcp")]),
        ("bad-port", [("bad", 1, "::", 65536, "host.test", 443, "tcp")]),
        ("loop", [("bad", 1, "::", 41441, "::1", 41441, "tcp")]),
    ]:
        rules_file(f, entries)
        result = shell('relay_validate "$1"', f, check=False)
        assert result.returncode, (label, result.stdout, result.stderr)
    print("PASS: validation and conservative duplicate/loop rejection")


def rollback_test(work):
    # Simulate the service manager only, to exercise the real transaction code
    # with ordinary files and the current user's group, never touching host services.
    d = work / "transaction"
    d.mkdir()
    old = d / "rules.tsv"
    new = d / "candidate"
    rules_file(old, [("old", 1, "::", 41441, "2001:db8::20", 31441, "tcp")])
    rules_file(new, [("new", 1, "::", 41442, "2001:db8::20", 31442, "tcp")])
    config = d / "config.toml"
    config.write_text(render(old))
    old_bytes, config_bytes = old.read_bytes(), config.read_bytes()
    code = r'''
relay_conf=$1; relay_name=$(id -gn); relay_work=; relay_txn=; relay_tx_started=0
relay_bin_tx=0; relay_installing=0
relay_active(){ [[ -f "$relay_conf/running" ]]; }
relay_control(){ case "$1" in start) touch "$relay_conf/running";; stop) rm -f "$relay_conf/running";; esac; }
relay_boot_state(){ cat "$relay_conf/boot"; }
relay_boot(){ printf '%s' "$1" >"$relay_conf/boot"; }
relay_ports(){ if [[ "$2" == free ]] && grep -q '41442' "$1"; then return 1; fi; return 0; }
relay_wait(){ relay_active; }
touch "$relay_conf/running"; printf on >"$relay_conf/boot"
trap relay_cleanup EXIT
relay_apply "$relay_conf/candidate"
'''
    failed = shell(code, d, check=False)
    assert failed.returncode != 0, failed.stdout
    assert old.read_bytes() == old_bytes and config.read_bytes() == config_bytes
    assert (d / "running").exists() and (d / "boot").read_text() == "on"
    assert not list(d.glob(".txn.*"))
    print("PASS: port failure restores old rules/config, prior running and boot state")
    code = code.replace("if [[ \"$2\" == free ]] && grep -q '41442' \"$1\"; then return 1; fi; ", "")
    applied = shell(code, d, check=False)
    assert applied.returncode == 0, (applied.stdout, applied.stderr)
    assert old.read_bytes() == new.read_bytes()
    assert (d / "rules.previous").read_bytes() == old_bytes
    print("PASS: successful rule update retains previous version")


def editing_test(work):
    d = work / "edit"
    d.mkdir()
    rules = d / "rules.tsv"
    config = d / "config.toml"
    rows = [("01", 1, "::", 40827, "2001:db8::10", 30827, "tcp"),
            ("1", 1, "::", 40828, "2001:db8::11", 30828, "tcp")]
    rules_file(rules, rows)
    before = rules.read_bytes()
    rules.write_bytes(before.rstrip(b"\n"))
    assert len(tomllib.loads(render(rules))["endpoints"]) == 2
    rules.write_bytes(before)
    assert shell('relay_rule "$1" 1', rules).stdout.split("\t")[0] == "1"
    config.write_text(render(rules))
    history = d / "rules.previous"
    history.write_text("previous version\n")
    harness = r'''
relay_conf=$1; relay_name=$(id -gn)
relay_work=; relay_txn=; relay_tx_started=0; relay_bin_tx=0; relay_installing=0
relay_active(){ return 0; }
relay_boot_state(){ echo on; }
relay_control(){ echo "$1" >>"$relay_conf/changes"; }
relay_socket(){ [[ $2 == 40829 ]]; }
relay_start_checked(){ echo started >>"$relay_conf/changes"; }
relay_boot(){ :; }
trap relay_cleanup EXIT
'''
    for command in ("enable 01", "edit 01 :: 40827 2001:db8::10 30827 tcp"):
        output = shell(harness + "relay_change_rule " + command, d).stdout
        assert "没有变化" in output
        assert rules.read_bytes() == before
        assert history.read_text() == "previous version\n"
        assert not (d / "changes").exists()
    busy = shell(harness + "relay_change_rule add new :: 40829 2001:db8::11 30829 tcp", d, check=False)
    assert busy.returncode and "端口冲突" in busy.stderr
    assert not (d / "changes").exists() and rules.read_bytes() == before
    # A generated-file repair must not overwrite the last real rule revision.
    config.write_text("broken\n")
    shell(harness + 'relay_apply "$relay_conf/rules.tsv"', d)
    assert history.read_text() == "previous version\n" and config.read_text() == render(rules)
    shell(harness + "relay_change_rule disable 1", d)
    assert rules.read_text().splitlines()[2].startswith("01\t1\t")
    assert rules.read_text().splitlines()[3].startswith("1\t0\t")
    shell(harness + "relay_change_rule remove 1", d)
    assert rules.read_text().splitlines()[2:] == [before.decode().splitlines()[2]]
    print("PASS: numeric names, final record, idempotence, pre-stop conflict check and repair history")


def diagnostics_test(work):
    d = work / "diagnostics"
    d.mkdir()
    rules_file(d / "rules.tsv", [("hk", 1, "::", 40827, "2001:db8::22", 30827, "tcp")])
    code = r'''
relay_conf=$1; service=$2; owner=$3
relay_active(){ [[ $service == running ]]; }
ss(){ printf 'LISTEN 0 128 [::]:40827 %s\n' "$owner"; }
relay_probe_tcp(){ return 0; }
relay_check hk
'''
    other = 'users:(("other",pid=42,fd=6))'
    realm = 'users:(("realm",pid=42,fd=6))'
    for state, owner, success, marker in [
        ("running", realm, True, "Realm 正在监听"),
        ("running", other, False, "未检测到 Realm"),
        ("stopped", realm, False, "Realm 未运行"),
        ("running", "", True, "未提供进程归属"),
    ]:
        result = shell(code, d, state, owner, check=False)
        assert (result.returncode == 0) == success and marker in result.stdout, result
    # Exercise the real TCP probe over loopback without any external destination.
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        listener.listen()
        port = listener.getsockname()[1]
        shell('relay_probe_tcp 127.0.0.1 "$1" ipv4_and_ipv6', port)
    assert shell('relay_probe_tcp 127.0.0.1 "$1" ipv4_and_ipv6', port, check=False).returncode
    print("PASS: process-aware diagnostics and live loopback TCP success/failure")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--realm", type=Path, help="Path to already verified Realm Slim v2.9.6")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="mzn-relay-test-") as directory:
        work = Path(directory)
        validation_test(work)
        rollback_test(work)
        editing_test(work)
        diagnostics_test(work)
        if args.realm:
            real_test(args.realm.resolve(), work)
        else:
            print("SKIP: real socket tests (provide --realm)")
