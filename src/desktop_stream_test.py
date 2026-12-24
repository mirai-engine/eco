#!/usr/bin/env python3
"""Real Xvfb video that survives a lost packet, and a long-lived input session."""
from contextlib import ExitStack
import ctypes as C
import os
from pathlib import Path
import re
import select
import socket
import struct
import subprocess
from tempfile import TemporaryDirectory
from threading import Event, Thread
import time

from desktop_x11_test import HELPER, Probe, MOTION, KEY_PRESS, KEY_RELEASE, BUTTON_PRESS, BUTTON_RELEASE
from extended_test import endpoint, port_for, wait_ready
from smoke import BINARY, background, cli, send_message, read_message


def relay(sock, target, stop, drop):
    """Pass everything both ways, except one packet of video from the server when `drop` is set."""
    client = None
    sock.settimeout(0.1)
    while not stop.is_set():
        try:
            packet, source = sock.recvfrom(4096)
        except socket.timeout:
            continue
        if source != target:
            client = source
            sock.sendto(packet, target)
        elif len(packet) > 150 and drop.is_set():
            drop.clear()
        else:
            sock.sendto(packet, client)


def check_input(env, probe):
    with socket.socket(socket.AF_UNIX) as control:
        control.settimeout(4)
        control.connect(env["ECO_SOCKET"])
        send_message(control, 31, bytes([2, 14]))
        assert read_message(control) == bytes([39])
        text = b"streaming clipboard " * 200
        send_message(control, 28, bytes([2, 12]) + text[:1000])
        for i in (1000, 2000):
            send_message(control, 28, text[i:i+1000])
        send_message(control, 20, text[3000:])
        started = time.monotonic()
        for i in range(100):
            send_message(control, 20, struct.pack("<BBIBBHHH10x", 2, 3, 0, 1, 1, 0, i, i))
        for action in (4, 5):
            send_message(control, 20, bytes([2, action]) + bytes(22))
        for action in (15, 16, 15):
            send_message(control, 20, struct.pack("<BBBBBI", 2, action, 1, 0, 0, ord("a")))
        events = []
        while time.monotonic() - started < 3:
            events += probe.events(0.01)
            if sum(e[0] == KEY_PRESS for e in events) >= 2:
                break
        elapsed = time.monotonic() - started
        assert any(e[:3] == (MOTION, 99, 99) for e in events), events[-5:]
        assert [e[0] for e in events if e[0] != MOTION] == [
            BUTTON_PRESS, BUTTON_RELEASE, KEY_PRESS, KEY_RELEASE, KEY_PRESS], events[-8:]
        assert elapsed < 1.5, elapsed
        assert probe.read_clipboard() == text
        print(f"100 moves + 5 transitions in {elapsed*1000:.1f} ms including 10 ms probe quiet time")
    assert any(e[0] == KEY_RELEASE for e in probe.events(0.35)), "held key not released"


def video(env, codec, drop, probe):
    command = [BINARY, "desktop", "stream", "--codec", codec, "--fps", "60", "--max-dim", "0",
               "--monitor", "1", "--bitrate", "4000"]
    x = probe.x
    x.XMoveWindow.argtypes = [C.c_void_p, C.c_ulong, C.c_int, C.c_int]
    x.XDestroyWindow.argtypes = [C.c_void_p, C.c_ulong]
    square = x.XCreateSimpleWindow(probe.display, probe.window, 0, 0, 180, 180, 0, 0, 0x1188DD)
    x.XMapWindow(probe.display, square)
    x.XSync(probe.display, 0)
    with subprocess.Popen(command, stdout=subprocess.PIPE, env=env) as process:
        try:
            data = bytearray()
            started = None
            deadline = time.monotonic() + 10
            while time.monotonic() < deadline:
                if not select.select([process.stdout], [], [], 1)[0]:
                    continue
                chunk = os.read(process.stdout.fileno(), 65536)
                assert chunk, "stream exited"
                data += chunk
                nal = [b[0] for b in re.split(b"\0\0\x01", data)[1:] if b]
                if codec == "h264":
                    kinds = [n & 31 for n in nal]
                    required, key = {7, 8, 5}, {5}
                else:
                    kinds = [(n >> 1) & 63 for n in nal]
                    required, key = {32, 33, 34}, {19, 20}
                if not started and required.issubset(kinds) and key.intersection(kinds):
                    started = time.monotonic()
                    drop.set()
                if started:
                    elapsed = time.monotonic() - started
                    # Change a pixel even on the first read so the lost packet precedes idle.
                    x.XMoveWindow(probe.display, square, 1 + int(elapsed * 460), int(elapsed * 340))
                    x.XSync(probe.display, 0)
                    if elapsed >= 1.1:
                        break
            assert started and not drop.is_set(), "no packet was lost"
            elapsed = time.monotonic() - started
            result = subprocess.run(["ffprobe", "-v", "error", "-count_frames", "-show_entries",
                                     "stream=nb_read_frames", "-of", "csv=p=0", "-f", codec, "-"],
                                    input=data, capture_output=True, check=True, timeout=10)
            assert not result.stderr, result.stderr
            fps = (int(result.stdout) - 1) / elapsed
            assert fps > 35, fps
            print(f"direct {codec}: {fps:.1f} decoded fps including a lost packet")
            # Let the final delta drain, then verify that a change resumes the same stream.
            deadline = time.monotonic() + 1
            while select.select([process.stdout], [], [], 0.15)[0]:
                assert os.read(process.stdout.fileno(), 65536), "disconnected while idle"
                assert time.monotonic() < deadline, "unchanged frames still streaming"
            x.XMoveWindow(probe.display, square, 0, 0)
            x.XSync(probe.display, 0)
            assert select.select([process.stdout], [], [], 0.5)[0], "no frame after idle"
            assert os.read(process.stdout.fileno(), 65536), "stream exited after idle"
            if codec == "h264":
                check_input(env, probe)
        finally:
            x.XDestroyWindow(probe.display, square)
            x.XSync(probe.display, 0)
            process.terminate()
            process.communicate(timeout=5)


def viewer(env, stack, probe, codec, mode="control"):
    # A second X server keeps the local viewer out of the remote capture.
    display = subprocess.Popen(["Xvfb", "-displayfd", "1", "-screen", "0", "1024x640x24",
                                "-nolisten", "tcp"], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    stack.callback(display.wait, 5)
    stack.callback(display.terminate)
    local = ":" + display.stdout.readline().decode().strip()
    viewer_env = {**env, "DISPLAY": local, "SDL_VIDEO_DRIVER": "x11", "SDL_RENDER_DRIVER": "software"}
    with background("desktop", mode, "--codec", codec, "--max-dim", "640", env=viewer_env) as window:
        deadline = time.monotonic() + 8
        while time.monotonic() < deadline:
            assert window.poll() is None, window.stderr.read()
            pixel = subprocess.run(["ffmpeg", "-loglevel", "error", "-f", "x11grab", "-video_size",
                                    "2x2", "-i", local + "+360,200", "-frames:v", "1", "-pix_fmt",
                                    "rgb24", "-f", "rawvideo", "-"], capture_output=True, check=True,
                                   timeout=4).stdout
            if pixel[0] > 150 and pixel[1] < 100 and pixel[2] < 80:
                if codec != "mjpeg":
                    assert select.select([window.stderr], [], [], 2)[0]
                    print(window.stderr.readline().decode().strip())
                print("SDL viewer displayed the remote red probe")
                if mode == "view" or codec == "h264":
                    display_ptr = C.c_void_p(probe.x.XOpenDisplay(local.encode()))
                    assert display_ptr.value
                    xtest = C.CDLL("libXtst.so.6")
                    probe.events(0.02)
                    xtest.XTestFakeMotionEvent(display_ptr, 0, 512, 320, 0)
                    probe.x.XSync(display_ptr, 0)
                    # No window manager here gives the focus, and the viewer takes input only with it.
                    root, child, spare = C.c_ulong(), C.c_ulong(), (C.c_int * 5)()
                    probe.x.XQueryPointer(display_ptr, C.c_ulong(probe.x.XDefaultRootWindow(display_ptr)), C.byref(root),
                                          C.byref(child), *(C.byref(spare, 4 * i) for i in range(5)))
                    probe.x.XSetInputFocus(display_ptr, child, 1, 0)
                    # Where the X server says that screen ends is not always where Xvfb was told to end it.
                    x, y, size = C.c_int(), C.c_int(), [C.c_uint() for _ in range(4)]
                    probe.x.XGetGeometry(display_ptr, child, C.byref(C.c_ulong()), C.byref(x), C.byref(y),
                                         *(C.byref(value) for value in size))
                    probe.x.XSync(display_ptr, 0)
                    time.sleep(0.2)
                    probe.events(0.1)
                    xtest.XTestFakeMotionEvent(display_ptr, 0, x.value + size[0].value // 2, y.value + size[1].value // 2, 0)
                    for down in (1, 0):
                        xtest.XTestFakeButtonEvent(display_ptr, 1, down, 0)
                        xtest.XTestFakeKeyEvent(display_ptr, 38, down, 0)  # Xvfb's A key
                    probe.x.XSync(display_ptr, 0)
                    events = probe.events(0.4)
                    if mode == "view":
                        assert not events, events
                        assert window.poll() is None
                        probe.x.XCloseDisplay(display_ptr)
                        print("View only ignored keyboard and pointer input on a link that can control")
                        return
                    for kind in (BUTTON_PRESS, BUTTON_RELEASE, KEY_PRESS, KEY_RELEASE):
                        assert any(e[0] == kind for e in events), events
                    assert any(e[0] == MOTION and abs(e[1]-400) < 5 for e in events), events
                    probe.x.XCloseDisplay(display_ptr)
                    print("SDL forwarded pointer, mouse and keyboard transitions")

                return
        raise AssertionError("no decoded probe pixels")


def loss_proxy(stack, port):
    sock = stack.enter_context(socket.socket(socket.AF_INET, socket.SOCK_DGRAM))
    sock.bind(("127.0.0.1", 0))
    stop, drop = Event(), Event()
    proxy = Thread(target=relay, args=(sock, ("127.0.0.1", port), stop, drop))
    proxy.start()
    stack.callback(proxy.join)
    stack.callback(stop.set)
    return endpoint(sock.getsockname()[1]), drop


def main():
    with TemporaryDirectory(prefix="eco-stream-") as directory, ExitStack() as stack:
        base = Path(directory)
        xvfb = subprocess.Popen(["Xvfb", "-displayfd", "1", "-screen", "0", "1600x900x24",
                                 "-nolisten", "tcp"], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        stack.callback(xvfb.wait, 5)
        stack.callback(xvfb.terminate)
        os.environ["DISPLAY"] = ":" + xvfb.stdout.readline().decode().strip()
        os.environ.pop("WAYLAND_DISPLAY", None)
        probe = Probe()
        local = base / "client"
        env = {**os.environ, "ECO_SOCKET": str(local), "ECO_DESKTOP_SOCKET": str(base / "helper")}
        helper = subprocess.Popen([HELPER, base / "helper"], env=env)
        stack.callback(helper.wait, 5)
        stack.callback(helper.terminate)
        wait_ready(base / "helper", helper)
        server_key = cli("keygen", base / "server.key").stdout.decode().strip()
        client_key = cli("keygen", base / "client.key").stdout.decode().strip()
        cli("trust", "add", base / "clients", client_key, "desktop")
        port = port_for()
        direct, drop = loss_proxy(stack, port)
        server = stack.enter_context(background("serve", endpoint(port), base / "server.key",
                                                base / "clients", base, "run", env=env))
        assert b"listening" in server.stderr.readline()
        bridge = stack.enter_context(background("client", local, direct,
                                                base / "client.key", server_key, env=env))
        wait_ready(local, bridge)
        codecs = ["h264", "hevc"] if not env.get("ECO_VIDEO_ENCODER") else [
            "hevc" if env["ECO_VIDEO_ENCODER"].startswith(("hevc", "libx265")) else "h264"]
        if (BINARY.parent / "eco-viewer.so").exists():
            viewer(env, stack, probe, codecs[0], "view")
        for codec in codecs:
            video(env, codec, drop, probe)
            if (BINARY.parent / "eco-viewer.so").exists():
                viewer(env, stack, probe, codec)
        if not env.get("ECO_VIDEO_ENCODER") and (BINARY.parent / "eco-viewer.so").exists():
            viewer(env, stack, probe, "mjpeg")


if __name__ == "__main__":
    main()
