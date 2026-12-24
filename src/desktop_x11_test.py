#!/usr/bin/env python3
"""The real Linux helper under Xvfb with two RandR monitors: eco drives it through a server and
client, and an Xlib probe window checks capture pixels, pointer, keys, typing and clipboard. The
remote side has a pointer of its own, so the core pointer must stay where the test put it."""
from contextlib import ExitStack
import base64
import ctypes as C
import json
import os
from pathlib import Path
import shutil
import socket
import struct
import subprocess
from tempfile import TemporaryDirectory
import time
import zlib

from extended_test import endpoint, port_for, wait_ready
from shares_test import selection
from smoke import background, cli
from tools_test import call, tools

ROOT = Path(__file__).resolve().parent.parent
HELPER = ROOT / "bin" / "eco-desktop"
LEFT, RIGHT = 0xCC3311, 0x3366CC
KEY_PRESS, KEY_RELEASE, BUTTON_PRESS, BUTTON_RELEASE, MOTION = 2, 3, 4, 5, 6
SELECTION_REQUEST, SELECTION_NOTIFY, MAPPING_NOTIFY = 30, 31, 34
SHIFT_MASK, CONTROL_MASK = 1, 4


def fit(width, height, max_dim):
    longest = max(width, height)
    if max_dim == 0 or longest <= max_dim:
        return width, height
    return max(1, (width * max_dim + longest // 2) // longest), max(1, (height * max_dim + longest // 2) // longest)


def to_pixel(value, image, pixel):
    return ((2 * value + 1) * pixel) // (2 * image)


class MonitorInfo(C.Structure):
    _fields_ = [("name", C.c_ulong), ("primary", C.c_int), ("automatic", C.c_int), ("noutput", C.c_int),
                ("x", C.c_int), ("y", C.c_int), ("width", C.c_int), ("height", C.c_int), ("mwidth", C.c_int),
                ("mheight", C.c_int), ("outputs", C.POINTER(C.c_ulong))]


class ScreenResources(C.Structure):
    _fields_ = [("timestamp", C.c_ulong), ("config_timestamp", C.c_ulong), ("ncrtc", C.c_int),
                ("crtcs", C.c_void_p), ("noutput", C.c_int), ("outputs", C.POINTER(C.c_ulong))]


class DeviceInfo(C.Structure):
    _fields_ = [("id", C.c_int), ("name", C.c_char_p), ("use", C.c_int), ("attachment", C.c_int),
                ("enabled", C.c_int), ("count", C.c_int), ("classes", C.c_void_p)]


class Probe:
    """An Xlib client that owns the RandR monitors (they vanish with it) and a 1600x900 window."""

    def __init__(self):
        x = self.x = C.CDLL("libX11.so.6")
        r = self.r = C.CDLL("libXrandr.so.2")
        x.XOpenDisplay.restype = C.c_void_p
        for name in ("XDefaultRootWindow", "XCreateSimpleWindow", "XInternAtom", "XLookupKeysym"):
            getattr(x, name).restype = C.c_ulong
        x.XDefaultRootWindow.argtypes = [C.c_void_p]
        x.XCreateSimpleWindow.argtypes = [C.c_void_p, C.c_ulong, C.c_int, C.c_int, C.c_uint, C.c_uint, C.c_uint,
                                          C.c_ulong, C.c_ulong]
        x.XInternAtom.argtypes = [C.c_void_p, C.c_char_p, C.c_int]
        x.XDestroyWindow.argtypes = [C.c_void_p, C.c_ulong]
        x.XLookupKeysym.argtypes = [C.c_void_p, C.c_int]
        x.XLookupString.argtypes = [C.c_void_p, C.c_char_p, C.c_int, C.POINTER(C.c_ulong), C.c_void_p]
        x.XSelectInput.argtypes = [C.c_void_p, C.c_ulong, C.c_long]
        x.XMapSubwindows.argtypes = x.XMapWindow.argtypes = [C.c_void_p, C.c_ulong]
        x.XSetInputFocus.argtypes = [C.c_void_p, C.c_ulong, C.c_int, C.c_ulong]
        x.XSync.argtypes = [C.c_void_p, C.c_int]
        x.XPending.argtypes = [C.c_void_p]
        x.XNextEvent.argtypes = [C.c_void_p, C.c_void_p]
        x.XRefreshKeyboardMapping.argtypes = [C.c_void_p]
        x.XConvertSelection.argtypes = [C.c_void_p, C.c_ulong, C.c_ulong, C.c_ulong, C.c_ulong, C.c_ulong]
        x.XSetSelectionOwner.argtypes = [C.c_void_p, C.c_ulong, C.c_ulong, C.c_ulong]
        x.XChangeProperty.argtypes = [C.c_void_p, C.c_ulong, C.c_ulong, C.c_ulong, C.c_int, C.c_int, C.c_void_p,
                                      C.c_int]
        x.XSendEvent.argtypes = [C.c_void_p, C.c_ulong, C.c_int, C.c_long, C.c_void_p]
        x.XGetWindowProperty.argtypes = [C.c_void_p, C.c_ulong, C.c_ulong, C.c_long, C.c_long, C.c_int, C.c_ulong,
                                         C.POINTER(C.c_ulong), C.POINTER(C.c_int), C.POINTER(C.c_ulong),
                                         C.POINTER(C.c_ulong), C.POINTER(C.c_void_p)]
        x.XFree.argtypes = [C.c_void_p]
        x.XConnectionNumber.argtypes = [C.c_void_p]
        x.XWarpPointer.argtypes = [C.c_void_p, C.c_ulong, C.c_ulong] + [C.c_int] * 6
        x.XQueryPointer.argtypes = [C.c_void_p, C.c_ulong] + [C.c_void_p] * 7
        self.i = C.CDLL("libXi.so.6")
        self.i.XIQueryDevice.restype = C.POINTER(DeviceInfo)
        self.i.XIQueryDevice.argtypes = [C.c_void_p, C.c_int, C.c_void_p]
        self.i.XIFreeDeviceInfo.argtypes = [C.c_void_p]
        r.XRRGetScreenResources.restype = C.POINTER(ScreenResources)
        r.XRRGetScreenResources.argtypes = [C.c_void_p, C.c_ulong]
        r.XRRAllocateMonitor.restype = C.POINTER(MonitorInfo)
        r.XRRAllocateMonitor.argtypes = [C.c_void_p, C.c_int]
        r.XRRSetMonitor.argtypes = [C.c_void_p, C.c_ulong, C.POINTER(MonitorInfo)]
        r.XRRDeleteMonitor.argtypes = [C.c_void_p, C.c_ulong, C.c_ulong]
        self.display = x.XOpenDisplay(None)
        assert self.display, "cannot open the Xvfb display"
        self.watch = x.XOpenDisplay(None)
        self.root = x.XDefaultRootWindow(self.display)
        self.atom = lambda name: x.XInternAtom(self.display, name, 0)
        output = r.XRRGetScreenResources(self.display, self.root).contents.outputs[0]
        # The left monitor takes the screen's output, which retires Xvfb's automatic monitor.
        for name, left, outputs in ((b"L", 0, 1), (b"R", 800, 0)):
            monitor = r.XRRAllocateMonitor(self.display, outputs)
            monitor.contents.name = self.atom(name)
            monitor.contents.x, monitor.contents.width, monitor.contents.height = left, 800, 900
            monitor.contents.mwidth, monitor.contents.mheight = 211, 238
            if outputs:
                monitor.contents.outputs[0] = output
            r.XRRSetMonitor(self.display, self.root, monitor)
        self.window = x.XCreateSimpleWindow(self.display, self.root, 0, 0, 1600, 900, 0, 0, LEFT)
        x.XCreateSimpleWindow(self.display, self.window, 800, 0, 800, 900, 0, 0, RIGHT)
        mask = (1 << 0) | (1 << 1) | (1 << 2) | (1 << 3) | (1 << 6) | (1 << 22)
        x.XSelectInput(self.display, self.window, mask)
        x.XMapSubwindows(self.display, self.window)
        x.XMapWindow(self.display, self.window)
        x.XSync(self.display, 0)
        x.XSetInputFocus(self.display, self.window, 2, 0)
        x.XSync(self.display, 0)
        self.event = C.create_string_buffer(192)
        self.events(0.3)

    def warp(self, x, y):
        self.x.XWarpPointer(self.display, 0, self.root, 0, 0, 0, 0, x, y)
        self.x.XSync(self.display, 0)

    def pointer(self):
        """The core pointer, which is the owner's, and its buttons. On a connection without grabs,
        because a client that holds one is told about the pointer that made it."""
        out = [C.c_ulong() for _ in range(2)] + [C.c_int() for _ in range(5)]
        self.x.XQueryPointer(self.watch, self.root, *[C.byref(value) for value in out])
        return out[2].value, out[3].value, out[6].value & 0x1F00

    def remote_pointers(self):
        count = C.c_int()
        devices = self.i.XIQueryDevice(self.display, 1, C.byref(count))
        names = [devices[i].name.decode() for i in range(count.value) if devices[i].use == 1]
        self.i.XIFreeDeviceInfo(devices)
        return [name for name in names if name.startswith("Eco remote ")]

    def no_remote_pointer(self, seconds):
        deadline = time.monotonic() + seconds
        while self.remote_pointers():
            assert time.monotonic() < deadline, self.remote_pointers()
            time.sleep(0.05)

    def eco_window(self, pid, x, y, width, height):
        """A window that says it belongs to process `pid`."""
        window = self.x.XCreateSimpleWindow(self.display, self.window, x, y, width, height, 0, 0, 0)
        self.x.XChangeProperty(self.display, window, self.atom(b"_NET_WM_PID"), 6, 32, 0,
                               C.byref(C.c_long(pid)), 1)
        self.x.XMapWindow(self.display, window)
        self.x.XSync(self.display, 0)
        return window

    def delete_monitor(self, name):
        self.r.XRRDeleteMonitor(self.display, self.root, self.atom(name))
        self.x.XSync(self.display, 0)

    def next_event(self, deadline):
        while not self.x.XPending(self.display):
            if time.monotonic() >= deadline:
                return None
            time.sleep(0.005)
        self.x.XNextEvent(self.display, self.event)
        kind = struct.unpack_from("<i", self.event, 0)[0]
        if kind == MAPPING_NOTIFY:
            self.x.XRefreshKeyboardMapping(self.event)
        return kind

    def events(self, quiet=0.4):
        """Input events until none arrives for `quiet` seconds."""
        found = []
        while (kind := self.next_event(time.monotonic() + quiet)) is not None:
            if kind in (KEY_PRESS, KEY_RELEASE):
                text = C.create_string_buffer(16)
                keysym = C.c_ulong()
                self.x.XLookupString(self.event, text, 16, C.byref(keysym), None)
                state, keycode = struct.unpack_from("<II", self.event, 80)
                level0 = self.x.XLookupKeysym(self.event, 0)
                found.append((kind, keysym.value, level0, state))
            elif kind in (BUTTON_PRESS, BUTTON_RELEASE, MOTION):
                x_root, y_root, state, detail = struct.unpack_from("<iiII", self.event, 72)
                found.append((kind, x_root, y_root, state, detail))
        return found

    def read_clipboard(self):
        prop = self.atom(b"PROBE")
        self.x.XConvertSelection(self.display, self.atom(b"CLIPBOARD"), self.atom(b"UTF8_STRING"), prop,
                                 self.window, 0)
        deadline = time.monotonic() + 3
        while (kind := self.next_event(deadline)) != SELECTION_NOTIFY:
            assert kind is not None, "no SelectionNotify"
        assert struct.unpack_from("<Q", self.event, 56)[0] == prop, "the clipboard owner refused UTF8_STRING"
        kind, fmt, count, after, data = C.c_ulong(), C.c_int(), C.c_ulong(), C.c_ulong(), C.c_void_p()
        self.x.XGetWindowProperty(self.display, self.window, prop, 0, 1 << 16, 1, 0, C.byref(kind), C.byref(fmt),
                                  C.byref(count), C.byref(after), C.byref(data))
        value = C.string_at(data, count.value)
        self.x.XFree(data)
        return value

    def own_clipboard(self, text, process):
        """Serves CLIPBOARD as `text` until `process` exits."""
        clipboard, utf8, targets = self.atom(b"CLIPBOARD"), self.atom(b"UTF8_STRING"), self.atom(b"TARGETS")
        self.x.XSetSelectionOwner(self.display, clipboard, self.window, 0)
        self.x.XSync(self.display, 0)
        while process.poll() is None:
            if self.next_event(time.monotonic() + 0.05) != SELECTION_REQUEST:
                continue
            requestor, selection, target, prop, stamp = struct.unpack_from("<QQQQQ", self.event, 40)
            reply = 0
            if target == utf8:
                self.x.XChangeProperty(self.display, requestor, prop, utf8, 8, 0, text, len(text))
                reply = prop
            elif target == targets:
                atoms = (C.c_long * 2)(targets, utf8)
                self.x.XChangeProperty(self.display, requestor, prop, 4, 32, 0, atoms, 2)
                reply = prop
            # XSelectionEvent: type, serial, send_event, display, then requestor..time from offset 32.
            notify = C.create_string_buffer(192)
            struct.pack_into("<i", notify, 0, SELECTION_NOTIFY)
            struct.pack_into("<i", notify, 16, 1)
            struct.pack_into("<QQQQQ", notify, 32, requestor, selection, target, reply, stamp)
            self.x.XSendEvent(self.display, requestor, 0, 0, notify)
            self.x.XSync(self.display, 0)


class Control:
    """The connection that the server opens for a person in control, with the owner's name for them."""

    def __init__(self, path, name):
        self.socket = socket.socket(socket.AF_UNIX)
        self.socket.settimeout(5)
        self.socket.connect(str(path))
        self.send(bytes([2, 14]) + name)

    def send(self, body):
        self.socket.sendall(struct.pack("<I", len(body)) + body)
        size = struct.unpack("<I", self.socket.recv(4, socket.MSG_WAITALL))[0]
        reply = self.socket.recv(size, socket.MSG_WAITALL)
        assert reply == b"\0", reply

    def pointer(self, action, x, y, button=0):
        self.send(struct.pack("<BBIBBHHHhhBBBxxx", 2, action, 0, 1, 1, 0, x, y, 0, 0, button, 0, 0))

    def scroll(self, dx, dy):
        self.send(struct.pack("<BBIBBHHHhhBBBxxx", 2, 8, 0, 0, 0, 0, 0, 0, dx, dy, 0, 0, 0))

    def key(self, down, char):
        self.send(struct.pack("<BBBBBI", 2, 15 if down else 16, 1, 0, 0, ord(char)))


def png_pixels(data):
    """Width, height and RGB rows of an 8-bit RGB PNG."""
    assert data[:8] == b"\x89PNG\r\n\x1a\n"
    offset, idat, width, height = 8, b"", 0, 0
    while offset < len(data):
        length, kind = struct.unpack_from(">I4s", data, offset)
        chunk = data[offset + 8:offset + 8 + length]
        if kind == b"IHDR":
            width, height, depth, color = struct.unpack_from(">IIBB", chunk)
            assert (depth, color) == (8, 2)
        elif kind == b"IDAT":
            idat += chunk
        offset += 12 + length
    raw = zlib.decompress(idat)
    stride = width * 3
    rows, previous = [], bytearray(stride)
    for y in range(height):
        kind, line = raw[y * (stride + 1)], bytearray(raw[y * (stride + 1) + 1:(y + 1) * (stride + 1)])
        for i in range(stride):
            a = line[i - 3] if i >= 3 else 0
            b = previous[i]
            c = previous[i - 3] if i >= 3 else 0
            if kind == 1:
                line[i] = (line[i] + a) & 255
            elif kind == 2:
                line[i] = (line[i] + b) & 255
            elif kind == 3:
                line[i] = (line[i] + (a + b) // 2) & 255
            elif kind == 4:
                p = a + b - c
                pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                line[i] = (line[i] + (a if pa <= pb and pa <= pc else b if pb <= pc else c)) & 255
        rows.append(bytes(line))
        previous = line
    return width, height, rows


def keysym_char(keysym):
    return chr(keysym & 0xFFFFFF if keysym >> 24 == 1 else keysym)


def main():
    if not shutil.which("Xvfb") or not HELPER.exists():
        print(f"skipped: needs Xvfb and {HELPER} (./src/build.sh desktop)")
        return
    with TemporaryDirectory(prefix="eco-x11-", dir="/tmp") as directory, ExitStack() as stack:
        base = Path(directory)
        number = next(n for n in range(90, 200) if not Path(f"/tmp/.X11-unix/X{n}").exists()
                      and not Path(f"/tmp/.X{n}-lock").exists())
        xvfb = subprocess.Popen(["Xvfb", f":{number}", "-screen", "0", "1600x900x24", "+extension", "RANDR",
                                 "-nolisten", "tcp"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        stack.callback(xvfb.wait)
        stack.callback(xvfb.terminate)
        deadline = time.monotonic() + 10
        while not Path(f"/tmp/.X11-unix/X{number}").exists():
            assert time.monotonic() < deadline and xvfb.poll() is None, "Xvfb did not start"
            time.sleep(0.05)
        x11_env = {k: v for k, v in os.environ.items() if k != "WAYLAND_DISPLAY"}
        x11_env["DISPLAY"] = f":{number}"
        os.environ["DISPLAY"] = f":{number}"
        probe = Probe()

        # The helper knows Eco's own windows by the program beside it.
        shutil.copy(HELPER, base / "eco-desktop")
        subprocess.run([os.environ.get("CC", "cc"), "-x", "c", "-", "-o", base / "eco-tray"], check=True,
                       input=b"#include <unistd.h>\nint main(void) { sleep(600); return 0; }\n")
        tray = subprocess.Popen([base / "eco-tray"])
        stack.callback(tray.wait)
        stack.callback(tray.terminate)
        socket_path = base / "desktop"
        helper = subprocess.Popen([base / "eco-desktop", socket_path], env=x11_env, stderr=subprocess.PIPE)
        stack.callback(helper.wait, 5)
        stack.callback(helper.terminate)
        while not socket_path.exists():
            assert time.monotonic() < deadline and helper.poll() is None, helper.stderr.read()
            time.sleep(0.02)

        server_key = cli("keygen", base / "server.key").stdout.decode().strip()
        client_key = cli("keygen", base / "client.key").stdout.decode().strip()
        cli("trust", "add", base / "clients", client_key, "desktop")
        port = port_for()
        env = {**x11_env, "ECO_HOME": str(base / "eco"), "ECO_DESKTOP_SOCKET": str(socket_path),
               "ECO_HOST": "lab", "ECO_PEER": server_key}
        cli("host", "add", "lab", endpoint(port), base / "client.key", env=env)
        local = Path(selection(env, "--host", "lab")["socket"])
        server = stack.enter_context(background("serve", endpoint(port), base / "server.key", base / "clients",
                                                base, "run", env=env))
        assert b"listening" in server.stderr.readline()
        bridge = stack.enter_context(background("client", local, endpoint(port), base / "client.key", server_key,
                                                env=env))
        wait_ready(local, bridge)

        def desktop(*args, data=None):
            return cli("desktop", *args, env=env, data=data)

        # 1. Two monitors numbered by x, with image sizes at --max-dim 400.
        info = json.loads(desktop("info", "--max-dim", "400").stdout)
        assert info["backend"] == "x11" and len(info["monitors"]) == 2, info
        left, right = info["monitors"]
        assert (left["name"], left["bounds"], left["image"]) == ("L", {"x": 0, "y": 0, "width": 800, "height": 900},
                                                                 {"width": 356, "height": 400}), left
        assert (right["name"], right["bounds"]["x"], right["primary"]) == ("R", 800, False), right
        layout = info["layout"]

        # 2. Native PNG of the right monitor shows the probe's right color.
        result = desktop("capture", "--format", "png", "--max-dim", "0", "--monitor", "2", "--no-cursor", "--meta")
        width, height, rows = png_pixels(result.stdout)
        assert (width, height) == (800, 900)
        assert rows[450][3 * 400:3 * 400 + 3] == RIGHT.to_bytes(3, "big")
        meta = json.loads(result.stderr)
        assert meta["layout"] == layout and meta["bounds"]["x"] == 800 and meta["image"] == {"width": 800, "height": 900}
        width, height, rows = png_pixels(desktop("capture", "--format", "png", "--max-dim", "400", "--monitor", "1",
                                                 "--no-cursor").stdout)
        assert (width, height) == (356, 400) and rows[200][3 * 178:3 * 178 + 3] == LEFT.to_bytes(3, "big")
        jpeg = desktop("capture").stdout
        assert jpeg[:2] == b"\xff\xd8" and jpeg[-2:] == b"\xff\xd9"
        probe.events()

        # 3. Image coordinates map to root pixels and back. The owner's pointer stays.
        probe.warp(700, 700)
        probe.events()
        desktop("move", "123", "45", "--monitor", "2", "--max-dim", "400")
        expected = (800 + to_pixel(123, 356, 800), to_pixel(45, 400, 900))
        motions = [e for e in probe.events() if e[0] == MOTION]
        assert motions and motions[-1][1:3] == expected, (motions, expected)
        pointer = json.loads(desktop("info", "--max-dim", "400").stdout)["pointer"]
        assert pointer == {"monitor": 2, "x": 123, "y": 45}, pointer
        assert probe.pointer() == (700, 700, 0) and len(probe.remote_pointers()) == 1, probe.pointer()

        # 4. Double middle click with Ctrl.
        desktop("click", "10", "10", "middle", "--count", "2", "--mods", "Ctrl", "--monitor", "1")
        presses = [e for e in probe.events() if e[0] == BUTTON_PRESS]
        assert len(presses) == 2 and all(e[4] == 2 and e[3] & CONTROL_MASK for e in presses), presses

        # 5. Drag from one point to another with the left button held.
        desktop("drag", "100", "100", "300", "200", "--max-dim", "0", "--monitor", "1")
        events = probe.events()
        kinds = [e[0] for e in events]
        press, release = kinds.index(BUTTON_PRESS), kinds.index(BUTTON_RELEASE)
        assert events[press][1:3] == (100, 100) and events[release][1:3] == (300, 200), events
        assert kinds[press + 1:release].count(MOTION) >= 6, events

        # 6. Three notches up.
        desktop("scroll", "0", "-3")
        presses = [e[4] for e in probe.events() if e[0] == BUTTON_PRESS]
        assert presses == [4, 4, 4], presses

        # The remote pointer is taken away some time after the last command.
        assert probe.pointer() == (700, 700, 0), probe.pointer()
        probe.no_remote_pointer(6)

        # 7-8. Keys with modifiers and named keys.
        desktop("key", "Ctrl+Shift+t")
        keys = [e for e in probe.events() if e[0] == KEY_PRESS and e[2] == ord("t")]
        assert len(keys) == 1 and keys[0][3] & (SHIFT_MASK | CONTROL_MASK) == SHIFT_MASK | CONTROL_MASK, keys
        desktop("key", "F12", "KP_Enter")
        keys = [e[2] for e in probe.events() if e[0] == KEY_PRESS]
        assert keys == [0xFFC9, 0xFF8D], keys

        # 9. Text, including characters that need Shift and characters the layout lacks.
        desktop("type", "aZ!é€")
        typed = "".join(keysym_char(e[1]) for e in probe.events()
                        if e[0] == KEY_PRESS and e[1] not in (0xFFE1, 0xFFE2))
        assert typed == "aZ!é€", typed

        # 10. Clipboard both ways.
        desktop("clipboard", "set", "héllo")
        assert probe.read_clipboard() == "héllo".encode()
        with subprocess.Popen([str(ROOT / "bin" / "eco"), "desktop", "clipboard", "get"], env=env,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE) as getter:
            probe.own_clipboard(b"xyz", getter)
            output, errors = getter.communicate(timeout=5)
        assert getter.returncode == 0 and output == b"xyz", (getter.returncode, output, errors)

        # A person in control: their name beside a second pointer, drags, scrolling and typing.
        control = Control(socket_path, b"studio")
        probe.events()
        control.pointer(3, 200, 200)
        control.pointer(4, 200, 200)
        control.pointer(3, 260, 240)
        events = probe.events()
        assert (BUTTON_PRESS, 200, 200) in [e[:3] for e in events], events
        assert events[-1][:3] == (MOTION, 260, 240) and events[-1][3] & 0x100, events
        assert probe.pointer() == (700, 700, 0), probe.pointer()
        control.scroll(0, 2)
        assert [e[1:3] + e[4:] for e in probe.events() if e[0] == BUTTON_PRESS] == [(260, 240, 5)] * 2
        control.key(True, "x")
        control.key(False, "x")
        assert [e[2] for e in probe.events() if e[0] == KEY_PRESS] == [ord("x")]
        shot = desktop("capture", "--format", "png", "--max-dim", "0", "--monitor", "1", "--no-cursor").stdout
        width, height, rows = png_pixels(shot)
        accent = bytes.fromhex("7cebc6")
        points = [(x, y) for y in range(230, 300) for x in range(250, 400) if rows[y][3 * x:3 * x + 3] == accent]
        assert len(points) > 300, "no name beside the pointer"
        left, top = min(x for x, _ in points), min(y for _, y in points)
        assert 270 <= left <= 278 and 250 <= top <= 259, (left, top)
        assert any(rows[y][3 * x:3 * x + 3] == bytes.fromhex("0b1415") for y in range(top, top + 20)
                   for x in range(left, left + 60)), "no dark text"

        # Leaving releases the button and removes the pointer and the name.
        control.socket.close()
        assert BUTTON_RELEASE in [e[0] for e in probe.events()]
        probe.no_remote_pointer(1)
        rows = png_pixels(desktop("capture", "--format", "png", "--max-dim", "0", "--monitor", "1",
                                  "--no-cursor").stdout)[2]
        assert rows[points[0][1]][3 * points[0][0]:3 * points[0][0] + 3] == LEFT.to_bytes(3, "big")

        # Eco's own windows take neither clicks nor keys from outside.
        own = probe.eco_window(tray.pid, 100, 600, 80, 60)
        refused = cli("desktop", "click", "120", "620", "--max-dim", "0", "--monitor", "1", env=env, check=False)
        assert refused.returncode == 125 and b"Eco's own windows" in refused.stderr, refused.stderr
        probe.x.XSetInputFocus(probe.display, own, 2, 0)
        probe.x.XSync(probe.display, 0)
        refused = cli("desktop", "type", "yes", env=env, check=False)
        assert refused.returncode == 125 and b"Eco's own windows" in refused.stderr, refused.stderr
        control = Control(socket_path, b"studio")
        control.pointer(4, 120, 620)
        control.pointer(5, 120, 620)
        control.key(True, "y")
        control.key(False, "y")
        assert not {BUTTON_PRESS, KEY_PRESS} & {e[0] for e in probe.events()}
        control.pointer(4, 400, 620)
        control.pointer(5, 400, 620)
        assert [e[1:3] for e in probe.events() if e[0] == BUTTON_PRESS] == [(400, 620)]
        control.socket.close()
        probe.x.XDestroyWindow(probe.display, own)
        probe.x.XSetInputFocus(probe.display, probe.window, 2, 0)
        probe.x.XSync(probe.display, 0)

        # Drive the second monitor from an MCP screenshot and verify actual X11 events.
        with tools(env) as agent:
            assert json.loads(call(agent, "screen_info")[0]["text"])["layout"] == layout
            image = call(agent, "screenshot", monitor=2)[1]
            width, height, rows = png_pixels(base64.b64decode(image["data"], validate=True))
            assert (width, height) == (800, 900)
            assert rows[100][300:303] == RIGHT.to_bytes(3, "big")
            probe.events()
            call(agent, "move", x=111, y=123)
            call(agent, "click", x=100, y=100)
            call(agent, "type", text="eco")
            call(agent, "key", spec="Enter")
            events = probe.events()
            assert any(e[0] == MOTION and e[1:3] == (911, 123) for e in events)
            assert [e[1:3] for e in events if e[0] == BUTTON_PRESS] == [(900, 100)]
            assert [e[2] for e in events if e[0] == KEY_PRESS] == [101, 99, 111, 0xff0d]

        # 11. A stale layout serial is rejected once the monitors change.
        desktop("move", "1", "1", "--layout", str(layout))
        probe.delete_monitor(b"R")
        stale = cli("desktop", "move", "1", "1", "--layout", str(layout), env=env, check=False)
        assert stale.returncode == 125 and b"desktop layout changed" in stale.stderr, stale.stderr
        assert len(json.loads(desktop("info").stdout)["monitors"]) == 1

        # The second pointer goes with the helper, even one that is killed.
        desktop("move", "1", "1")
        assert probe.remote_pointers()
        helper.kill()
        helper.wait(5)
        probe.no_remote_pointer(5)
        helper = subprocess.Popen([base / "eco-desktop", base / "again"], env=x11_env, stderr=subprocess.PIPE)
        while not (base / "again").exists():
            assert helper.poll() is None, helper.stderr.read()
            time.sleep(0.02)
        control = Control(base / "again", b"studio")
        control.pointer(3, 10, 10)
        assert probe.remote_pointers()
        helper.terminate()
        assert helper.wait(5) == 0, helper.stderr.read()
        probe.no_remote_pointer(1)
    print("Desktop X11 helper: monitors, capture, pointer, keys, typing, clipboard and layout checks passed")


if __name__ == "__main__":
    main()
