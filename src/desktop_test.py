#!/usr/bin/env python3
"""Desktop protocol v2 through eco with a fake helper: exact helper requests, capture metadata,
queries, hostile helper replies, and video playback under UDP loss and reordering."""
from contextlib import ExitStack
import json
import os
from pathlib import Path
from queue import Queue
import re
import select
import socket
from socketserver import StreamRequestHandler, ThreadingUnixStreamServer
import struct
import subprocess
from tempfile import TemporaryDirectory
from threading import Event, Thread
import time

from extended_test import endpoint, port_for, wait_ready
from smoke import BINARY, background, cli, read_exact, read_message, send_message

SOURCE = Path(__file__).resolve().parent
CAPTURE_MAX = 16 * 1024 * 1024
STREAM_MAX = 256 * 1024
PNG = b"\x89PNG\r\n\x1a\n"
HELPER_MISMATCH = b"eco-desktop speaks v2; rebuild it with this eco"
CAPTURE, INFO, MOVE, DOWN, UP, CLICK, DRAG, SCROLL, TYPE, KEY, CLIP_GET, CLIP_SET = range(1, 13)


def fixture(number):
    # JPEG markers surround a deterministic payload for byte-exact transport assertions.
    return b"\xff\xd8" + bytes([number % 128]) * 20000 + b"\xff\xd9"


def png_fixture(size):
    body = bytes((i * 7 + i // 251) % 256 for i in range(size - len(PNG)))
    return PNG + body


def fit(width, height, max_dim):
    longest = max(width, height)
    if max_dim == 0 or longest <= max_dim:
        return width, height
    return max(1, (width * max_dim + longest // 2) // longest), max(1, (height * max_dim + longest // 2) // longest)


MONITORS = [  # id, primary, pixels, bounds, name
    (1, True, (3840, 2160), (0, 0, 1920, 1080), "DP-1"),
    (2, False, (1920, 1080), (1920, -200, 1920, 1080), 'HDMI "2"'),
]


def monitor_record(monitor):
    id_, primary, (pw, ph), (x, y, w, h), _ = monitor
    return struct.pack("<BBHHiiHH", id_, primary, pw, ph, x, y, w, h)


def layout_serial(monitors):
    value = 2166136261
    for monitor in monitors:
        for byte in monitor_record(monitor):
            value = ((value ^ byte) * 16777619) & 0xFFFFFFFF
    return value or 1


LAYOUT = layout_serial(MONITORS)


def info_fixture():
    body = struct.pack("<IBBBBHH", LAYOUT, 2, len(MONITORS), 2, 0, 1919, 5)
    for monitor in MONITORS:
        name = monitor[4].encode()
        body += monitor_record(monitor) + bytes([len(name)]) + name
    return body


def meta(monitor, image_format, max_dim):
    _, _, (pw, ph), (x, y, w, h), _ = MONITORS[monitor - 1]
    iw, ih = fit(pw, ph, max_dim)
    return struct.pack("<IBBHHHHHiiHH", LAYOUT, monitor, image_format, max_dim, pw, ph, iw, ih, x, y, w, h)


def pointer(action, x=0, y=0, x2=0, y2=0, has_point=True, layout=0, monitor=0, max_dim=1280, button=0,
            count=0, mods=0):
    return struct.pack("<BBIBBHHHhhBBB3x", 2, action, layout, monitor, 1 if has_point else 0, max_dim, x, y,
                       x2, y2, button, count, mods)


class DesktopHelper(StreamRequestHandler):
    def handle(self):
        server = self.server
        try:
            while True:
                size, = struct.unpack("<I", read_exact(self.request, 4))
                body = read_exact(self.request, size)
                server.requests.put(body)
                response = b"\0"
                if server.mode == "stale":
                    response = b"\1" + HELPER_MISMATCH
                elif body[1] == CAPTURE:
                    max_dim, image_format, _, monitor, _, max_bytes = struct.unpack("<HBBBBI", body[2:])
                    if max_bytes == STREAM_MAX:
                        server.frames += 1
                        response = b"\0" + meta(monitor or 1, 1, max_dim) + fixture(server.frames)
                    elif server.mode == "too long":
                        self.request.sendall(struct.pack("<I", 1 + 28 + CAPTURE_MAX + 1))
                        return
                    else:
                        image = server.png
                        if server.mode == "bad magic":
                            image = b"\x89PNX" + image[4:]
                        if server.mode == "wrong format":
                            image_format = 1
                        response = b"\0" + meta(monitor or 1, image_format, max_dim) + image
                elif body[1] == INFO:
                    response = b"\0" + info_fixture()
                elif body[1] == CLIP_GET:
                    response = b"\0" + server.clipboard
                self.request.sendall(struct.pack("<I", len(response)) + response)
        except (EOFError, BrokenPipeError, ConnectionResetError):
            pass


def relay(sock, server_port, stop, observed_sizes):
    """Of the large packets from the server, one in seven is lost and one in five goes after the next."""
    target = ("127.0.0.1", server_port)
    client = late = None
    count = 0
    sock.settimeout(0.05)
    while not stop.is_set():
        try:
            body, source = sock.recvfrom(4096)
        except socket.timeout:
            continue
        if source != target:
            client = source
            sock.sendto(body, target)
            continue
        observed_sizes.put(len(body))
        count += len(body) > 1000
        if len(body) > 1000 and count % 7 == 0:
            continue
        if len(body) > 1000 and count % 5 == 0 and late is None:
            late = body
            continue
        sock.sendto(body, client)
        if late:
            sock.sendto(late, client)
            late = None


def read_images(pipe, count):
    results = []
    pending = bytearray()
    deadline = time.monotonic() + 8
    while len(results) < count:
        remaining = deadline - time.monotonic()
        assert remaining > 0 and select.select([pipe], [], [], remaining)[0], "timed out reading JPEGs"
        body = os.read(pipe.fileno(), 8192)
        assert body, "desktop stream closed before reaching the requested number of images"
        pending.extend(body)
        while (end := pending.find(b"\xff\xd9")) >= 0:
            results.append(bytes(pending[:end + 2]))
            del pending[:end + 2]
    return results[:count]


def check_constants():
    header = dict(re.findall(r"^#define (DESKTOP_\w+) (\d+)$", (SOURCE / "desktop_ipc.h").read_text(), re.M))
    wire = dict(re.findall(r"^(DESKTOP_\w+) :: ([0-9*+ ]+)$", (SOURCE / "desktop_wire/wire.odin").read_text(), re.M))
    assert header and set(header) == set(wire), set(header) ^ set(wire)
    for name, value in wire.items():
        total = sum(eval_product(term) for term in value.split("+"))
        assert int(header[name]) == total, (name, header[name], total)


def eval_product(term):
    result = 1
    for factor in term.split("*"):
        result *= int(factor)
    return result


def fails(args, message, env, data=None):
    result = cli("desktop", *args, env=env, data=data, check=False)
    assert result.returncode == 125 and message in result.stderr, (args, result.returncode, result.stderr)


def main():
    check_constants()
    with TemporaryDirectory(prefix="eco-ui-", dir="/tmp") as directory, ExitStack() as stack:
        base = Path(directory)
        helper = stack.enter_context(ThreadingUnixStreamServer(str(base / "helper"), DesktopHelper))
        helper.requests = Queue()
        helper.frames = 0
        helper.mode = ""
        helper.png = png_fixture(3 * 1024 * 1024)
        helper.clipboard = ("héllo wörld 🎮\n" * 20000).encode()[:300 * 1024 - 3] + "€".encode()
        helper_thread = Thread(target=helper.serve_forever)
        helper_thread.start()
        stack.callback(helper_thread.join)
        stack.callback(helper.shutdown)

        server_key = cli("keygen", base / "server.key").stdout.decode().strip()
        client_key = cli("keygen", base / "client.key").stdout.decode().strip()
        cli("trust", "add", base / "clients", client_key, "desktop")
        port = port_for()
        sock = stack.enter_context(socket.socket(socket.AF_INET, socket.SOCK_DGRAM))
        sock.bind(("127.0.0.1", 0))
        stop, sizes = Event(), Queue()
        proxy = Thread(target=relay, args=(sock, port, stop, sizes))
        proxy.start()
        stack.callback(proxy.join)
        stack.callback(stop.set)
        address = endpoint(sock.getsockname()[1])
        local = base / "client"
        env = {**os.environ, "ECO_SOCKET": str(local), "ECO_DESKTOP_SOCKET": helper.server_address}
        server = stack.enter_context(background("serve", endpoint(port), base / "server.key",
                                                base / "clients", base, "run", env=env))
        assert b"listening" in server.stderr.readline()
        bridge = stack.enter_context(background("client", local, address, base / "client.key", server_key, env=env))
        wait_ready(local, bridge)

        def sent():
            return helper.requests.get(timeout=2)

        # Capture: a 3 MiB PNG arrives intact, the server sets max_bytes, --meta prints JSON.
        result = cli("desktop", "capture", "--format", "png", "--max-dim", "0", "--monitor", "2", "--meta", env=env)
        assert result.stdout == helper.png
        assert sent() == struct.pack("<BBHBBBBI", 2, CAPTURE, 0, 2, 70, 2, 1, CAPTURE_MAX)
        assert json.loads(result.stderr) == {
            "layout": LAYOUT, "monitor": 2, "format": "png", "image": {"width": 1920, "height": 1080},
            "pixels": {"width": 1920, "height": 1080}, "bounds": {"x": 1920, "y": -200, "width": 1920, "height": 1080},
        }
        result = cli("desktop", "capture", "--no-cursor", "--quality", "55", "--format", "png", env=env)
        assert result.stdout == helper.png and result.stderr == b""
        assert sent() == struct.pack("<BBHBBBBI", 2, CAPTURE, 1280, 2, 55, 0, 0, CAPTURE_MAX)

        # Every input form reaches the helper byte for byte.
        cases = [
            (["click", "10", "20", "middle", "--count", "2", "--mods", "Ctrl+Shift"],
             pointer(CLICK, 10, 20, button=2, count=2, mods=3)),
            (["click", "--triple", "1", "2", "right", "--monitor", "1", "--layout", str(LAYOUT)],
             pointer(CLICK, 1, 2, button=1, count=3, monitor=1, layout=LAYOUT)),
            (["move", "123", "45", "--max-dim", "400", "--monitor", "2"], pointer(MOVE, 123, 45, monitor=2, max_dim=400)),
            (["mouse-down"], pointer(DOWN, has_point=False)),
            (["mouse-up", "right"], pointer(UP, has_point=False, button=1)),
            (["mouse-down", "5", "6", "middle"], pointer(DOWN, 5, 6, button=2)),
            (["mouse-up", "5", "6"], pointer(UP, 5, 6)),
            (["drag", "1", "2", "300", "400", "--mods", "alt"], pointer(DRAG, 1, 2, 300, 400, mods=4)),
            (["scroll", "0", "-3"], pointer(SCROLL, 0, 0, 0, -3, has_point=False)),
            (["scroll", "10", "20", "1", "-2"], pointer(SCROLL, 10, 20, 1, -2)),
            (["key", "Ctrl+Shift+t", "Return"],
             struct.pack("<BBB", 2, KEY, 2) + struct.pack("<BBI", 3, 0, ord("t")) + struct.pack("<BBI", 0, 1, 0)),
            (["type", "Argentina 🎮"], bytes([2, TYPE]) + "Argentina 🎮".encode()),
        ]
        for args, expected in cases:
            cli("desktop", *args, env=env)
            assert sent() == expected, (args, expected)

        # Long text takes the Command_Spec path.
        text = "ab🎮" * 512
        assert len(text.encode()) == 3072
        cli("desktop", "type", text, env=env)
        assert sent() == bytes([2, TYPE]) + text.encode()
        clipboard = ("héllo wörld\n" * 9000).encode()[:100 * 1024]
        cli("desktop", "clipboard", "set", env=env, data=clipboard)
        assert sent() == bytes([2, CLIP_SET]) + clipboard
        cli("desktop", "clipboard", "set", "", env=env)
        assert sent() == bytes([2, CLIP_SET])

        # Queries.
        result = cli("desktop", "info", "--max-dim", "640", env=env)
        assert sent() == bytes([2, INFO])
        assert json.loads(result.stdout) == {
            "version": 2, "backend": "x11", "layout": LAYOUT, "max_dim": 640,
            "pointer": {"monitor": 2, "x": 639, "y": 1},
            "monitors": [
                {"id": 1, "name": "DP-1", "primary": True, "pixels": {"width": 3840, "height": 2160},
                 "bounds": {"x": 0, "y": 0, "width": 1920, "height": 1080}, "scale": 2.0,
                 "image": {"width": 640, "height": 360}},
                {"id": 2, "name": 'HDMI "2"', "primary": False, "pixels": {"width": 1920, "height": 1080},
                 "bounds": {"x": 1920, "y": -200, "width": 1920, "height": 1080}, "scale": 1.0,
                 "image": {"width": 640, "height": 360}},
            ],
        }
        result = cli("desktop", "clipboard", "get", env=env)
        assert sent() == bytes([2, CLIP_GET]) and result.stdout == helper.clipboard

        # Control reaches the helper with the name that this computer keeps, never one from the client.
        for hello, accepted in ((bytes([2, 14]), True), (bytes([2, 14]) + b"boss", False)):
            with socket.socket(socket.AF_UNIX) as control:
                control.settimeout(4)
                control.connect(str(local))
                send_message(control, 31, hello)
                assert (read_message(control) == bytes([39])) == accepted
                if accepted:
                    assert sent() == bytes([2, 14]) + b"desktop"
        assert helper.requests.empty()

        # Hostile helper replies and local usage errors fail cleanly with exit 125.
        for mode, message in (("bad magic", b"invalid PNG"), ("wrong format", b"invalid desktop capture metadata"),
                              ("too long", b"invalid desktop response length")):
            helper.mode = mode
            fails(["capture", "--format", "png"], message, env)
            sent()
        helper.mode = "stale"
        fails(["move", "1", "1"], HELPER_MISMATCH, env)
        sent()
        helper.mode = ""
        fails(["scroll", "0", "0"], b"nonzero DX or DY", env)
        fails(["click", "1", "2", "--count", "4"], b"--count must be", env)
        fails(["key", "Hyper+x"], b"unknown modifier", env)
        fails(["clipboard", "set"], b"UTF-8", env, data=b"a\0b")
        assert helper.requests.empty()

        command = [BINARY, "desktop", "stream", "6"]
        with subprocess.Popen(command, env=env, stdout=subprocess.PIPE) as video:
            try:
                assert read_images(video.stdout, 3) == [fixture(1), fixture(2), fixture(3)]
                assert sent() == struct.pack("<BBHBBBBI", 2, CAPTURE, 1280, 1, 70, 0, 1, STREAM_MAX)
                cli("desktop", "key", "Return", env=env)
                cli("ping", env=env)
                assert all(0 < length <= 1200 for length in list(sizes.queue))
                assert max(sizes.queue) > 1000
            finally:
                video.terminate()
                video.wait(timeout=5)

        with subprocess.Popen(command, env=env, stdout=subprocess.PIPE) as video, socket.socket(socket.AF_UNIX) as control:
            try:
                assert read_images(video.stdout, 1)
                control.settimeout(4)
                control.connect(str(local))
                send_message(control, 31, bytes([2, 14]))
                assert read_message(control) == bytes([39])
                # The same device again takes the place of its video, and of the keys and buttons it holds.
                with subprocess.Popen(command, env=env, stdout=subprocess.PIPE) as again:
                    try:
                        assert read_images(again.stdout, 1)
                        assert read_message(control) == bytes([38]) + b"this device opened the screen again"
                        video.stdout.read()
                        assert video.wait(timeout=5)
                    finally:
                        again.terminate()
                        again.wait(timeout=5)
            finally:
                video.terminate()
                video.wait(timeout=5)

        readonly_port = port_for()
        readonly = stack.enter_context(background("serve", endpoint(readonly_port), base / "server.key",
                                                  base / "clients", base, "read", env=env))
        assert b"listening" in readonly.stderr.readline()
        readonly_socket = base / "readonly"
        readonly_env = {**env, "ECO_SOCKET": str(readonly_socket)}
        readonly_client = stack.enter_context(background("client", readonly_socket, endpoint(readonly_port),
                                                         base / "client.key", server_key, env=readonly_env))
        wait_ready(readonly_socket, readonly_client)
        for args in (["capture"], ["info"], ["clipboard", "get"], ["type", "x" * 2000]):
            fails(args, b"requires Run mode", readonly_env)

    print("Desktop v2 capture, queries, input forms, hostile replies, MTU, loss recovery, cancellation, "
          "and access checks passed")


if __name__ == "__main__":
    main()
