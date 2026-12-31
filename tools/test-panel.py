#!/usr/bin/env python3
"""Panel regression tests. Local sockets only, no systemd unit or host changes."""
import argparse
import contextlib
import io
import json
from pathlib import Path
import shutil
import socket
import socketserver
import ssl
import subprocess
import sys
import tempfile
import threading
import time
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from panel import ipv6 as panel


def fields():
    remote = panel.ipv6("[2001:db8::11]")
    item = panel.Relay("mzn-ipv6-2", "127.0.0.2", remote, "测试")
    out = io.StringIO()
    with contextlib.redirect_stdout(out):
        panel.details(item)
    lines = out.getvalue().splitlines()
    assert any("Address" in s and "127.0.0.2" in s for s in lines)
    assert any("Hosts / Address" in s and "[2001:db8::11]" in s for s in lines)
    for value in ("[2001:db8::11]:443", "::", "::1", "fe80::1", "192.0.2.1"):
        try:
            panel.ipv6(value)
        except panel.Problem:
            continue
        raise AssertionError(value)
    with patch.object(panel, "free", return_value=True), tempfile.TemporaryDirectory() as root:
        with patch.object(panel, "UNITS", Path(root)):
            first = panel.replace(item, local="127.0.0.1")
            assert panel.allocate([first, item], item.pair)[0] == "127.0.0.3"
    print("PASS: separate Nodes/Hosts addresses, IPv6 validation, loopback allocation")


def transaction():
    """Use real temporary unit bytes, an isolated mock manager and injected errors."""
    item = panel.Relay("mzn-ipv6-2", "127.0.0.2", "2001:db8::11", "test")
    sockets = item.instances()
    with tempfile.TemporaryDirectory(prefix="mzn-panel-txn-") as root:
        directory = Path(root) / "units"
        directory.mkdir()
        backups = Path(root) / "backups"
        for operation in ("off", "delete", "edit", "on"):
            active = set(sockets) if operation != "on" else set()
            boot = set(sockets) if operation != "on" else set()
            original_active, original_boot = active.copy(), boot.copy()
            calls = []
            failed = False

            def state(_):
                return sorted(active), sorted(boot)

            def ctl(action, *units, **kwargs):
                nonlocal failed
                calls.append((action, units))
                # The initial operation fails after changing one instance.
                if not failed:
                    if operation == "on" and action == "enable":
                        boot.add(sockets[0])
                        active.add(sockets[0])
                        failed = True
                        raise panel.Problem("partial enable")
                    if operation in ("off", "edit") and action == "stop":
                        active.discard(sockets[0])
                        failed = True
                        raise panel.Problem("partial stop")
                    if operation == "delete" and action == "disable":
                        boot.discard(sockets[0])
                        failed = True
                        raise panel.Problem("partial disable")
                # A second stop also fails; recovery must continue anyway.
                if failed and operation in ("off", "edit") and action == "stop" and units == (sockets[0],):
                    raise panel.Problem("persistent stop failure")
                if action == "stop":
                    active.difference_update(units)
                elif action == "disable":
                    boot.difference_update(units)
                elif action == "enable":
                    boot.update(units)
                elif action == "start":
                    active.update(units)
                return ""

            with patch.object(panel, "UNITS", directory), patch.object(panel, "BACKUPS", backups), \
                    patch.object(panel, "locked", contextlib.nullcontext), \
                    patch.object(panel, "inventory", return_value=([item], [])), \
                    patch.object(panel, "check_units"), patch.object(panel, "state", side_effect=state), \
                    patch.object(panel, "ctl", side_effect=ctl), patch.object(panel, "direct", return_value="pin"), \
                    patch.object(panel, "read_unit", side_effect=lambda path: path.read_text()):
                for path, body in zip(item.paths(), item.render()):
                    path.write_text(body)
                out = io.StringIO()
                try:
                    with contextlib.redirect_stdout(out):
                        panel.change(item, operation, panel.replace(item, remote="2001:db8::22")
                                     if operation == "edit" else None)
                except panel.Problem:
                    pass
                else:
                    raise AssertionError("injected operation did not report error")
                assert failed and active == original_active and boot == original_boot, (operation, active, boot, calls)
                assert tuple(path.read_text() for path in item.paths()) == item.render()
                assert "已核对原单元文件、监听与自启状态一致" in out.getvalue(), out.getvalue()
                if operation in ("delete", "edit"):
                    records = [json.loads(f.read_text()) for f in backups.glob("*/state.json")]
                    assert {"active_sockets": sorted(original_active),
                            "enabled_sockets": sorted(original_boot)} in records, records
            for path in directory.iterdir():
                path.unlink()
    print("PASS: Panel partial stop/disable/enable and persistent stop fault restore original units, active and boot")


def add_transaction():
    item = panel.Relay("mzn-ipv6-2", "127.0.0.2", "2001:db8::11", "test")
    sockets = item.instances()
    for persistent in (False, True):
        active, boot = set(), set()
        with tempfile.TemporaryDirectory(prefix="mzn-panel-add-") as root:
            directory = Path(root)

            def ctl(action, *units, **kwargs):
                if action == "enable":
                    active.add(sockets[0])
                    boot.add(sockets[0])
                    raise panel.Problem("partial enable")
                if action == "disable":
                    boot.difference_update(units)
                if action == "stop":
                    if persistent and sockets[0] in units:
                        raise panel.Problem("persistent stop")
                    active.difference_update(units)
                return ""

            with patch.object(panel, "UNITS", directory), \
                    patch.object(panel, "locked", contextlib.nullcontext), \
                    patch.object(panel, "inventory", return_value=([], [])), \
                    patch.object(panel, "allocate", return_value=(item.local, item.stem)), \
                    patch.object(panel, "check_units"), patch.object(panel, "direct", return_value="pin"), \
                    patch.object(panel, "ctl", side_effect=ctl), \
                    patch.object(panel, "state", side_effect=lambda _: (sorted(active), sorted(boot))):
                out = io.StringIO()
                try:
                    with contextlib.redirect_stdout(out):
                        panel.add(item)
                except panel.Problem as error:
                    assert "partial enable" in str(error)
                else:
                    raise AssertionError("injected operation did not report error")
                if persistent:
                    assert active == {sockets[0]} and not boot
                    assert all(p.is_file() for p in item.paths())
                    assert "未能完整撤销" in out.getvalue()
                else:
                    assert not active and not boot
                    assert not any(p.exists() for p in item.paths())
                    assert "已撤销本次新增" in out.getvalue()
    print("PASS: partial new Panel relay activation is removed or preserves templates on failed stop")


class IPv6Server(socketserver.ThreadingTCPServer):
    address_family = socket.AF_INET6
    daemon_threads = True


class TLSHandler(socketserver.BaseRequestHandler):
    def handle(self):
        self.request.settimeout(3)
        try:
            with self.server.context.wrap_socket(self.request, server_side=True):
                pass
        except ssl.SSLError:
            pass


def loopback():
    """Use the exact ExecStart arguments generated by Relay.render on two ports."""
    binary = next(path for path in panel.PROXIES if Path(path).is_file())
    assert shutil.which("systemd-socket-activate") and shutil.which("openssl")
    with tempfile.TemporaryDirectory(prefix="mzn-tls-") as root, contextlib.ExitStack() as stack:
        ports = []
        for n in range(2):
            key, cert = Path(root) / "test.key", Path(root) / "test.pem"
            subprocess.run(["openssl", "req", "-new", "-newkey", "rsa:2048", "-x509", "-nodes",
                            "-days", "1", "-subj", "/CN=test-" + str(n), "-keyout", str(key),
                            "-out", str(cert)], check=True, capture_output=True)
            server = stack.enter_context(IPv6Server(("::1", 0), TLSHandler))
            server.context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            server.context.load_cert_chain(cert, key)
            threading.Thread(target=server.serve_forever, args=(.05,), daemon=True).start()
            stack.callback(server.shutdown)
            ports.append(server.server_address[1])
        item = panel.Relay("mzn-ipv6-1", "127.0.0.1", "::1", "local", tuple(ports), binary)
        sock, service = item.render()
        for port in ports:
            listen = sock.split("ListenStream=")[1].splitlines()[0].replace("%i", str(port))
            command = service.split("ExecStart=")[1].splitlines()[0].replace("%i", str(port)).split()
            proc = stack.enter_context(subprocess.Popen(
                ["systemd-socket-activate", "-l", listen, *command],
                stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True))
            stack.callback(proc.terminate)
            for _ in range(50):
                if proc.poll() is not None:
                    raise RuntimeError(proc.stderr.read())
                try:
                    panel.fingerprint(item.local, port)
                    break
                except ConnectionRefusedError:
                    time.sleep(.03)
            else:
                raise AssertionError("systemd-socket-activate did not listen")
        with patch.object(panel.Relay, "statuses", return_value=("active", "active")):
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                panel.diagnose(item)
            assert "REST 通过" in out.getvalue() and "API 通过" in out.getvalue(), out.getvalue()
            try:
                panel.verify(item, panel.fingerprint(item.remote, ports[1]))
            except panel.Problem as exc:
                assert "证书不一致" in str(exc)
            else:
                raise AssertionError("accepted the wrong endpoint")
    print("PASS: live systemd-socket-proxyd IPv4 to IPv6, TLS on both ports and mismatch rejection")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--loopback", action="store_true", help="Exercise systemd-socket-proxyd locally")
    args = parser.parse_args()
    fields()
    transaction()
    add_transaction()
    if args.loopback:
        socket.setdefaulttimeout(4)
        loopback()
