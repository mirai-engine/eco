#!/usr/bin/env python3
"""Exercise the production SDL window, SNI export and real Eco children on an isolated session."""
from contextlib import ExitStack, contextmanager
import ctypes as C
import os
from pathlib import Path
import re
import socket
import subprocess
import tempfile
import time

from gi.repository import Gio, GLib
from smoke import BINARY, cli

TRAY = BINARY.with_name("eco-tray")
WATCHER = "org.kde.StatusNotifierWatcher"
ITEM = "org.kde.StatusNotifierItem"


@contextmanager
def child(*args, **options):
    p = subprocess.Popen(args, **options)
    try:
        yield p
    finally:
        if p.poll() is None:
            p.terminate()
            try:
                p.wait(4)
            except subprocess.TimeoutExpired:
                p.kill()
                p.wait()


def wait(test, timeout=6):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        while GLib.MainContext.default().iteration(False):
            pass
        value = test()
        if value:
            return value
        time.sleep(.025)
    raise AssertionError(f"timeout at line {test.__code__.co_firstlineno}")


class Watcher:
    def __init__(self, address):
        flags = Gio.DBusConnectionFlags
        self.bus = Gio.DBusConnection.new_for_address_sync(
            address, flags.AUTHENTICATION_CLIENT | flags.MESSAGE_BUS_CONNECTION, None, None)
        self.sender = None
        xml = f"""<node><interface name="{WATCHER}"><method name="RegisterStatusNotifierItem">
                  <arg direction="in" type="s"/></method></interface></node>"""
        info = Gio.DBusNodeInfo.new_for_xml(xml)
        self.bus.register_object("/StatusNotifierWatcher", info.interfaces[0], self.register)
        self.bus.call_sync("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus",
                           "RequestName", GLib.Variant("(su)", (WATCHER, 0)), None, 0, 2000, None)

    def register(self, bus, sender, path, interface, method, params, call):
        assert params.unpack() == ("/StatusNotifierItem",)
        self.sender = sender
        call.return_value(None)

    def call(self, interface, method, signature, *args, path="/StatusNotifierItem"):
        return self.bus.call_sync(self.sender, path, interface, method, GLib.Variant(signature, args),
                                  None, 0, 3000, None).unpack()

    def badge(self):
        props, = self.call("org.freedesktop.DBus.Properties", "GetAll", "(s)", ITEM)
        assert props["Menu"] == "/Menu" and not props["ItemIsMenu"]
        width, height, data = props["IconPixmap"][0]
        assert width == height == 32
        star = (12*32+16)*4
        assert bytes(data[star:star+4]).hex() == "ff6dffdb"
        pos = (24*32+24)*4
        return bytes(data[pos:pos+4]).hex()

    def menu(self):
        _, root = self.call("com.canonical.dbusmenu", "GetLayout", "(iias)", 0, -1, [], path="/Menu")
        return {props["label"]: (i, children) for i, props, children in root[2]}

    def click(self, label):
        item, _ = self.menu()[label]
        self.call("com.canonical.dbusmenu", "Event", "(isvu)", item, "clicked",
                  GLib.Variant("i", 0), 0, path="/Menu")


class Display:
    def __init__(self, display):
        self.x = x = C.CDLL("libX11.so.6")
        self.xt = C.CDLL("libXtst.so.6")
        x.XOpenDisplay.restype = x.XGetImage.restype = C.c_void_p
        x.XDefaultRootWindow.restype = x.XGetPixel.restype = C.c_ulong
        self.d = C.c_void_p(x.XOpenDisplay(display.encode()))
        assert self.d
        self.root = C.c_ulong(x.XDefaultRootWindow(self.d))
        x.XKeysymToKeycode.restype = C.c_ubyte

    def pixel(self, x, y):
        image = C.c_void_p(self.x.XGetImage(self.d, self.root, x, y, 1, 1, C.c_ulong(-1), 2))
        assert image
        value = self.x.XGetPixel(image, 0, 0)
        self.x.XDestroyImage(image)
        return value

    def click(self, x, y):
        self.xt.XTestFakeMotionEvent(self.d, 0, x, y, 0)
        for down in (1, 0):
            self.xt.XTestFakeButtonEvent(self.d, 1, down, 0)
        self.x.XSync(self.d, 0)

    def type(self, text):
        for ch in text:
            shift = ch in "_:" or ch.isupper()
            if shift:
                self.xt.XTestFakeKeyEvent(self.d, self.x.XKeysymToKeycode(self.d, 0xffe1), 1, 0)
            code = self.x.XKeysymToKeycode(self.d, ord(ch) if ch != "\x1b" else 0xff1b)
            for down in (1, 0):
                self.xt.XTestFakeKeyEvent(self.d, code, down, 0)
            if shift:
                self.xt.XTestFakeKeyEvent(self.d, self.x.XKeysymToKeycode(self.d, 0xffe1), 0, 0)
        self.x.XSync(self.d, 0)


def main():
    with ExitStack() as stack:
        base = Path(stack.enter_context(tempfile.TemporaryDirectory(prefix="tray-", dir=BINARY.parent)))
        config, home, root = base/"config", base/"owner", base/"root"
        for path in (config, home, root):
            path.mkdir(mode=0o700)
        env = {k: v for k, v in os.environ.items() if not k.startswith(("ECO_", "SDL_"))}
        env.update(HOME=str(base), ECO_HOME=str(home), XDG_CONFIG_HOME=str(config),
                   XDG_RUNTIME_DIR=str(base), ECO_CONTROL_SOCKET=str(home/"control"),
                   ECO_DESKTOP_BACKEND="x11", SDL_VIDEO_DRIVER="x11", SDL_RENDER_DRIVER="software", GSETTINGS_BACKEND="memory")

        def eco(*args):
            return cli(*args, env=env).stdout.decode().strip()

        entry = config/"autostart/eco-tray.desktop"
        assert eco("autostart", "status") == "disabled"
        assert eco("autostart", "enable") == "enabled" and f'Exec="{TRAY}" --hidden' in entry.read_text()
        assert eco("autostart", "enable") == "enabled"
        assert eco("autostart", "status") == "enabled"
        assert eco("autostart", "disable") == "disabled" and not entry.exists()
        assert eco("autostart", "status") == "disabled"
        # No service activation from the desktop running these tests.
        bus_config = base/"bus.conf"
        bus_config.write_text("""<busconfig><type>session</type><listen>unix:tmpdir=/tmp</listen>
            <policy context="default"><allow send_destination="*"/><allow receive_sender="*"/>
            <allow own="*"/></policy></busconfig>""")
        bus = stack.enter_context(child("dbus-daemon", f"--config-file={bus_config}",
                                         "--nofork", "--print-address=1", stdout=subprocess.PIPE))
        env["DBUS_SESSION_BUS_ADDRESS"] = bus.stdout.readline().decode().strip()
        watcher = Watcher(env["DBUS_SESSION_BUS_ADDRESS"])
        xvfb = stack.enter_context(child("Xvfb", "-displayfd", "1", "-screen", "0", "820x680x24",
                                          "-nolisten", "tcp", stdout=subprocess.PIPE))
        env["DISPLAY"] = ":" + xvfb.stdout.readline().decode().strip()
        ui = Display(env["DISPLAY"])
        stack.callback(ui.x.XCloseDisplay, ui.d)
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as port:
            port.bind(("127.0.0.1", 0))
            address = f"127.0.0.1:{port.getsockname()[1]}"
        launcher = base/"terminal"
        launcher.write_text("#!/bin/sh\nprintf '%s\\n' \"$@\" > \"$HOME/launch-args\"\n")
        launcher.chmod(0o700)
        agent = base/"codex"
        agent.write_text("#!/bin/sh\ntouch \"$HOME/agent-launched\"\nexec sleep 25\n")
        agent.chmod(0o700)
        env["PATH"] = str(base) + os.pathsep + env["PATH"]
        (home/"tray.conf").write_text(f"listen_addr={address}\nroot_path={root}\n"
                                      f"agent_command=claude\nterminal_command={launcher}\n")
        eco("host", "add", "lab", address)
        tray = stack.enter_context(child(TRAY, "--hidden", env=env))
        wait(lambda: watcher.sender)
        # Connections are allowed as soon as the tray opens.
        wait(lambda: watcher.badge() == "ff46dca1")
        menu = watcher.menu()
        assert menu["Control Desktop"][1][0][1]["label"] == "lab"
        watcher.call(ITEM, "Activate", "(ii)", 0, 0)
        wait(lambda: ui.pixel(219, 71) == 0x48edc4)
        ui.type("\x1b")
        wait(lambda: ui.pixel(219, 71) == 0)
        subprocess.run([TRAY], env=env, check=True, timeout=3)
        wait(lambda: ui.pixel(219, 71) == 0x48edc4)
        ui.click(40, 30)  # Give the newly mapped X11 window focus before activating controls.
        time.sleep(.25)
        ui.click(80, 395)
        wait(lambda: entry.exists())
        ui.click(80, 395)
        wait(lambda: not entry.exists())
        watcher.click("Stop Allowing Connections")
        wait(lambda: watcher.badge() == "ff96a2b4" and not (home/"control").exists())
        watcher.click("Allow Connections")
        wait(lambda: watcher.badge() == "ff46dca1")
        assert watcher.menu()["Quit"][0] == menu["Quit"][0]
        assert eco("control", "status") == "running\tRead"
        ui.click(200, 185)
        wait(lambda: watcher.badge() == "ff96a2b4" and not (home/"control").exists())
        # The limit for all devices is under Advanced. Raising it does not start the server.
        ui.click(120, 476)
        wait(lambda: ui.pixel(60, 470) == 0x28524a)
        ui.click(690, 483)
        wait(lambda: "access_mode=run\n" in (home/"tray.conf").read_text())
        assert watcher.badge() == "ff96a2b4"
        ui.type("\x1b")
        wait(lambda: ui.pixel(60, 470) != 0x28524a and ui.pixel(715, 187) != 0x48edc4)
        ui.click(200, 185)
        wait(lambda: watcher.badge() == "ff46dca1")
        assert eco("control", "status") == "running\tRun"
        client = dict(env, ECO_HOME=str(base/"client"), ECO_KEY=str(base/"key"))
        key = cli("keygen", client["ECO_KEY"], env=client).stdout.decode().strip()
        pair = stack.enter_context(child(BINARY, "pair", address, "guest", env=client,
                                          stdout=subprocess.PIPE, text=True))
        wait(lambda: watcher.badge() == "ffffba53")
        _, code, pub, label, ip, ticket = eco("control", "pending").split("\t")
        assert re.fullmatch(r"\d{4}-\d{4}", code) and re.fullmatch(r"[a-f0-9]{32}", ticket)
        assert code in pair.stdout.readline() and pub == key and label == "guest" and "127.0.0.1" in ip
        assert cli("control", "approve", code+"@"+"0"*32, "trusted", env=env, check=False).returncode
        wait(lambda: ui.pixel(16, 98) == 0x322a20)
        ui.click(120, 148)
        assert pair.wait(5) == 0 and f"peer\t{key}\tguest" in eco("access", "list")
        wait(lambda: watcher.badge() == "ff46dca1")
        ui.click(311, 38)
        wait(lambda: ui.pixel(311, 71) == 0x48edc4)
        ui.click(715, 118)
        wait(lambda: ui.pixel(640, 355) == 0x48edc4)
        ui.click(230, 192)
        ui.type("docs")
        ui.click(220, 252)
        ui.type(str(root))
        ui.click(735, 360)
        wait(lambda: "share\tdocs\t" in eco("share", "list"))
        wait(lambda: ui.pixel(191, 252) == 0x28524a)
        ui.click(455, 260)
        ui.click(680, 346)
        wait(lambda: eco("share", "list").endswith("rw\t3600"))
        ui.click(417, 32)
        wait(lambda: ui.pixel(417, 71) == 0x48edc4)
        ui.click(120, 190)
        wait(lambda: ui.pixel(50, 290) == 0x48edc4)
        ui.click(695, 159)
        wait(lambda: (home/"current").exists())
        assert (home/"current").read_text() == "lab"
        # Use an explicit daemon so the test owns every process, even after a failure.
        pin = cli("trust", "list", base/"client"/"servers", env=client).stdout.decode().split("\t")[0]
        eco("trust", "add", home/"servers", pin, address)
        eco("host", "add", "lab", address, client["ECO_KEY"])
        target = dict(row.split("\t") for row in eco("--host", "lab", "status").splitlines())
        daemon = stack.enter_context(child(BINARY, "client", target["socket"], address,
                                           client["ECO_KEY"], pin, env=env))
        wait(lambda: Path(target["socket"]).exists())
        scoped = dict(row.split("\t") for row in eco("--host","lab","--share","docs","status").splitlines())
        folder_env = dict(env,ECO_SHARE="docs")
        folder_daemon = stack.enter_context(child(BINARY,"client",scoped["socket"],address,
                                                  client["ECO_KEY"],pin,env=folder_env))
        wait(lambda: Path(scoped["socket"]).exists())
        # Each desktop action must ask for its precise scope before opening the viewer.
        for x, scope in ((280, "--view"), (120, "--pc")):
            ui.click(x, 286)
            wait(lambda: watcher.badge() == "ffffba53" and ui.pixel(16,98) == 0x112e29)
            assert eco("control", "pending").split("\t")[4] == scope
            ui.click(754, 184)
            wait(lambda: watcher.badge() == "ff46dca1" and ui.pixel(16,98) != 0x112e29)
            assert f"peer\t{key}\tguest" in eco("access", "list")
        # The page now shows that this device has no access yet and offers to ask for it.
        wait(lambda: ui.pixel(50, 290) == 0x1b2e30)
        assert eco("--host", "lab", "--pc", "permissions") == "--limit\tRun\t0"
        ui.click(484, 286)
        wait(lambda: ui.pixel(621, 347) == 0x48edc4)
        ui.click(120, 347)
        ui.type("docs")
        ui.click(680, 347)
        wait(lambda: watcher.badge() == "ffffba53" and ui.pixel(16,98) == 0x112e29)
        assert f"\t{key}\tguest\tdocs\trw\t3600\t" in eco("control", "pending")
        ui.click(420, 184)
        wait(lambda: "once\t" in eco("control","status") and watcher.badge() == "ff46dca1")
        assert "grant" not in eco("access","list")
        ui.click(530, 347)
        wait(lambda: "share\tdocs\n" in eco("--host", "lab", "status"))
        eco("host", "scope", "lab")
        ui.click(417, 32)
        wait(lambda: ui.pixel(417, 71) == 0x48edc4)
        ui.click(496, 286)
        ui.click(680, 201)  # End this device's temporary access.
        wait(lambda: "once\t" not in eco("control","status"))
        wait(lambda: ui.pixel(58,244) == 0x2b4041)
        pending = stack.enter_context(child(BINARY,"--host","lab","request","docs",env=env))
        wait(lambda: watcher.badge()=="ffffba53" and ui.pixel(16,98)==0x112e29)
        ui.click(632,184)
        assert pending.wait(5)==0
        wait(lambda: watcher.badge()=="ff46dca1" and f"grant\t{key}\tdocs\trw\t0" in eco("access","list"))
        ui.click(140, 400)
        wait(lambda: ui.pixel(390, 207) == 0x28524a)
        ui.click(680, 212)
        wait(lambda: ui.pixel(755, 320) == 0x506667)
        ui.click(680, 320)
        ui.click(680, 546)
        wait(lambda: "docs\trwg\t" in eco("access", "list"))
        ui.click(140, 400)
        wait(lambda: ui.pixel(604, 207) == 0x28524a)
        ui.click(100, 546)
        wait(lambda: "grant" not in eco("access", "list"))
        wait(lambda: "\tdocs\t" not in eco("control","sessions"))
        pending = stack.enter_context(child(BINARY, "--host", "lab", "request", "docs", env=env))
        wait(lambda: watcher.badge() == "ffffba53" and ui.pixel(16,98) == 0x112e29)
        ui.click(632, 184)
        assert pending.wait(5) == 0
        wait(lambda: watcher.badge() == "ff46dca1" and f"grant\t{key}\tdocs\trw\t0" in eco("access", "list"))
        ui.click(200, 213)  # Full access asks for a second click before it changes anything.
        wait(lambda: ui.pixel(45, 340) == 0x322a20)
        assert "trusted" not in eco("access", "list")
        ui.click(666, 418)
        wait(lambda: "trusted" in eco("access", "list"))
        ui.click(311, 32)
        wait(lambda: ui.pixel(311, 71) == 0x48edc4)
        ui.click(100, 192)
        wait(lambda: ui.pixel(390, 251) == 0x28524a)
        ui.click(110, 347)
        wait(lambda: not eco("share", "list"))
        ui.click(417, 32)
        wait(lambda: ui.pixel(417, 71) == 0x48edc4)
        ui.click(140, 190)
        wait(lambda: ui.pixel(50, 290) == 0x48edc4 and ui.pixel(475, 340) == 0x28524a)
        for x, command in [(395,"gemini"), (259,"codex")]:
            ui.click(x, 348)
            wait(lambda: f"agent_command={command}\n" in (home/"tray.conf").read_text())
        launch = base/"launch-args"
        ui.click(475, 286)
        wait(lambda: launch.exists() and len(launch.read_text().splitlines()) == 4)
        assert launch.read_text().splitlines() == [str(BINARY), "--host", "lab", "shell"]
        ui.click(700, 348)
        wait(lambda: launch.exists() and len(launch.read_text().splitlines()) == 5)
        args = launch.read_text().splitlines()
        assert args[:4] == [str(BINARY), "--host", "lab", "attach"], args
        wait(lambda: (base/"agent-launched").exists())
        job = args[4]
        assert job in eco("--host", "lab", "jobs") and key in eco("control", "sessions")
        ui.click(417, 32)
        wait(lambda: ui.pixel(417, 71) == 0x48edc4)
        # One peer, no remaining shares. Inspect then cancel the active PTY.
        wait(lambda: ui.pixel(703, 473) == 0x2b4041)
        ui.click(210, 436)
        ui.click(710, 525)
        wait(lambda: (home/"jobs"/key/job/"status").exists())
        daemon.terminate()
        daemon.wait(3)
        ui.click(219, 32)
        wait(lambda: ui.pixel(219, 71) == 0x48edc4)
        # Desktop follows per-device access in Run mode.
        wait(lambda: (home/"desktop.sock").exists() and watcher.badge() == "ff46dca1")
        children = Path(f"/proc/{tray.pid}/task/{tray.pid}/children").read_text().split()
        assert len(children) >= 2
        watcher.click("Quit")
        assert tray.wait(6) == 0
        assert not (home/"control").exists() and not (home/"desktop.sock").exists()
        assert not any(Path("/proc", pid).exists() for pid in children)
        # A separately owned listener must stay available after the tray exits.
        external = stack.enter_context(child(BINARY, "serve", address, home/"server.key",
                                              home/"clients", root, "read", env=env))
        wait(lambda: (home/"control").exists())
        watcher.sender = None
        observer = stack.enter_context(child(TRAY, env=env))
        wait(lambda: watcher.sender and watcher.badge() == "ff46dca1")
        assert "Managed Elsewhere" in watcher.menu()
        quit_id = watcher.menu()["Quit"][0]
        ui.click(417, 32)
        wait(lambda: ui.pixel(417, 71) == 0x48edc4)
        ui.click(707, 115)
        ui.click(250, 187)
        ui.type("second")
        ui.click(256, 248)
        ui.type(address)
        ui.click(700, 316)
        wait(lambda: watcher.badge() == "ffffba53")
        assert "\tsecond\t" in eco("control", "pending")
        ui.click(104, 148)
        wait(lambda: "second\t" in eco("host", "list"))
        wait(lambda: len(watcher.menu()["Control Desktop"][1]) == 2)
        assert watcher.menu()["Quit"][0] == quit_id
        watcher.click("Quit")
        assert observer.wait(5) == 0
        assert external.poll() is None and eco("control", "status") == "running\tRead"
        # This computer only allows reading. Accepting a request for full access also raises
        # that limit, restarts the server and leaves the requesting device connected.
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as port:
            port.bind(("127.0.0.1", 0))
            limited = f"127.0.0.1:{port.getsockname()[1]}"
        low = base/"low"
        low.mkdir(mode=0o700)
        env = dict(env, ECO_HOME=str(low), ECO_CONTROL_SOCKET=str(low/"control"))
        (low/"tray.conf").write_text(f"listen_addr={limited}\nroot_path={root}\naccess_mode=read\n"
                                     f"terminal_command={launcher}\n")
        pub = eco("keygen", low/"server.key")
        eco("trust", "add", low/"clients", key, "guest")
        eco("access", "set", key, "guest")
        watcher.sender = None
        owner = stack.enter_context(child(TRAY, env=env))
        wait(lambda: watcher.sender and watcher.badge() == "ff46dca1")
        assert eco("control", "status") == "running\tRead"
        remote = dict(client, ECO_ADDR=limited, ECO_PEER=pub, ECO_SOCKET=str(base/"low.sock"))
        link = stack.enter_context(child(BINARY, "client", remote["ECO_SOCKET"], limited,
                                         client["ECO_KEY"], pub, env=remote))
        wait(lambda: Path(remote["ECO_SOCKET"]).exists())
        ask = stack.enter_context(child(BINARY, "request", "--pc", env=remote,
                                        stdout=subprocess.PIPE, text=True))
        wait(lambda: watcher.badge() == "ffffba53" and ui.pixel(16, 98) == 0x112e29)
        ui.click(600, 220)
        assert ask.wait(5) == 0 and "applying the change" in ask.stdout.read()
        wait(lambda: "access_mode=run\n" in (low/"tray.conf").read_text(), 8)
        wait(lambda: cli("control", "status", env=env, check=False).stdout.startswith(b"running\tRun"), 8)
        assert f"peer\t{key}\ttrusted" in eco("access", "list")
        wait(lambda: cli("run", "--no-stdin", "--", "/bin/true", env=remote, check=False).returncode == 0, 10)
        watcher.click("Quit")
        assert owner.wait(6) == 0
        print("Autostart, Xvfb pixels, SNI activation/menu, focus, server lifecycle, pairing, "
              "share presets, approvals, host scope, grants, agent selection, PTY launch, job cancellation, helper cleanup, "
              "host pairing, external listener ownership and raising the limit for one device passed")


if __name__ == "__main__":
    main()
