#!/usr/bin/env python3
"""Real Xvfb video, authenticated loss feedback, and a long-lived input session."""
from contextlib import ExitStack
import ctypes as C
import os
from pathlib import Path
import re
import select
import socket
import struct
import subprocess
import sys
from tempfile import TemporaryDirectory
from threading import Event, Thread
import time

from desktop_x11_test import HELPER, Probe, MOTION, KEY_PRESS, KEY_RELEASE, BUTTON_PRESS, BUTTON_RELEASE
from extended_test import endpoint, port_for, wait_ready
from relay_test import filtered_nat
from shares_test import rejected, selection
from smoke import BINARY, background, cli, send_message, read_message


def relay(sock, target, stop, drop, feedback):
    client = None
    sock.settimeout(0.1)
    while not stop.is_set():
        try:
            packet, source = sock.recvfrom(4096)
        except socket.timeout:
            continue
        assert len(packet) <= 1200
        if source == target:
            if packet[4:5] == b"\x0d" and drop.is_set():
                drop.clear()
                continue
            sock.sendto(packet, client)
        else:
            client = source
            if packet[4:5] == b"\x0f":
                feedback.set()
            sock.sendto(packet, target)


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


def video(env, codec, drop, feedback, probe):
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
            feedback.clear()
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
                    # Change a pixel even on the first read so the dropped frame precedes idle.
                    x.XMoveWindow(probe.display, square, 1 + int(elapsed * 460), int(elapsed * 340))
                    x.XSync(probe.display, 0)
                    if elapsed >= 1.1:
                        break
            assert started and not drop.is_set() and feedback.is_set(), "no IDR feedback"
            assert sum(n in key for n in kinds) >= 2, "no recovery IDR before the two-second GOP"
            elapsed = time.monotonic() - started
            result = subprocess.run(["ffprobe", "-v", "error", "-count_frames", "-show_entries",
                                     "stream=nb_read_frames", "-of", "csv=p=0", "-f", codec, "-"],
                                    input=data, capture_output=True, check=True, timeout=10)
            assert not result.stderr, result.stderr
            fps = (int(result.stdout) - 1) / elapsed
            assert fps > 35, fps
            print(f"direct {codec}: {fps:.1f} decoded fps including deliberate packet loss")
            # Let the final delta drain, then verify that a change resumes the same stream.
            deadline = time.monotonic() + 1
            while select.select([process.stdout], [], [], 0.15)[0]:
                assert os.read(process.stdout.fileno(), 65536), "disconnected while idle"
                assert time.monotonic() < deadline, "unchanged frames still streaming"
            feedback.clear()
            x.XMoveWindow(probe.display, square, 0, 0)
            x.XSync(probe.display, 0)
            assert select.select([process.stdout], [], [], 0.5)[0], "no frame after idle"
            resumed = os.read(process.stdout.fileno(), 65536)
            assert resumed and not feedback.is_set(), "gap after idle"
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
                assert select.select([window.stderr], [], [], 2)[0]
                print(window.stderr.readline().decode().strip())
                print("SDL viewer displayed the remote red probe")
                if mode == "view" or codec == "h264":
                    display_ptr = C.c_void_p(probe.x.XOpenDisplay(local.encode()))
                    assert display_ptr.value
                    xtest = C.CDLL("libXtst.so.6")
                    probe.events(0.02)
                    if mode == "view":
                        for down in (1, 0):
                            xtest.XTestFakeKeyEvent(display_ptr, 96, down, 0)  # F12
                    xtest.XTestFakeMotionEvent(display_ptr, 0, 512, 320, 0)
                    for down in (1, 0):
                        xtest.XTestFakeButtonEvent(display_ptr, 1, down, 0)
                        xtest.XTestFakeKeyEvent(display_ptr, 38, down, 0)  # Xvfb's A key
                    probe.x.XSync(display_ptr, 0)
                    events = probe.events(0.4)
                    if mode == "view":
                        assert not events, events
                        assert window.poll() is None
                        probe.x.XCloseDisplay(display_ptr)
                        print("View only ignored F12, keyboard and pointer input on a Full PC link")
                        return
                    for kind in (BUTTON_PRESS, BUTTON_RELEASE, KEY_PRESS, KEY_RELEASE):
                        assert any(e[0] == kind for e in events), events
                    assert any(e[0] == MOTION and abs(e[1]-400) < 5 for e in events), events
                    for key in (96, 38):  # F12 releases input before A
                        for down in (1, 0):
                            xtest.XTestFakeKeyEvent(display_ptr, key, down, 0)
                    probe.x.XSync(display_ptr, 0)
                    assert not any(e[0] == KEY_PRESS for e in probe.events(0.25))
                    probe.x.XCloseDisplay(display_ptr)
                    print("SDL forwarded pointer, mouse and keyboard transitions")

                return
        raise AssertionError("no decoded probe pixels")


def loss_proxy(stack, port):
    sock = stack.enter_context(socket.socket(socket.AF_INET, socket.SOCK_DGRAM))
    sock.bind(("127.0.0.1", 0))
    stop, drop, feedback = Event(), Event(), Event()
    proxy = Thread(target=relay, args=(sock, ("127.0.0.1", port), stop, drop, feedback))
    proxy.start()
    stack.callback(proxy.join)
    stack.callback(stop.set)
    return endpoint(sock.getsockname()[1]), drop, feedback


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
        hub_key = cli("keygen", base / "hub.key").stdout.decode().strip()
        cli("trust", "add", base / "peers", client_key, "client")
        cli("trust", "add", base / "peers", server_key, "server")
        hub_port = port_for()
        hub = stack.enter_context(background("relay", endpoint(hub_port), base / "hub.key",
                                             base / "peers", env=env))
        assert b"listening" in hub.stderr.readline()
        server_relay, _ = stack.enter_context(filtered_nat(hub_port))
        owner = dict(env, ECO_RELAY=server_relay, ECO_RELAY_PEER=hub_key)
        port = port_for()
        direct, drop, feedback = loss_proxy(stack, port)
        server = stack.enter_context(background("serve", endpoint(port), base / "server.key",
                                                base / "clients", base, "run", env=owner))
        assert b"listening" in server.stderr.readline()
        bridge = stack.enter_context(background("client", local, direct,
                                                base / "client.key", server_key, env=env))
        wait_ready(local, bridge)
        codecs = ["h264", "hevc"] if not env.get("ECO_VIDEO_ENCODER") else [
            "hevc" if env["ECO_VIDEO_ENCODER"].startswith(("hevc", "libx265")) else "h264"]
        if (BINARY.parent / "eco-viewer.so").exists():
            viewer(env, stack, probe, codecs[0], "view")
        for codec in codecs:
            video(env, codec, drop, feedback, probe)
            if (BINARY.parent / "eco-viewer.so").exists():
                viewer(env, stack, probe, codec)
        if not env.get("ECO_VIDEO_ENCODER") and (BINARY.parent / "eco-viewer.so").exists():
            viewer(env, stack, probe, "mjpeg")
        if "--terminal-relay" not in sys.argv:
            return
        cut = Event()
        direct, _ = stack.enter_context(filtered_nat(port, disconnected=cut))
        forwarded, _ = stack.enter_context(filtered_nat(hub_port))
        (base / "remote").mkdir(mode=0o700)
        remote = dict(owner, ECO_RELAY=forwarded, ECO_LAN="0", ECO_HOME=str(base / "remote"))
        del remote["ECO_SOCKET"]
        cli("trust", "add", base / "remote/servers", server_key, direct, env=remote)
        cli("host", "add", "lab", direct, base / "client.key", env=remote)
        remote["ECO_HOST"] = "lab"
        local = Path(selection(remote)["socket"])
        bridge = stack.enter_context(background("client", local, direct,
                                                base / "client.key", server_key, env=remote))
        wait_ready(local, bridge)
        assert cli("route", env=remote).stdout.startswith(b"udp\t")
        with socket.socket(socket.AF_UNIX) as control, subprocess.Popen(
                [BINARY, "desktop", "stream", "--codec", codecs[0]], env=remote,
                stdout=subprocess.PIPE, stderr=subprocess.PIPE) as video_proc:
            try:
                control.settimeout(5)
                control.connect(str(local))
                send_message(control, 31, bytes([2, 14]))
                assert read_message(control) == bytes([39])
                assert select.select([video_proc.stdout], [], [], 5)[0]
                assert os.read(video_proc.stdout.fileno(), 4096)
                cut.set()
                assert cli("run", "--", "/bin/echo", "online", env=remote).stdout == b"online\n"
                assert cli("route", env=remote).stdout.startswith(b"relay\t")
                assert b"direct connection" in read_message(control)
                _, error = video_proc.communicate(timeout=5)
                assert video_proc.returncode and b"direct connection" in error, error
            finally:
                if video_proc.poll() is None:
                    video_proc.kill()
        for codec in [*codecs, "mjpeg"]:
            error = rejected(remote, "desktop", "stream", "--codec", codec)
            assert b"direct connection" in error, error
        assert b"direct connection" in rejected(remote, "desktop", "capture")
        assert cli("ping", env=remote).stdout == b"pong\n"
        print("Relay stopped active video and control, refused new streams and kept the shell")


if __name__ == "__main__":
    main()
