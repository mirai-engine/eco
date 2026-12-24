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

    def find(self, color, x0, y0, x1, y1):
        """Where a button or a window of that color is, and not only a letter."""
        for y in range(y0, y1, 6):
            for x in range(x0, x1, 6):
                if all(self.pixel(x+dx, y+dy) & 0xffffff == color for dx, dy in ((0, 0), (4, 0), (0, 4))):
                    return x, y
        return None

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
        xvfb = stack.enter_context(child("Xvfb", "-displayfd", "1", "-screen", "0", "1280x1024x24",
                                          "-nolisten", "tcp", stdout=subprocess.PIPE))
        env["DISPLAY"] = ":" + xvfb.stdout.readline().decode().strip()
        ui = Display(env["DISPLAY"])
        stack.callback(ui.x.XCloseDisplay, ui.d)
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as port:
            port.bind(("127.0.0.1", 0))
            address = f"127.0.0.1:{port.getsockname()[1]}"
        (home/"tray.conf").write_text(f"listen_addr={address}\nroot_path={root}\nterminal_command=true\n")
        eco("host", "add", "lab", address)
        tray = stack.enter_context(child(TRAY, "--hidden", env=env))
        wait(lambda: watcher.sender)
        # Connections are allowed as soon as the tray opens.
        wait(lambda: watcher.badge() == "ff46dca1")
        menu = watcher.menu()
        assert menu["Open the screen of"][1][0][1]["label"] == "lab"
        # The window is in the middle, and a request at the right of it.
        page, card, primary, popup, pill = 0x0b1415, 0x122022, 0x7cebc6, 0x143630, 0x28524a
        left, top = (1280-600)//2, (1024-500)//2
        shown = lambda: ui.find(page, left+200, top+460, left+230, top+490)
        watcher.call(ITEM, "Activate", "(ii)", 0, 0)
        wait(shown)
        ui.click(left+300, top+460)  # Give the newly mapped window the focus.
        ui.type("\x1b")
        wait(lambda: not shown())
        subprocess.run([TRAY], env=env, check=True, timeout=3)
        wait(shown)
        assert eco("control", "status") == "running\tRun"

        client = dict(env, ECO_HOME=str(base/"client"), ECO_KEY=str(base/"key"))
        key = cli("keygen", client["ECO_KEY"], env=client).stdout.decode().strip()

        def answer(color=primary):
            """Presses the button of the request, once it takes clicks."""
            wait(lambda: watcher.badge() == "ffffba53")
            spot = wait(lambda: ui.find(color, 950, 12, 1270, 320))
            ui.click(*spot)
            wait(lambda: not ui.find(popup, 950, 12, 1270, 320))

        pair = stack.enter_context(child(BINARY, "pair", address, "guest", env=client, stdout=subprocess.PIPE, text=True))
        wait(lambda: watcher.badge() == "ffffba53")
        _, code, pub, label, ip, ticket = eco("control", "pending").split("\t")
        assert re.fullmatch(r"\d{4}-\d{4}", code) and re.fullmatch(r"[a-f0-9]{32}", ticket)
        assert code in pair.stdout.readline() and pub == key and label == "guest" and "127.0.0.1" in ip
        assert cli("control", "approve", code+"@"+"0"*32, "full", env=env, check=False).returncode
        answer()
        assert pair.wait(5) == 0 and f"peer\t{key}\tguest\tnone" in eco("access", "list")

        def ask(*args):
            pin, _ = cli("trust", "list", base/"client/servers", env=client).stdout.decode().split("\t")[:2]
            return stack.enter_context(child(BINARY, *args, env=dict(client, ECO_ADDR=address, ECO_PEER=pin)))

        # Once lasts for the connection, and changes nothing that is saved.
        request = ask("request", "--watch")
        answer()
        assert request.wait(5) == 0
        assert f"once\t{key}\t--watch" in eco("control", "status")
        assert f"peer\t{key}\tguest\tnone" in eco("access", "list")

        # What is chosen on the page while something is allowed once stays once.
        eco("control", "end-once", key)

        # The page of the device: the second one of the list, under the headings.
        ui.click(left+300, top+48+4+24+3+46+23)
        rows = top+48+26+3+20
        control = (left+600-60, rows)
        wait(lambda: ui.pixel(left+600-22, control[1]) & 0xffffff == card)
        ui.click(*control)
        wait(lambda: f"peer\t{key}\tguest\tcontrol" in eco("access", "list"))
        wait(lambda: (home/"desktop.sock").exists())
        wait(lambda: ui.find(pill, control[0]-20, control[1]-12, control[0]+20, control[1]+12))
        ui.click(left+600-44, rows+3*40)
        wait(lambda: f"peer\t{key}\tfull\tcontrol" in eco("access", "list"))
        # Full access hides the screen and the folders.
        wait(lambda: ui.pixel(left+600-22, rows+3*40) & 0xffffff == page)
        ui.click(left+600-44, rows+40)
        wait(lambda: f"peer\t{key}\tguest\tcontrol" in eco("access", "list"))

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
        watcher.click("Quit")
        assert observer.wait(5) == 0
        assert external.poll() is None and eco("control", "status") == "running\tRead"
        print("Autostart, SNI activation and menu, focus, server lifecycle, pairing and requests in their window, "
              "device page, helper cleanup and external listener ownership passed")


if __name__ == "__main__":
    main()
