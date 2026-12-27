#!/usr/bin/env python3
"""Interactive regression tests. Requires pexpect on the development machine."""
from contextlib import contextmanager
import os
from pathlib import Path
import re
import signal
import sys
import tempfile
import termios
import unicodedata

import pexpect

ROOT = Path(__file__).resolve().parents[1]
ANSI = re.compile(r"\x1b\[[0-9;?]*[a-zA-Z]")
STOP = "\033[?1049l"
START = "\033[?1049h"


@contextmanager
def terminal(*args, size=(24, 80), term="xterm-256color"):
    env = dict(os.environ, TERM=term, MZN_PLAIN="0", NO_COLOR="", LC_ALL="C.UTF-8")
    p = pexpect.spawn(args[0], list(args[1:]), cwd=str(ROOT), env=env, dimensions=size,
                      encoding="utf-8", timeout=6)
    p.delaybeforesend = .03
    try:
        yield p
    except Exception:
        print(repr(p.before[-500:]), file=sys.stderr)
        raise
    finally:
        p.close(force=True)


def finish(p, code=0, alt=True):
    p.expect(pexpect.EOF)
    if alt:
        assert STOP in p.before, p.before
    else:
        assert "\033" not in p.before
    flags = termios.tcgetattr(p.child_fd)[3]
    assert flags & termios.ECHO and flags & termios.ICANON
    p.close()
    assert p.exitstatus == code, (p.exitstatus, p.signalstatus)


def frame(p, position, cols):
    p.expect_exact(position + "  \033[0m")
    data = p.before.split("\033[2J")[-1]
    for x, s in re.findall(r"\033\[\d+;(\d+)H((?:(?!\033\[\d+;\d+H).)*)", data):
        cells = sum(2 if unicodedata.east_asian_width(c) in "FW" else 1 for c in ANSI.sub("", s))
        assert int(x) + cells <= cols, (x, s, cols)
    return ANSI.sub("", data)


def setup():
    with terminal("sh", "mzn.sh", "--menu", "--ipv4") as p:
        assert "Node 安装" in frame(p, "1/11", 80)
        p.send("\033[B\033[B\r")
        assert "管理端口监听" in frame(p, "1/3", 80)
        p.send("2\r")
        assert "IPv6" in frame(p, "3/11", 80)
        p.send("5\r")
        assert "关闭" in frame(p, "5/11", 80)
        p.send("f")
        assert "关闭" in frame(p, "5/11", 80)
        p.setwinsize(12, 40)
        frame(p, "5/11", 40)
        p.send("\033[F")
        assert "脚本更新" in frame(p, "11/11", 40)
        p.send("\033[H")
        frame(p, "1/11", 40)
        p.send("i\r")
        p.expect_exact("按 Enter 返回菜单")
        assert STOP in p.before and "内存" in p.before
        p.send("\r")
        frame(p, "10/11", 40)
        p.send("r\r")
        assert "Realm" in frame(p, "1/2", 40)
        p.send("\033")
        frame(p, "9/11", 40)
        p.send("0\r")
        finish(p)
    print("PASS: Node selection, focus, resize, scrolling, output and nested Realm")


BASE = r'''
set -Eeuo pipefail
. tools/tui.sh
. lib/machine.sh
. lib/menu.sh
. lib/relay.sh
. lib/settings.sh
MZN_VERSION=test
trap ui_leave EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
die(){ echo "$*"; exit 1; }
warn(){ echo "$*"; }
ui_init
ui_run(){ ui_leave; echo "mock command: $*"; }
'''


def existing_node():
    script = BASE + r'''
managed_install(){ return 0; }
service_active(){ return 0; }
autostart_state(){ echo on; }
current_node_version(){ echo v0.5.2; }
port_taken(){ return 0; }
swap_active(){ return 1; }
conf_dir=$1; tools=(); summary=Test; relay_brief=运行中; lxc_mode=0; cache_dir=
while true; do ui_info=(mock); maintenance_menu; done
'''
    with tempfile.TemporaryDirectory() as d:
        path = Path(d) / "node.env"
        payload = "SERVICE_PORT=62050\nXRAY_API_PORT=62051\nDEBUG=false\n"
        path.write_text(payload)
        with terminal("bash", "-c", script, "_", d) as p:
            assert "Xray API 62051" in frame(p, "1/11", 80)
            p.send("3\r")
            assert "取消" in frame(p, "1/2", 80)
            p.send("\r")
            assert "mock command" not in frame(p, "3/11", 80)
            p.send("4\r")
            frame(p, "1/2", 80)
            p.send("y\r")
            p.expect_exact("mock command: 重启并检查 --restart")
            frame(p, "4/11", 80)
            p.send("6\r")
            frame(p, "1/5", 80)
            p.send("\033")
            frame(p, "6/11", 80)
            p.send("10\r")
            p.expect_exact("mock command: 卸载 Node --uninstall")
            frame(p, "10/11", 80)
            p.send("q")
            finish(p)
        path.unlink()
        with terminal("bash", "-c", script, "_", d) as p:
            assert "配置异常" in frame(p, "1/11", 80)
            p.send("q")
            finish(p)
    script = BASE + r'''
service_host=0.0.0.0; api_host=0.0.0.0; service_port=62050; api_port=62051
listen_family=; inbounds=; edit_settings
'''
    with terminal("bash", "-c", script) as p:
        frame(p, "1/5", 80)
        p.send("\r")
        frame(p, "1/2", 80)
        p.send("2\r")
        assert "REST  :: / 62050" in frame(p, "1/5", 80)
        p.send("s\r")
        frame(p, "1/2", 80)
        p.send("\033")
        frame(p, "5/5", 80)
        p.send("q")
        finish(p)
    print("PASS: simulated installed Node, absent configuration, safety prompts, settings and option 10")


def existing_relay():
    script = BASE + r'''
relay_conf=$1; relay_init=systemd; tools=()
relay_installed(){ return 0; }
relay_active(){ return 0; }
relay_boot_state(){ echo on; }
relay_menu home
'''
    with tempfile.TemporaryDirectory() as d:
        (Path(d) / "rules.tsv").write_text("# mzn-relay rules v1\n# dns=ipv4_and_ipv6\n"
                                          "hk\t1\t::\t40827\t2001:db8::11\t30827\ttcp\n"
                                          "jp\t1\t::\t40828\t2001:db8::12\t30828\ttcp\n")
        with terminal("bash", "-c", script, "_", d, size=(13, 40)) as p:
            assert "运行中" in frame(p, "1/14", 40)
            p.send("6\r")
            assert "检测全部" in frame(p, "1/3", 40)
            p.send("2\r")
            p.expect_exact("mock command: Realm  /  check --relay check jp")
            frame(p, "7/14", 40)
            p.send("3\r")
            frame(p, "1/2", 40)
            p.send("\r")
            assert "删除规则" in frame(p, "1/2", 40)
            p.send("\r")
            assert "mock command" not in frame(p, "4/14", 40)
            p.send("12\r")
            assert "更新 Realm" in frame(p, "1/3", 40)
            p.send("0\r")
            frame(p, "13/14", 40)
            p.send("n\r")
            finish(p)
    print("PASS: simulated pure relay, selecting an individual rule, cancellation and option 12")


def panel():
    args = ("sh", "panel/mzn-panel.sh", "--native")
    with terminal(*args, size=(18, 40)) as p:
        frame(p, "1/9", 40)
        p.send("8\r")
        p.expect_exact("按 Enter 返回菜单")
        assert "[2001:db8::20]" in p.before
        p.send("\r")
        frame(p, "8/9", 40)
        p.setwinsize(24, 80)
        frame(p, "8/9", 80)
        p.send("\033")
        finish(p)
    script = """
from panel import ipv6 as m
m.inventory = lambda: ([m.Relay("mzn1", "127.0.0.1", "2001:db8::10", "甲"),
                        m.Relay("mzn2", "127.0.0.2", "2001:db8::20", "乙")], [])
m.Relay.statuses = lambda self: ("active", "active")
m.main()
"""
    with terminal(sys.executable, "-c", script, "--native") as p:
        frame(p, "1/9", 80)
        p.send("2\r")
        assert "127.0.0.2" in frame(p, "1/2", 80)
        p.send("\033[B\r")
        p.expect_exact("按 Enter 返回菜单")
        assert "[2001:db8::20]" in p.before and "127.0.0.2" in p.before
        p.send("\r")
        frame(p, "2/9", 80)
        p.send("q")
        finish(p)
    print("PASS: Panel narrow screen, resize, guide, selection, Nodes and Hosts")


def terminal_state():
    for target in (("mzn.sh", "--menu"), ("mzn.sh", "--relay"), ("panel/mzn-panel.sh", "--native")):
        for term, size, plain in (("dumb", (24, 80), False), ("xterm", (8, 29), False),
                                  ("xterm", (24, 80), True)):
            args = [target[0]] + (["--plain"] if plain else []) + list(target[1:])
            with terminal("sh", *args, term=term, size=size) as p:
                p.expect_exact("选择操作：")
                assert "\033" not in p.before
                p.send("0\r")
                finish(p, alt=False)
        for sig in (signal.SIGINT, signal.SIGTERM):
            with terminal("sh", *target) as p:
                p.expect_exact(START)
                p.expect_exact("Enter 确认")
                if sig == signal.SIGINT:
                    p.sendintr()
                else:
                    p.kill(sig)
                finish(p, 0 if sig == signal.SIGINT and "panel" in target[0] else 128 + sig)
    print("PASS: all menus restore echo, canonical input and cursor on Ctrl+C and SIGTERM, plain fallback")


if __name__ == "__main__":
    setup()
    existing_node()
    existing_relay()
    panel()
    terminal_state()
