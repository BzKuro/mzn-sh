#!/bin/sh
# Marzban 面板宿主机 IPv6 接入管理；独立于 Node。
MZN_PANEL_VERSION=1.3.1
if [ "$#" = 1 ] && { [ "$1" = --version ] || [ "$1" = -V ]; }; then
    printf 'mzn-panel.sh v%s\n' "$MZN_PANEL_VERSION"
    exit 0
fi
command -v python3 >/dev/null 2>&1 || { printf '%s\n' '面板工具需要 Python 3.8+。' >&2; exit 1; }
export MZN_PANEL_VERSION
exec python3 -I -c '#!/usr/bin/env python3
"""Manage loopback TCP relays to IPv6 Marzban nodes. Python 3.8+, systemd."""
import argparse
import contextlib
import sys

if sys.version_info < (3, 8):
    sys.exit("面板端需要 Python 3.8 或更高版本。")

from dataclasses import dataclass, replace
import datetime
import fcntl
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import re
import shutil
import select
import signal
import termios
import tty
import unicodedata
import socket
import ssl
import subprocess
import tempfile


UNITS = Path("/etc/systemd/system")
BACKUPS = Path("/var/backups/mzn-ipv6")
LOCK = Path("/run/mzn-ipv6.lock")
PROXIES = ("/usr/lib/systemd/systemd-socket-proxyd", "/lib/systemd/systemd-socket-proxyd")
MARK = "# mzn-ipv6 v1 "
TEMPLATE = re.compile(r"(?:mzn[0-9]+|mzn6-[0-9]+|mzn-ipv6-[0-9]+)@\.socket")
DEFAULTS = (62050, 62051)
ENV = dict(os.environ, LC_ALL="C", SYSTEMD_PAGER="cat", SYSTEMD_COLORS="0")


class Problem(Exception):
    pass


def require(ok, message):
    if not ok:
        raise Problem(message)


def run(*args, check=True):
    proc = subprocess.run(args, text=True, capture_output=True, timeout=30, env=ENV)
    if check and proc.returncode:
        raise Problem(proc.stderr.strip() or proc.stdout.strip() or "命令失败 " + " ".join(args))
    return proc.stdout.strip()


def ctl(*args, **kwargs):
    return run("systemctl", *args, **kwargs)


def systemd_host():
    return (Path("/run/systemd/system").is_dir() and shutil.which("systemctl")
            and Path("/proc/1/comm").read_text().strip() == "systemd")


def network(args):
    if args.native:
        return "原生面板（手动指定）", True
    if not shutil.which("docker"):
        return ("未找到 Docker，按原生面板处理", True) if not args.container else ("未找到 Docker", False)
    try:
        name = args.container
        if not name:
            rows = run("docker", "ps", "--format", "{{.Names}} {{.Image}}")
            matches = [line.split()[0] for line in rows.splitlines()
                       if "marzban" in line.lower() and not re.search(
                           r"marzban[-_]node|mariadb|mysql|redis|postgres|nginx|caddy|traefik|phpmyadmin", line, re.I)]
            if not matches:
                return "没有识别到面板容器。原生面板请加 --native，容器可加 --container 容器名", False
            if len(matches) != 1:
                return "多个候选容器，请加 --container 指定 " + ", ".join(matches), False
            name = matches[0]
        require(re.fullmatch(r"[\w][\w.-]*", name), "容器名无效。")
        mode = run("docker", "inspect", "--format", "{{.HostConfig.NetworkMode}}", name)
        return "Docker · {} · {}".format(name, mode), mode == "host"
    except (OSError, Problem, subprocess.TimeoutExpired) as exc:
        return "无法核对 Docker 网络 · " + str(exc), False


def ipv6(value):
    value = value.strip()
    if value.startswith("[") and value.endswith("]"):
        value = value[1:-1]
    require("%" not in value and ":" in value, "请输入单个 IPv6 地址，不带端口、前缀或区域标识。")
    try:
        ip = ipaddress.IPv6Address(value)
    except ValueError:
        raise Problem("IPv6 格式错误。")
    require(not (ip.is_loopback or ip.is_link_local or ip.is_multicast or ip.is_unspecified or ip.ipv4_mapped),
            "请使用面板可路由的 IPv6 单播地址。")
    return str(ip)


def ports(rest, api):
    require(type(rest) is int and type(api) is int and rest != api
            and all(1 <= p <= 65535 for p in (rest, api)), "请指定两个不同的 TCP 端口（1–65535）。")
    return rest, api


def label(text):
    require(isinstance(text, str) and 1 <= len(text) <= 36 and text.isprintable(), "备注限 1–36 个可打印字符。")
    return text


@dataclass(frozen=True)
class Relay:
    stem: str
    local: str
    remote: str
    name: str
    pair: tuple = DEFAULTS
    proxy: str = PROXIES[0]
    mode: str = "管理"
    # 旧的四文件版本使用单独命名的单元，且本地端口可能不同。
    old_pair: tuple = ()

    def paths(self):
        return tuple(UNITS / (self.stem + "@." + suffix) for suffix in ("socket", "service"))

    def instances(self, suffix="socket"):
        if self.old_pair:
            return tuple(self.stem + "-" + kind + "." + suffix for kind in ("rest", "api"))
        return tuple("{}@{}.{}".format(self.stem, p, suffix) for p in self.pair)

    def render(self):
        header = MARK + json.dumps([self.name, *self.pair], ensure_ascii=False) + "\n"
        sock = "[Socket]\nListenStream={}:%i\n\n[Install]\nWantedBy=sockets.target\n".format(self.local)
        service = "[Service]\nExecStart={} {}:%i\nDynamicUser=yes\n".format(self.proxy, self.remote)
        return (header if self.mode == "管理" else "") + sock, service

    def statuses(self):
        if not systemd_host():
            return ("未知", "未知")
        output = ctl("is-active", *self.instances(), check=False).splitlines()
        return tuple(output) if len(output) == 2 else ("未知", "未知")


def read_unit(path):
    info = path.lstat()
    require(path.is_file() and not path.is_symlink() and info.st_uid == 0
            and not info.st_mode & 0o022 and info.st_size <= 8192, "单元不安全或过大。")
    return path.read_text(encoding="utf-8")


def inspect_template(path):
    sock = read_unit(path)
    service = read_unit(path.with_suffix(".service"))
    local = re.findall(r"^ListenStream=(127\.0\.0\.\d+):%i$", sock, re.M)
    target = re.findall(r"^ExecStart=(/\S+/systemd-socket-proxyd) ([\da-fA-F:]+):%i$", service, re.M)
    require(len(local) == len(target) == 1, "监听或目标配置无法识别。")
    address = str(ipaddress.IPv4Address(local[0]))
    path_proxy, dest = target[0]
    require(path_proxy in PROXIES, "转发程序路径未知。")
    stem = path.name.split("@")[0]
    if sock.startswith(MARK):
        raw = json.loads(sock.splitlines()[0][len(MARK):])
        require(isinstance(raw, list) and len(raw) == 3, "配置头无效。")
        name, rest, api = raw
        item = Relay(stem, address, ipv6(dest), label(name), ports(rest, api), path_proxy)
    else:
        item = Relay(stem, address, ipv6(dest), stem, DEFAULTS, path_proxy, "旧版")
    if item.render() != (sock, service):
        return replace(item, mode="自定义只读")
    return item


def inspect_old(path):
    stem = path.name[:-len("-rest.socket")]
    endpoints = []
    for kind, port in zip(("rest", "api"), DEFAULTS):
        s = read_unit(UNITS / (stem + "-" + kind + ".socket"))
        v = read_unit(UNITS / (stem + "-" + kind + ".service"))
        match = re.search(r"^ListenStream=127\.0\.0\.1:(\d+)$", s, re.M)
        mark = re.match(r"# mzn-panel v1 ([a-fA-F0-9:]+)\n", s)
        require(match and mark and v.startswith(mark[0]) and " {}:{}".format(mark[1], port) in v,
                "旧转发格式无法确认。")
        endpoints.append((int(match[1]), ipv6(mark[1])))
    require(endpoints[0][1] == endpoints[1][1], "旧版两路转发目标不一致。")
    return Relay(stem, "127.0.0.1", endpoints[0][1], stem, mode="旧版只读",
                 old_pair=ports(endpoints[0][0], endpoints[1][0]))


def inventory():
    result, warnings = [], []
    for p in sorted(UNITS.glob("mzn*.socket")):
        try:
            if TEMPLATE.fullmatch(p.name):
                result.append(inspect_template(p))
            elif re.fullmatch(r"mzn6-[0-9a-f]{12}-rest\.socket", p.name):
                result.append(inspect_old(p))
        except (ValueError, Problem, OSError) as exc:
            warnings.append("{} · {}".format(p.name, exc))
    return sorted(result, key=lambda r: int(ipaddress.IPv4Address(r.local))), warnings


def free(local, pair):
    try:
        with contextlib.ExitStack() as stack:
            for port in pair:
                s = stack.enter_context(socket.socket(socket.AF_INET, socket.SOCK_STREAM))
                s.bind((local, port))
        return True
    except OSError:
        return False


def allocate(items, pair):
    reserved = {r.local for r in items}
    for i in range(1, 255):
        local = "127.0.0.{}".format(i)
        stem = "mzn-ipv6-{}".format(i)
        if local in reserved or any(UNITS.glob(stem + "@.*")):
            continue
        if free(local, pair):
            return local, stem
    raise Problem("未找到可同时绑定两端口的回环地址。请检查通配监听和端口占用。")


def fingerprint(host, port):
    # 只取公开服务端证书。与直连结果比对，不获取面板私钥或调用 /connect。
    pem = ssl.get_server_certificate((host, port))
    return hashlib.sha256(ssl.PEM_cert_to_DER_cert(pem)).hexdigest()


def direct(item):
    if shutil.which("ip"):
        route = run("ip", "-6", "route", "get", item.remote, check=False)
        src = re.search(r"\bsrc\s+(\S+)", route)
        if src:
            print("面板 IPv6 出口候选地址  " + src[1])
    try:
        return fingerprint(item.remote, item.pair[0])
    except OSError as exc:
        raise Problem("直连 IPv6 的 REST 端口 {} 失败，请检查路由、监听和安全组。{}".format(item.pair[0], exc))


def verify(item, expected):
    require(item.statuses() == ("active", "active"), "两个本地 socket 尚未全部启动。")
    via = fingerprint(item.local, (item.old_pair or item.pair)[0])
    require(via == expected, "REST 转发与直连返回的服务端证书不一致。")
    print("REST 通过 · 转发和直连的服务端证书相同。")


def diagnose(item):
    expected = direct(item)
    print("REST 直连通过 · 服务端证书 SHA-256 " + expected)
    verify(item, expected)
    try:
        remote = fingerprint(item.remote, item.pair[1])
    except OSError as exc:
        print("API 直连尚未成功。首次接入时请先让面板下发配置。已下发时检查节点日志和安全组。", exc)
        return
    via = fingerprint(item.local, (item.old_pair or item.pair)[1])
    require(remote == via, "API 转发与直连返回的证书不一致。")
    print("API 通过 · 两端证书相同。实际认证、在线和统计请在 Marzban 面板核对。")


def details(item):
    rest, api = item.old_pair or item.pair
    print("\n  Nodes / 节点设置 ·", item.name)
    print("  Address       ", item.local)
    print("  Service Port  ", rest)
    print("  API Port      ", api)
    print("  Hosts / Address  [{}] 或对应的 AAAA 域名".format(item.remote))
    print("  关闭「添加为新主机」，在 Hosts 单独设置客户端地址。")
    print("  面板保存并重新连接后再检查 API。只向面板实际出口 IPv6 放行节点管理端口。")
    print("  本地 socket   ", "  ".join(item.instances()))


def check_units(item):
    # 拒绝修改被实例单元或 drop-in 覆盖的模板，以及带额外实例的模板。
    expected = set(item.instances() + item.instances("service"))
    for suffix, path in zip(("socket", "service"), item.paths()):
        names = item.instances(suffix)
        info = ctl("show", "-p", "FragmentPath", "-p", "DropInPaths", *names).splitlines()
        require(info.count("FragmentPath=" + str(path)) == 2 and
                not any(s.startswith("DropInPaths=") and s != "DropInPaths=" for s in info),
                "发现单元覆盖或加载路径异常，请先用 systemctl cat 检查。")
    rows = ctl("list-units", "--all", "--plain", "--no-legend", item.stem + "@*")
    require(all(s.split()[0] in expected for s in rows.splitlines() if s.strip()),
            "模板有其他实例，已停止操作。")
    for p in UNITS.glob("*.wants/" + item.stem + "@*"):
        require(p.name in item.instances() and p.parent.name == "sockets.target.wants",
                "模板还有其他自启项，请先检查。")


@contextlib.contextmanager
def locked():
    fd = os.open(LOCK, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, "w") as handle:
        try:
            fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise Problem("另一个面板端操作正在进行。")
        yield


def write_unit(path, text, new=False):
    with tempfile.NamedTemporaryFile(dir=UNITS, mode="w", encoding="utf-8", delete=False) as f:
        tmp = Path(f.name)
        try:
            f.write(text)
            f.flush()
            os.fchmod(f.fileno(), 0o644)
            if new:
                os.link(tmp, path)
            else:
                os.replace(tmp, path)
        finally:
            tmp.unlink(missing_ok=True)


def backup(item, active=None, boot=None):
    BACKUPS.mkdir(mode=0o700, parents=True, exist_ok=True)
    dest = Path(tempfile.mkdtemp(dir=BACKUPS, prefix=datetime.datetime.now().strftime("%Y%m%d-%H%M%S-")))
    for path in item.paths():
        (dest / path.name).write_text(read_unit(path), encoding="utf-8")
    if active is not None and boot is not None:
        (dest / "state.json").write_text(json.dumps(
            {"active_sockets": active, "enabled_sockets": boot}, ensure_ascii=False, indent=2) + "\n",
            encoding="utf-8")
    print("已备份原单元到", dest)
    return dest


def recover_steps():
    errors = []

    def attempt(label, operation):
        try:
            return operation()
        except Exception as exc:
            errors.append("{}：{}".format(label, exc))
            return None

    return errors, attempt


def report_recovery(errors, active, boot, dest, verified):
    print("原运行 socket：", " ".join(active) or "无")
    print("原自启 socket：", " ".join(boot) or "无")
    if dest:
        print("恢复资料：", dest)
    if verified:
        print("已核对原单元文件、监听与自启状态一致。")
    else:
        print("未能确认完整恢复，请先检查原单元和监听状态。")
    if errors:
        print("恢复过程异常：")
        for error in errors:
            print("  ", error)


def restore_change(item, action, active, boot, dest):
    errors, attempt = recover_steps()
    adopting = action == "adopt"
    if not adopting:
        # An aggregated systemctl command can succeed for one instance and
        # fail for another. Each independent recovery step must still run.
        for unit in item.instances() + item.instances("service"):
            attempt("停止 " + unit, lambda unit=unit: ctl("stop", unit))
    if action in ("edit", "delete", "adopt"):
        for path, body in zip(item.paths(), item.render()):
            attempt("恢复 " + path.name, lambda path=path, body=body: write_unit(path, body))
        attempt("重新加载单元", lambda: ctl("daemon-reload"))
    if not adopting:
        for unit in item.instances():
            attempt("取消自启 " + unit, lambda unit=unit: ctl("disable", unit))
        for unit in boot:
            attempt("恢复自启 " + unit, lambda unit=unit: ctl("enable", unit))
        for unit in active:
            attempt("恢复监听 " + unit, lambda unit=unit: ctl("start", unit))

    def verify_state():
        actual_active, actual_boot = state(item)
        require(set(actual_active) == set(active) and set(actual_boot) == set(boot),
                "原运行/自启状态未完全恢复。当前：{} / {}".format(actual_active, actual_boot))
        require(tuple(read_unit(path) for path in item.paths()) == item.render(), "原单元内容未恢复。")
        return True

    verified = attempt("恢复状态复核", verify_state)
    report_recovery(errors, active, boot, dest, verified)


def enable(item, expected):
    ctl("enable", "--now", *item.instances())
    verify(item, expected)


def stop(item):
    ctl("stop", *item.instances(), *item.instances("service"))


def add(item):
    expected = direct(item)
    with locked():
        items, warnings = inventory()
        require(not warnings, "有未识别的旧转发，请先检查列表中的提示。")
        require(not any(v.remote == item.remote and v.pair == item.pair for v in items),
                "该节点已存在，请在列表中查看填写值。")
        require(allocate(items, item.pair) == (item.local, item.stem), "端口或列表已变化，请重新添加。")
        require(not any(UNITS.glob("*.wants/" + item.stem + "@*")), "发现同名单元的自启项。")
        created = []
        attempted = False
        try:
            for p, body in zip(item.paths(), item.render()):
                write_unit(p, body, new=True)
                created.append(p)
            ctl("daemon-reload")
            check_units(item)
            attempted = True
            enable(item, expected)
        except BaseException:
            errors, attempt = recover_steps()
            if attempted:
                for unit in item.instances():
                    attempt("取消自启 " + unit, lambda unit=unit: ctl("disable", unit))
                for unit in item.instances() + item.instances("service"):
                    attempt("停止 " + unit, lambda unit=unit: ctl("stop", unit))

                def verify_stopped():
                    active, boot = state(item)
                    require(not active and not boot, "新增监听仍在运行或自启。")

                attempt("撤销状态复核", verify_stopped)
            # If a stop/disable cannot be verified, retain the templates so
            # the operator can identify and stop the remaining instances.
            if not errors:
                for path in created:
                    attempt("删除 " + path.name, lambda path=path: path.unlink(missing_ok=True))
                attempt("重新加载单元", lambda: ctl("daemon-reload"))
            if errors:
                print("未能完整撤销；请检查新增单元", " ".join(item.instances()))
                for error in errors:
                    print("  ", error)
            else:
                print("已撤销本次新增。")
            raise
    print("已创建转发并设置开机自启。")
    details(item)


def state(item):
    active = item.statuses()
    boot = tuple(ctl("is-enabled", s, check=False) for s in item.instances())
    require(all(a in ("active", "inactive", "failed") for a in active)
            and all(b in ("enabled", "disabled") for b in boot),
            "实例状态异常，先用 systemctl status 检查。")
    return ([s for s, a in zip(item.instances(), active) if a == "active"],
            [s for s, b in zip(item.instances(), boot) if b == "enabled"])


def change(item, action, target=None):
    adopting = action == "adopt"
    require(item.mode == ("旧版" if adopting else "管理"), "仅可操作脚本管理的转发。旧模板可选择 7 接管。")
    if action in ("edit", "on"):
        expected = direct(target or item)
    with locked():
        items, _ = inventory()
        require(item in items, "列表已改变，请重新选择。")
        if action == "edit":
            require(not any(r.remote == target.remote and r.pair == target.pair for r in items),
                    "该目标已经存在。")
        check_units(item)
        active, boot = state(item)
        if adopting or action == "edit":
            require(len(active) != 1, "只有一路在运行。请先检查两路 socket。")
        dest = None
        if action in ("edit", "delete", "adopt"):
            dest = backup(item, active, boot)
        sock, service = item.paths()
        try:
            if adopting:
                write_unit(sock, target.render()[0])
                ctl("daemon-reload")
            elif action == "edit":
                stop(item)
                write_unit(service, target.render()[1])
                ctl("daemon-reload")
                if active:
                    ctl("start", *active)
                    verify(target, expected)
            elif action == "on":
                enable(item, expected)
            elif action in ("off", "delete"):
                stop(item)
                ctl("disable", *item.instances())
                if action == "delete":
                    sock.unlink()
                    service.unlink()
                    ctl("daemon-reload")
            else:
                raise Problem("未知操作。")
        except BaseException:
            print("操作遇到错误，正在恢复原配置。")
            restore_change(item, action, active, boot, dest)
            raise
    print({"adopt": "旧模板已接管，原有监听保持不变。", "edit": "已修改转发目标，请同步核对 Hosts。",
           "on": "转发和自启已开启。", "off": "转发和自启已关闭。", "delete": "已移除该转发。"}[action])


GUIDE = """
  纯 IPv6 节点接入
  1  在节点机运行 mzn.sh，管理监听选 IPv6（::），安装并配置面板证书。
     只向面板出口 IPv6 放行节点 REST、API 两个 TCP 端口。
  2  面板主机要能直连节点 IPv6。面板若能直连管理，可直接使用。
     部分版本用 IPv4 探测协议，即使 IPv6 可达也会报 Errno -9。
     在面板宿主机运行此菜单，选 1 输入节点 IPv6，按 2 查看填写值。
  3  Nodes 的 Address 填分配的 127.0.0.x，两端口按提示填写。
     每台节点用不同回环地址，可复用 62050、62051，已有转发无需重建。
  4  关闭「添加为新主机」。Hosts 写带英文方括号的公网 IPv6（如 [2001:db8::20]）或 AAAA 域名，
     使用实际代理入站端口。客户端需能访问 IPv6。请勿将回环地址发到订阅。
  5  面板保存并下发配置后选 3 检测。管理转发不会为客户端提供 IPv6 网络。
  详情见仓库 panel/README.md。
"""


def show(args):
    items, warnings = inventory()
    desc, ok = network(args)
    print("\n  Marzban 面板 · 纯 IPv6 节点管理  ·", socket.gethostname())
    print("  {}  ·  {}".format("systemd" if systemd_host() else "未检测到 systemd", desc))
    if not ok:
        print("  无法确认面板与本机共享网络。Docker 需使用 host 模式。")
    if not items:
        print("  尚未找到可识别的转发。")
    for i, v in enumerate(items, 1):
        print("  {}  {} · {} · 本地监听 REST/API {}".format(i, v.name, v.mode, " / ".join(v.statuses())))
        print("     {}  {}/{}  →  [{}]  {}/{}".format(v.local, *(v.old_pair or v.pair), v.remote, *v.pair))
    for warning in warnings:
        print("  请检查", warning)
    return items


def prepare(args, need_host=True):
    require(os.geteuid() == 0, "修改转发需要在面板宿主机以 root 运行。")
    require(systemd_host(), "面板宿主机需要运行 systemd。")
    if need_host:
        desc, ok = network(args)
        require(ok, desc + "。需要 Docker host 网络或原生面板。")
        for proxy in PROXIES:
            if os.access(proxy, os.X_OK):
                return proxy
        raise Problem("未找到 systemd-socket-proxyd，请检查 systemd 软件包。")


def ask(question, default=""):
    value = input(question + (" [" + default + "]" if default else "") + "：").strip()
    if value == "0" or not (value or default):
        raise Problem("已取消。")
    return value or default


def confirm(question, token="y"):
    answer = input(question + (" [y/N]：" if token == "y" else "，输入 " + token + " 确认：")).strip()
    require(answer == token or (token == "y" and answer == "Y"), "已取消。")


def new_relay(args, items):
    proxy = prepare(args)
    remote = ipv6(ask("节点 IPv6（不带端口，0 取消）"))
    raw = ask("REST 和 API 端口，空格分隔", "62050 62051").split()
    require(len(raw) == 2 and all(p.isdecimal() and len(p) <= 5 for p in raw), "请输入两个端口号。")
    pair = ports(*map(int, raw))
    for v in items:
        if (remote, pair) == (v.remote, v.pair):
            print("已存在相同转发。")
            details(v)
            return
    local, stem = allocate(items, pair)
    name = label(ask("备注", "IPv6-" + local.split(".")[-1]))
    item = Relay(stem, local, remote, name, pair, proxy)
    details(item)
    confirm("在面板主机创建这两路转发并开启自启？")
    add(item)


# A full-screen menu only for interactive terminals. All service operations,
# certificate comparisons and line input run with the normal tty restored.
class Menu:
    def __init__(self, plain):
        self.full = (not plain and os.environ.get("MZN_PLAIN") != "1" and
                     os.environ.get("TERM", "dumb") not in ("", "dumb") and
                     sys.stdout.isatty() and sys.stdin.isatty() and
                     sys.stdout.encoding.lower().replace("-", "") == "utf8" and self.large())
        self.last = {}
        self.version = "v" + os.environ.get("MZN_PANEL_VERSION", "dev")
        self.reset = "\033[0m"
        self.title, self.focus, self.muted, self.warn, self.good = (
            ("\033[1m", "\033[7m", "", "", "") if os.environ.get("NO_COLOR")
            else ("\033[1;36m", "\033[1;30;106m", "\033[2m", "\033[33m", "\033[32m"))
        if self.full:
            for sig in (signal.SIGTERM, signal.SIGHUP):
                signal.signal(sig, self.interrupt)

    @staticmethod
    def interrupt(signum, frame):
        raise SystemExit(128 + signum)

    @staticmethod
    def large():
        cols, rows = shutil.get_terminal_size()
        return cols >= 30 and rows >= 9

    @staticmethod
    def fit(text, width, pad=False):
        remaining = width
        result = []
        for char in text:
            if not char.isprintable():
                char = " "
            size = 2 if unicodedata.east_asian_width(char) in "FW" else 1
            if size > remaining:
                break
            result.append(char)
            remaining -= size
        return "".join(result) + (" " * remaining if pad else "")

    @staticmethod
    def key(fd):
        def get(timeout):
            if not select.select([fd], [], [], timeout)[0]:
                return None
            data = os.read(fd, 1)
            if not data or data == b"\x04":
                raise EOFError
            return data.decode("ascii", "ignore").lower()
        ch = get(0.5)
        if ch != "\x1b":
            return ch
        prefix = get(.18)
        if prefix is None:
            return "q"
        if prefix not in ("[", "o"):
            return ""
        seq = ""
        while len(seq) < 16:
            c = get(.18)
            if not c:
                return ""
            seq += c
            if c not in "0123456789;":
                break
        return {"a": "k", "b": "j", "c": "\n", "d": "q", "h": "home", "f": "end",
                "1~": "home", "4~": "end", "5~": "pgup", "6~": "pgdown"}.get(seq, "")

    def select(self, title, info, choices, home=False):
        keys = [key for key, _, _ in choices]
        index = keys.index(self.last[title]) if self.last.get(title) in keys else 0
        offset, digits, error = 0, "", ""
        back = "退出" if home else "返回"
        fd = sys.stdin.fileno()
        saved = termios.tcgetattr(fd)
        try:
            tty.setcbreak(fd, termios.TCSANOW)
            sys.stdout.write("\033[?1049h\033[?25l")
            previous = None
            while self.large():
                size = shutil.get_terminal_size()
                width, height = min(size.columns - 1, 96), size.lines
                x = (size.columns - width) // 2 + 1
                header = info[:height - 7]
                space = min(len(keys), height - len(header) - 4)
                offset = min(max(index - space + 1, offset), index, len(keys) - space)
                current = (size, index, digits, error)
                if previous != current:
                    frame = [] if previous and size == previous[0] else ["\033[2J"]

                    def line(y, text, color="", pad=False):
                        frame.append("\033[{};{}H{}{}{}".format(
                            y, x, color, self.fit(text, width, pad), self.reset))

                    tail = self.version + "  "
                    line(1, self.fit("  MZN  /  " + title, width - len(tail), True) + tail, self.title)
                    for n, (text, color) in enumerate(header, 2):
                        line(n, "  " + text, color)
                    bar = "  " + "─" * (width - 4)
                    line(len(header) + 2, bar, self.muted)
                    for i in range(offset, offset + space):
                        key, name, value = choices[i]
                        marker = ">" if i == index else " "
                        prefix = " {} {:>2}  ".format(marker, key.upper())
                        text = prefix + name
                        if value:
                            max_value = max(5, (width - len(prefix)) // 2 - 2)
                            value = self.fit(value, max_value)
                            cells = sum(2 if unicodedata.east_asian_width(c) in "FW" else 1 for c in value)
                            text = self.fit(text, width - cells - 2, True) + value
                        tone = self.focus if i == index else (self.warn if "删除" in name else "")
                        line(len(header) + 3 + i - offset, text, tone, True)
                    line(height - 1, bar, self.muted)
                    pos = ("[" + digits + "]" if digits else "{}/{}".format(index + 1, len(keys))) + "  "
                    hint = "↑↓  Enter  0 " + back
                    if width >= 37:
                        hint = "↑↓ 选择  Enter 确认  0 " + back
                    if width >= 59:
                        hint = "↑↓ 选择   Enter 确认   Esc " + back + "   编号跳转"
                        if home and width >= 68:
                            hint += "   F 刷新"
                    line(height, self.fit("  " + (error or hint), width - len(pos), True) + pos, self.title)
                    sys.stdout.write("".join(frame))
                    sys.stdout.flush()
                    previous = current
                key = self.key(fd)
                if not key:
                    continue
                error = ""
                if key == "q":
                    return "0"
                if key in ("\n", "\r"):
                    if digits == "0":
                        return "0"
                    if digits and digits not in keys:
                        digits, error = "", "编号无效"
                        continue
                    self.last[title] = keys[index]
                    return keys[index]
                if key == "f" and home:
                    return "f"
                if key in ("j", "k"):
                    index = (index + (1 if key == "j" else -1)) % len(keys)
                elif key in ("home", "end", "pgup", "pgdown"):
                    index = {"home": 0, "end": len(keys) - 1, "pgup": max(0, index - space),
                             "pgdown": min(len(keys) - 1, index + space)}[key]
                elif key in ("\x7f", "\b"):
                    digits = ""
                elif key.isalnum():
                    digits = digits + key if key.isdigit() and digits.isdigit() and len(digits) < 4 else key
                    if digits in keys:
                        index = keys.index(digits)
                    else:
                        error = "Enter " + back if digits == "0" else "编号无效"
                    continue
                digits = ""
            self.full = False
            return None
        finally:
            try:
                termios.tcsetattr(fd, termios.TCSANOW, saved)
            finally:
                sys.stdout.write("\033[0m\033[?25h\033[?1049l")
                sys.stdout.flush()

    def home(self, args):
        items, warnings = inventory()
        desc, ok = network(args)
        host = systemd_host()
        info = [(socket.gethostname() + ("    systemd" if host else "    未检测到 systemd"),
                 "" if host else self.warn), (desc, "" if ok else self.warn),
                ("IPv6 转发    {} 条".format(len(items)), "")]
        if warnings:
            info.append(("{} 条配置异常，按 L 查看".format(len(warnings)), self.warn))
        for item in items[:3]:
            status = item.statuses()
            active = status == ("active", "active")
            info.append(("{}  {}  {}".format(item.local, "运行中" if active else "/".join(status), item.name),
                         self.good if active else self.warn))
        return items, self.select("Panel 转发", info, [
            ("1", "添加 IPv6 节点", ""), ("2", "面板填写值", "Nodes / Hosts"),
            ("3", "检测连接", "REST / API"), ("4", "修改目标 IPv6", ""),
            ("5", "启停与自启", ""), ("6", "删除转发", ""), ("7", "接管旧模板", ""),
            ("8", "IPv6 接入说明", ""), ("l", "完整转发列表", "")], home=True)


def choose(args, items, cmd):
    if cmd == "8":
        print(GUIDE)
        return
    if cmd == "1":
        new_relay(args, items)
        return
    require(cmd in ("2", "3", "4", "5", "6", "7"), "请选择菜单编号。")
    require(items, "请先添加转发。")
    idx = None
    was_full = args.menu.full
    if was_full:
        idx = args.menu.select("选择转发", [("名称与本机回环地址", "")],
                               [(str(n), v.name, v.local) for n, v in enumerate(items, 1)])
        if idx == "0":
            return False
    if idx is None:
        if was_full:
            for n, v in enumerate(items, 1):
                print(" ", n, v.name, v.local, "[" + v.remote + "]")
        idx = ask("选择转发编号（0 取消）")
    require(idx.isdecimal() and 1 <= int(idx) <= len(items), "编号无效。")
    item = items[int(idx) - 1]
    if cmd == "2":
        details(item)
    elif cmd == "3":
        diagnose(item)
    elif cmd == "7":
        require(item.mode == "旧版", "只支持接管匹配标准格式的旧模板。")
        prepare(args)
        name = label(ask("备注", item.name))
        confirm("备份并接管 {} 的标准双端口模板？".format(item.stem))
        change(item, "adopt", replace(item, mode="管理", name=name))
    else:
        require(item.mode == "管理", "该转发只读。标准旧模板可按 7 备份后接管。")
        details(item)
        if cmd == "4":
            prepare(args)
            remote = ipv6(ask("新的节点 IPv6"))
            require(remote != item.remote, "IPv6 没有变化。")
            confirm("转发目标改为 {} 将断开当前管理连接，继续？".format(remote))
            change(item, "edit", replace(item, remote=remote))
        elif cmd == "5":
            choice = None
            if args.menu.full:
                choice = args.menu.select("启停与自启", [(item.name + "    " + item.local, "")],
                                          [("1", "开启并自启", ""), ("2", "停止并取消自启", "")])
                if choice == "0":
                    return False
            if choice is None:
                choice = ask("1 开启并自启，2 停止并取消自启，0 返回")
            require(choice in ("1", "2"), "选项无效。")
            prepare(args, choice == "1")
            confirm("开启并自启？" if choice == "1" else "停止该转发并取消自启？")
            change(item, "on" if choice == "1" else "off")
        else:
            prepare(args, False)
            confirm("仅删除该转发，面板内的节点记录需另行处理", "DELETE")
            change(item, "delete")


def main():
    os.umask(0o077)
    socket.setdefaulttimeout(5)
    os.environ["PATH"] = ENV["PATH"] = "/usr/sbin:/usr/bin:/sbin:/bin"
    parser = argparse.ArgumentParser(prog="sh mzn-panel.sh", description="面板宿主机 · 纯 IPv6 节点接入")
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--container", help="指定 Marzban 面板容器名")
    group.add_argument("--native", action="store_true", help="确认面板原生运行在本机")
    parser.add_argument("--list", action="store_true", help="只读列出转发")
    parser.add_argument("--plain", action="store_true", help="使用普通数字菜单")
    args = parser.parse_args()
    if args.list:
        show(args)
        return
    require(sys.stdin.isatty(), "请在交互终端运行，或用 --list 只读查看。")
    args.menu = Menu(args.plain)
    while True:
        try:
            cmd = None
            if args.menu.full:
                items, cmd = args.menu.home(args)
            if cmd is None:
                items = show(args)
                print("""
  1  添加 IPv6 节点转发    2  查看面板填写值
  3  检测 REST / API       4  修改目标 IPv6
  5  启停与开机自启        6  删除转发
  7  接管旧模板            8  IPv6 接入说明
  0  退出""")
                cmd = input("选择操作：").strip().lower()
            if cmd in ("0", "q", ""):
                return
            if cmd == "f":
                continue
            if cmd == "l":
                show(args)
            elif choose(args, items, cmd) is False:
                continue
        except (Problem, OSError, ValueError, subprocess.SubprocessError) as exc:
            print("提示", exc)
        if args.menu.full:
            input("\n  按 Enter 返回菜单 ")


if __name__ == "__main__":
    try:
        main()
    except (KeyboardInterrupt, EOFError):
        print("\n已退出。")
    except (Problem, OSError, ValueError, subprocess.SubprocessError) as err:
        sys.exit("错误 " + str(err))
' "$@"
