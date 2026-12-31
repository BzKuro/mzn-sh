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
        ("expanded-loop", [("bad", 1, "::", 41441, "0:0:0:0:0:0:0:1", 41441, "tcp")]),
        ("uppercase-localhost", [("bad", 1, "dual", 41441, "LOCALHOST", 41441, "tcp")]),
        ("expanded-same-address", [("bad", 1, "2001:db8::1", 41441, "2001:0db8:0:0:0:0:0:1", 41441, "tcp")]),
        ("expanded-wildcard-target", [("bad", 1, "::", 41441, "0:0:0:0:0:0:0:0", 31441, "tcp")]),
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
running=yes
relay_active(){ [[ $running == yes ]]; }
relay_boot_state(){ echo on; }
relay_control(){ echo "$1" >>"$relay_conf/changes"; if [[ $1 == stop ]]; then running=no; else running=yes; fi; }
relay_socket(){ [[ $2 == 40829 ]]; }
relay_start_checked(){ echo started >>"$relay_conf/changes"; running=yes; }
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


def durable_transactions(work):
    """Inject failures into exact shell transactions; never touch service manager paths."""
    d = work / "durable"
    d.mkdir()
    conf, app, state = d/"conf", d/"app", d/"state"
    for directory in (conf, app, state):
        directory.mkdir()
    old, new = conf/"rules.tsv", d/"candidate"
    history = conf/"rules.previous"
    config = conf/"config.toml"
    binary, prior_binary, candidate_binary = app/"realm", app/"realm.previous", d/"new-realm"
    running, boot = d/"running", d/"boot"
    rows = [("old", 1, "::", 41441, "2001:db8::20", 31441, "tcp")]
    rules_file(old, rows)
    rules_file(new, [("new", 1, "::", 41442, "2001:db8::21", 31442, "tcp")])
    rules_file(history, [("history", 1, "::", 41443, "2001:db8::22", 31443, "tcp")])
    config.write_text(render(old))
    for path, payload in [(binary, "old"), (prior_binary, "history"), (candidate_binary, "new")]:
        path.write_text("#!/bin/sh\necho " + payload + "\n")
        path.chmod(0o755)
    originals = {p: p.read_bytes() for p in (old, config, history, binary, prior_binary)}
    running.touch()
    boot.write_text("on")
    harness = r"""
base=$1; relay_conf=$base/conf; relay_app=$base/app; relay_state=$base/state; relay_name=$(id -gn)
relay_work=; relay_txn=; relay_bin_txn=; relay_tx_started=0; relay_bin_tx=0; relay_installing=0
relay_active(){ [[ -f $base/running ]]; }
relay_control(){ case "$1" in stop) rm -f "$base/running";; start) touch "$base/running";; esac; }
relay_boot_state(){ cat "$base/boot"; }
relay_boot(){ printf '%s' "$1" >"$base/boot"; }
relay_ports(){ :; }
relay_start_checked(){ touch "$base/running"; }
trap relay_cleanup EXIT
"""
    def recover(kind, stopped=False):
        ready = shell(harness + ('relay_keep_stopped; relay_control stop; ' if stopped else '') +
                      f'relay_restore_txn "$relay_{"conf" if kind == "rules" else "app"}/.pending-{kind}" {kind}', d)
        assert ready.returncode == 0
        assert not (conf/".pending-rules").exists()
        assert not (app/".pending-binary").exists()
        assert all(p.read_bytes() == content for p, content in originals.items())
        assert running.exists() != stopped and boot.read_text() == "on"

    rule_fault = r"""
relay_start_checked(){ if grep -q '41442' "$1"; then return 1; fi; touch "$base/running"; }
mv(){ if [[ "$*" == *'.pending-rules/config.prev'* ]]; then return 1; fi; command mv "$@"; }
relay_apply "$base/candidate"
"""
    result = shell(harness + rule_fault, d, check=False)
    pending = conf/".pending-rules"
    assert result.returncode and (pending/"config.prev").read_bytes() == originals[config], result
    assert "保留事务" in result.stderr
    assert not running.exists()
    recover("rules")

    # Abrupt interruption after a live file replacement (no shell EXIT trap).
    crash = r"""
mv(){ command mv "$@" || return; if [[ "$*" == *'.pending-rules/config.live'* ]]; then kill -KILL "$BASHPID"; fi; }
relay_apply "$base/candidate"
"""
    result = shell(harness + crash, d, check=False)
    assert result.returncode == -9 and (pending/"config.prev").read_bytes() == originals[config], result
    recover("rules", stopped=True)
    running.touch()

    binary_fault = r"""
relay_start_checked(){ if grep -q 'echo new' "$relay_app/realm"; then return 1; fi; touch "$base/running"; }
mv(){ if [[ "$*" == *'.pending-binary/installed.prev'* ]]; then return 1; fi; command mv "$@"; }
relay_replace_binary "$base/new-realm"
"""
    result = shell(harness + binary_fault, d, check=False)
    binary_pending = app/".pending-binary"
    assert result.returncode and (binary_pending/"installed.prev").read_bytes() == originals[binary], result
    assert not running.exists()
    recover("binary")
    print("PASS: failed rule/binary rename retains old data, second process restores exact history; SIGKILL and explicit stop")


def supervisor_restart(work):
    d = work/"supervisor"
    d.mkdir()
    rules, config, candidate = d/"rules.tsv", d/"config.toml", d/"candidate"
    rules_file(rules, [("old", 1, "::", 41441, "2001:db8::20", 31441, "tcp")])
    rules_file(candidate, [("new", 1, "::", 41442, "2001:db8::21", 31442, "tcp")])
    config.write_text(render(rules))
    old = (rules.read_bytes(), config.read_bytes())
    harness = r"""
relay_conf=$1; relay_name=$(id -gn); relay_init=systemd
relay_work=; relay_txn=; relay_bin_txn=; relay_tx_started=0; relay_bin_tx=0; relay_installing=0
systemctl(){ if [[ $1 == show ]]; then printf 'ActiveState=%s\n' "$(cat "$relay_conf/state")"; else return 1; fi; }
relay_active(){ [[ $(cat "$relay_conf/state") == active ]]; }
relay_control(){ [[ $1 == stop ]] || return 1; echo stop >>"$relay_conf/events"; echo inactive >"$relay_conf/state"; }
relay_boot_state(){ echo on; }
relay_boot(){ :; }
relay_ports(){ :; }
relay_start_checked(){
  if grep -q '41442' "$1"; then
    echo activating >"$relay_conf/state"; echo failed-new >>"$relay_conf/events"; return 1
  fi
  echo active >"$relay_conf/state"; echo started-old >>"$relay_conf/events"
}
trap relay_cleanup EXIT
"""
    (d/"state").write_text("activating\n")
    result = shell(harness + 'if relay_active; then exit 2; fi; relay_running_intent; relay_stop_barrier', d)
    assert (d/"events").read_text() == "stop\n" and (d/"state").read_text().strip() == "inactive", result
    (d/"events").unlink()
    (d/"state").write_text("activating\n")
    result = shell(harness + 'relay_apply "$relay_conf/candidate"', d, check=False)
    assert result.returncode and (rules.read_bytes(), config.read_bytes()) == old, result
    assert (d/"events").read_text().splitlines() == ["stop", "failed-new", "stop", "started-old"]
    assert (d/"state").read_text().strip() == "active" and not (d/".pending-rules").exists()
    result = shell(harness + 'relay_control(){ :; }; echo activating >"$relay_conf/state"; relay_stop_barrier', d, check=False)
    assert result.returncode, result
    print("PASS: pending supervisor auto-restart is stopped before replacement and recovery; unknown stop is rejected")


def recovery_paths(work):
    d = work / "recovery"
    d.mkdir()
    conf, app, state = d/"conf", d/"app", d/"state"
    for directory in (conf, app, state):
        directory.mkdir()
    rule, config, previous = conf/"rules.tsv", conf/"config.toml", conf/"rules.previous"
    unit = d/"unit"
    marker = "# Managed by mzn-relay installer."
    unit.write_text(marker + "\n")
    (app/"managed").write_text(marker + "\n")
    (app/"realm").write_text("#!/bin/sh\necho test\n")
    (app/"realm").chmod(0o755)
    rows = [("old", 1, "::", 41441, "2001:db8::20", 31441, "tcp")]
    rules_file(rule, rows)
    boot = d/"boot"
    boot.write_text("off")
    harness = r"""
base=$1; relay_conf=$base/conf; relay_app=$base/app; relay_state=$base/state; relay_unit=$base/unit
relay_marker='# Managed by mzn-relay installer.'; relay_name=$(id -gn)
relay_work=; relay_txn=; relay_bin_txn=; relay_tx_started=0; relay_bin_tx=0; relay_installing=0
relay_active(){ [[ -f $base/running ]]; }
relay_control(){ case "$1" in stop) rm -f "$base/running";; start) touch "$base/running";; esac; }
relay_boot_state(){ cat "$base/boot"; }
relay_boot(){ printf '%s' "$1" >"$base/boot"; }
relay_ports(){ :; }
relay_start_checked(){ touch "$base/running"; }
trap relay_cleanup EXIT
"""
    result = shell(harness + 'relay_identity; if relay_installed; then exit 1; fi; relay_apply "$relay_conf/rules.tsv"; relay_installed', d)
    assert config.read_text() == render(rule) and not (d/"running").exists() and boot.read_text() == "off", result
    rules_file(previous, [("previous", 1, "::", 41442, "2001:db8::21", 31442, "tcp")])
    prev = previous.read_bytes()
    rule.unlink()
    result = shell(harness + 'relay_identity; if relay_installed; then exit 1; fi; relay_apply "$relay_conf/rules.previous"', d)
    assert rule.read_bytes() == prev and not (d/"running").exists() and boot.read_text() == "off", result
    # A known unsafe legacy rule must be removable/disabled without enabling it.
    rules_file(rule, [("legacy", 1, "::", 41441, "0:0:0:0:0:0:0:1", 41441, "tcp")])
    config.write_text(shell('relay_render "$1"', rule).stdout)
    unsafe_rules, unsafe_config = rule.read_bytes(), config.read_bytes()
    (d/"running").touch()
    boot.write_text("on")
    # Failed correction cannot restart the newly recognized self-loop.
    rejected = shell(harness + 'relay_start_checked(){ return 1; }; relay_apply "$relay_conf/rules.previous"', d, check=False)
    assert rejected.returncode and rule.read_bytes() == unsafe_rules and config.read_bytes() == unsafe_config
    assert not (d/"running").exists() and boot.read_text() == "off" and not (conf/".pending-rules").exists()
    shell(harness + 'relay_validate "$relay_conf/rules.tsv" legacy; relay_change_rule disable legacy', d)
    assert "legacy\t0\t" in rule.read_text() and "endpoints" not in config.read_text()
    assert not (d/"running").exists() and boot.read_text() == "off"
    # A non-owned/non-protected parent must not be considered a valid installation.
    conf.chmod(0o777)
    result = shell(harness + 'relay_identity; if relay_installed; then exit 1; fi', d)
    conf.chmod(0o755)
    print("PASS: trusted identity despite missing config/rules, rebuild/rollback keep stopped/autostart off, old loop can be disabled, untrusted dir rejected")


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
        durable_transactions(work)
        supervisor_restart(work)
        recovery_paths(work)
        diagnostics_test(work)
        if args.realm:
            real_test(args.realm.resolve(), work)
        else:
            print("SKIP: real socket tests (provide --realm)")
