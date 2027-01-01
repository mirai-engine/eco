#!/usr/bin/env python3
"""The viewer window end to end: eco, its daemon and a server, with a helper that fails in every way a real one
does. No screen is captured and no window appears. ECO_VIEWER_SHOTS keeps a picture of each state."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, contextmanager
import os
from pathlib import Path
from queue import Empty, Queue
import shutil
from socketserver import StreamRequestHandler, ThreadingUnixStreamServer
import struct
import subprocess
import sys
import tempfile
from threading import Thread
import time

from extended_test import endpoint, port_for, wait_ready
from path_emulator import Emulator
from smoke import BINARY, background, cli, read_exact

SOURCE = Path(__file__).resolve().parent
ROOT = SOURCE.parent
VIDEO, CONTROL, KEY_DOWN, KEY_UP, RELEASE = 13, 14, 15, 16, 17
MOVE, DOWN, UP = 3, 4, 5
CONNECTING, FAILED, PLAYING = range(3)


def compile_c(target, *arguments, packages):
    flags = subprocess.check_output(["pkg-config", "--cflags", "--libs", *packages], text=True).split()
    subprocess.run([os.environ.get("CC", "cc"), "-std=gnu11", "-O2", "-Wall", "-Wextra", "-Werror",
                    "-isystem", ROOT / ".eco-deps/stb", *arguments, *flags, "-o", target], check=True)


def frames(path):
    data, result = path.read_bytes(), []
    while data:
        size, = struct.unpack("<I", data[:4])
        result.append(data[4:4 + size])
        data = data[4 + size:]
    return result


class Helper(ThreadingUnixStreamServer):
    """What eco-desktop does, by `mode`: the name of a recording, `error TEXT`, or `die RECORDING` after 20 frames."""
    daemon_threads = True

    def __init__(self, path, recordings):
        super().__init__(str(path), HelperCall)
        self.recordings, self.mode, self.input_error = recordings, "h264", ""
        self.refuse_control = False
        self.requests, self.events = Queue(), Queue()


class HelperCall(StreamRequestHandler):
    def reply(self, body, ok=True):
        self.request.sendall(struct.pack("<IB", 1 + len(body), 0 if ok else 1) + body)

    def handle(self):
        server, sent = self.server, 0
        try:
            while True:
                size, = struct.unpack("<I", read_exact(self.request, 4))
                body = read_exact(self.request, size)
                kind, _, name = server.mode.rpartition(" ") if server.mode.startswith("die") else ("", "", server.mode)
                if body[1] == VIDEO:
                    server.requests.put(body)
                    if name.startswith("error "):
                        self.reply(name[6:].encode(), False)
                        continue
                    if kind == "die" and sent >= 20:
                        return
                    if name == "nexus":  # JPEG, tiles and AV1, and nothing else
                        name = {4: "av1", 5: "tiles"}.get(body[4], "mjpeg")
                    recording = server.recordings["mjpeg" if name == "broken" and body[4] == 1 else name]
                    # A request for a keyframe comes first, and the recording has one every twenty frames.
                    self.reply(recording[sent % len(recording)])
                    sent += 1
                elif body[1] == CONTROL:
                    server.events.put(body)
                    self.reply(b"not now" if server.refuse_control else b"", not server.refuse_control)
                else:
                    server.events.put(body)
                    self.reply(server.input_error.encode(), not server.input_error)
        except (EOFError, BrokenPipeError, ConnectionResetError):
            pass


class Window:
    """A viewer that is running, by its test library."""
    def __init__(self, bench, *args, env=None, scale="1"):
        self.bench, self.folder = bench, Path(tempfile.mkdtemp(dir=bench.base))
        self.commands = self.folder / "commands"
        self.commands.touch()
        self.count = 0
        self.log = open(self.folder / "log", "wb+")
        env = {**(env or bench.env), "ECO_TEST_COMMANDS": str(self.commands), "ECO_TEST_SCALE": scale,
               "SDL_VIDEO_DRIVER": "dummy", "SDL_RENDER_DRIVER": "software"}
        self.process = subprocess.Popen([bench.binary, "--host", "studio", "--pc", "desktop", *args], env=env, stderr=self.log)

    def __enter__(self):
        return self

    def __exit__(self, *_):
        if self.process.poll() is None:
            self.process.kill()
        self.process.wait()
        self.log.close()

    def do(self, *words):
        with open(self.commands, "a") as file:
            print(*words, file=file)

    def ask(self, word):
        self.count += 1
        path = self.folder / f"{word}{self.count}"
        self.do(word, path)
        deadline = time.monotonic() + 5
        while not path.exists():
            assert self.process.poll() is None, ("the window went away", self.text())
            assert time.monotonic() < deadline, f"no {word}"
            time.sleep(0.005)
        return path

    def state(self):
        screen, mouse, keyboard, cursor, focus, *buttons = self.ask("state").read_text().split()
        # Never the mouse, in any state.
        assert mouse == "0" and cursor == "1"
        self.focus, self.buttons = focus == "1", [float(b) for b in buttons]
        assert keyboard == "0" or int(screen) == PLAYING and self.focus
        return int(screen)

    def until(self, screen, seconds=8):
        start = time.monotonic()
        while (now := self.state()) != screen:
            assert time.monotonic() - start < seconds, (now, screen, self.text())
            time.sleep(0.02)
        return time.monotonic() - start

    def text(self):
        self.log.flush()
        return (self.folder / "log").read_text()

    def shot(self, name):
        path = self.ask("shot")
        if folder := os.environ.get("ECO_VIEWER_SHOTS"):
            Path(folder).mkdir(parents=True, exist_ok=True)
            shutil.copy(path, Path(folder) / f"{name}.bmp")
        data = path.read_bytes()
        start, = struct.unpack("<I", data[10:14])
        width, height = struct.unpack("<ii", data[18:26])
        depth, = struct.unpack("<H", data[28:30])
        stride = (width * depth // 8 + 3) & ~3

        def pixel(x, y):
            row = height - 1 - y if height > 0 else y
            at = start + row * stride + x * depth // 8
            return data[at + 2], data[at + 1], data[at]
        return pixel

    def playing(self, name="video"):
        """The left half of the recording is red and the right one blue."""
        self.until(PLAYING)
        pixel = self.shot(name)
        left, right = pixel(300, 550), pixel(900, 550)
        assert left[0] > 180 and max(left[1:]) < 90, left
        assert right[2] > 180 and max(right[:2]) < 90, right

    def failed(self, reason, name, seconds=8):
        self.until(FAILED, seconds)
        assert reason in self.text(), self.text()
        pixel = self.shot(name)
        x, y = self.buttons[:2]
        assert pixel(int(x) + 20, int(y) + 6) == (0x7c, 0xeb, 0xc6), "no Retry"
        assert pixel(5, 5) == (0x0b, 0x14, 0x15)
        time.sleep(0.3)
        assert self.process.poll() is None

    def press(self, button):
        x, y = self.buttons[0:2] if button == "retry" else self.buttons[2:4]
        self.do("press", x + 20, y + 10)
        self.do("release", x + 20, y + 10)

    def retry(self):
        self.press("retry")
        start = time.monotonic()
        while self.state() == FAILED:
            assert time.monotonic() - start < 2, "Retry did nothing"

    def ends(self, code):
        assert self.process.wait(5) == code, (self.process.returncode, self.text())


def build(base):
    """A copy of eco beside the test library, because it loads the viewer from its own folder, and recordings of
    a drawing with each codec."""
    (base / "bin").mkdir()
    (base / "frames").mkdir()
    shutil.copy(BINARY, base / "bin/eco")
    suffix = "dylib" if sys.platform == "darwin" else "so"
    compile_c(base / f"bin/eco-viewer.{suffix}", "-shared", "-fPIC", SOURCE / "desktop_viewer_test.c",
              packages=("sdl3", "sdl3-ttf", "libavcodec", "libavutil", "libswscale"))
    compile_c(base / "encoders", SOURCE / "desktop_encoder_test.c", "-lm", packages=("libavcodec", "libavutil", "libswscale"))
    subprocess.run([base / "encoders", base / "frames"], check=True, stderr=subprocess.DEVNULL)
    return base / "bin/eco", {path.name: frames(path) for path in (base / "frames").iterdir()}


class Bench:
    """Two computers and what runs on them, for one of the parts below."""
    def __init__(self, base, binary, recordings):
        base.mkdir(mode=0o700)
        self.base, self.binary, self.recordings, self.helper = base, binary, dict(recordings), None
        self.server_key = cli("keygen", base / "server.key").stdout.decode().strip()
        self.client_key = cli("keygen", base / "client.key").stdout.decode().strip()
        cli("trust", "add", base / "clients", self.client_key, "desktop")
        self.port = port_for()
        clean = {k: v for k, v in os.environ.items() if not k.startswith("ECO_") or k == "ECO_VIDEO_DECODER"}
        self.clean = {**clean, "ECO_LAN": "0", "ECO_DESKTOP_SOCKET": str(base / "helper")}
        self.env = self.client("client", endpoint(self.port))

    def client(self, name, address, key="client.key", **options):
        """The other computer, that knows the server as studio at an address."""
        env = {**self.clean, "ECO_HOME": str(self.base / name), **options}
        (self.base / name).mkdir(mode=0o700)
        cli("trust", "add", self.base / name / "servers", self.server_key, address, env=env)
        cli("host", "add", "studio", address, self.base / key, env=env)
        return env

    def start_helper(self):
        self.helper = Helper(self.base / "helper", self.recordings)
        Thread(target=self.helper.serve_forever, daemon=True).start()

    def stop_helper(self):
        self.helper.shutdown()
        self.helper.server_close()
        (self.base / "helper").unlink()

    @contextmanager
    def server(self, address=None, clients="clients", **options):
        with background("serve", address or endpoint(self.port), self.base / "server.key", self.base / clients, self.base,
                        "run", env={**self.clean, "ECO_HOME": str(self.base / "home"), **options}) as process:
            line = process.stderr.readline()
            assert b"listening" in line, line
            yield process


def waiting(bench):
    """Nobody there. The window says it, tries again on Retry, and closes when told to."""
    with Window(bench, "view") as window:
        window.until(CONNECTING)
        window.shot("connecting")
        window.failed("no authenticated direct path", "unreachable", 12)
        with bench.server():
            # Allowed a moment ago: the helper appears three seconds later.
            window.retry()
            time.sleep(3)
            assert window.state() == CONNECTING
            bench.start_helper()
            window.playing()
            assert bench.helper.requests.get(timeout=1)[4] == 2, "H.264 unless asked"
            # The other computer goes away.
        window.failed("connection lost", "ended", 20)
        window.press("close")
        window.ends(125)


def tiles(window):
    """What did not come again stays, to the last bit, and the pointer is over it. The window is 1.8 times the picture."""
    time.sleep(1)
    pixel = window.shot("tiles-later")
    assert pixel(20, 20) == pixel(300, 550) == (230, 20, 20) and pixel(1100, 20) == pixel(900, 550) == (20, 20, 230)
    colors = {pixel(x, y) for x in range(0, 560) for y in range(180, 214)}
    assert (0x17, 0x14, 0x2a) in colors and (230, 230, 230) in colors, "no pointer over the square"


def codecs(bench):
    """The codec that comes is the one shown, whatever was asked."""
    bench.start_helper()
    helper = bench.helper
    with bench.server():
        for mode in ("h264", "hevc", "adapted", "mjpeg", "av1", "tiles", "from-tiles"):
            if not bench.recordings[mode]:
                print(f"{mode}: this FFmpeg has no encoder to record it")
                continue
            helper.mode = mode
            asked = {"mjpeg": "h264", "av1": "av1", "tiles": "tiles", "from-tiles": "tiles"}.get(mode, "hevc")
            with Window(bench, "view", "--codec", asked) as window:
                window.playing(mode)
                if mode == "tiles":
                    tiles(window)
                window.do("quit")
                window.ends(0)
        # Who answers JPEG is asked once for something better, and JPEG stays if there is nothing.
        for mode, words, asked, size in (("nexus", (), [2, 5], 0), ("nexus", ("--max-dim", "0"), [2, 5], 0), ("nexus", ("--codec", "mjpeg"), [1], 1280),
                                         ("nexus", ("--max-dim", "960"), [2, 4], 960), ("nexus", ("--bitrate", "4000"), [2, 4], 1280), ("mjpeg", (), [2, 5, 2], 1280)):
            if not bench.recordings["av1"] and 4 in asked:
                continue
            helper.mode = mode
            while not helper.requests.empty():
                helper.requests.get()
            with Window(bench, "view", *words) as window:
                window.playing()
                time.sleep(.5)
                window.playing()
                bodies = list(helper.requests.queue)
                seen = [body[4] for n, body in enumerate(bodies) if not n or bodies[n - 1][4] != body[4]]
                assert seen == asked and struct.unpack("<H", bodies[-1][2:4])[0] == size, (mode, words, seen)
                window.do("quit")
                window.ends(0)
        # One that this computer cannot decode is replaced by JPEG in the same window.
        helper.mode = "broken"
        bench.recordings["broken"] = [bytes([2, 1, 0, 0, 0, 1]) + b"\x65nothing of a picture" * 9] * 40
        while not helper.requests.empty():
            helper.requests.get()
        with Window(bench, "view") as window:
            deadline = time.monotonic() + 10
            while helper.requests.get(timeout=10)[4] != 1:
                assert time.monotonic() < deadline, "never asked for JPEG"
            window.until(PLAYING)
        # Tiles with a chunk that is not theirs, or that change a picture that is not here, are not shown.
        start = bench.recordings["tiles"][0]
        for name, frame in (("translucent", start[:-1] + b"\xff"), ("keyless", bytes([5, 0, start[2] & ~1]) + start[3:])):
            bench.recordings["broken"] = [frame] * 40
            while not helper.requests.empty():
                helper.requests.get()
            with Window(bench, "view", "--codec", "tiles") as window:
                window.until(PLAYING)
                asked = [body[4] for body in list(helper.requests.queue)]
                assert asked[0] == 5 and asked[-1] == 1, (name, asked)


def failures(bench):
    """What the helper cannot do, and that Retry starts all of it again."""
    bench.start_helper()
    helper = bench.helper
    with bench.server(), Window(bench, "view") as window:
        window.until(PLAYING)
        for reason, name in (("enable Screen Recording for the desktop helper", "screen-recording"),
                             ("desktop is locked or on the secure desktop", "locked"),
                             ("no encoder for this codec and size; try --codec mjpeg", "encoder")):
            helper.mode = "error " + reason
            window.failed(reason, name)
            helper.mode = "h264"
            window.do("keydown", 40)  # Return
            window.playing()
        helper.mode = "die h264"
        window.failed("desktop helper disconnected", "helper-died")
        bench.stop_helper()
        window.retry()
        window.failed("desktop helper not running", "helper-absent", 14)
        bench.start_helper()
        helper = bench.helper
        window.retry()
        window.playing()

        # The same device takes its own place.
        with Window(bench, "view", scale="2") as second:
            second.until(PLAYING)
            window.failed("this device opened the screen again", "replaced")
            window.do("keydown", 41)  # Escape
            window.ends(125)
            assert second.state() == PLAYING
            helper.mode = "error enable Screen Recording for the desktop helper"
            second.failed("Screen Recording", "large-text")


def strangers(bench):
    """A computer without this one in its list, and one whose screen somebody else is viewing."""
    (bench.base / "nobody").touch(0o600)
    with bench.server(clients="nobody"), Window(bench, "view") as window:
        window.failed("does not allow this device", "not-allowed", 12)
    bench.start_helper()
    cli("trust", "add", bench.base / "clients", cli("keygen", bench.base / "other.key").stdout.decode().strip(), "other")
    with bench.server(), Window(bench, "view") as window:
        window.until(PLAYING)
        with Window(bench, "view", env=bench.client("other", endpoint(bench.port), "other.key")) as second:
            second.failed("already streaming", "busy")
            assert window.state() == PLAYING
            window.do("quit")
            window.ends(0)
            second.retry()
            second.until(PLAYING)


def control(bench):
    bench.start_helper()
    helper = bench.helper
    helper.refuse_control = True

    def event(*actions):
        body = helper.events.get(timeout=4)
        assert body[1] in actions, body
        return body

    with bench.server():
        with Window(bench, "control") as window:
            window.playing()
            # Without control the video goes on and says nothing, until control comes back.
            event(CONTROL)
            helper.refuse_control = False
            window.do("keydown", 4)
            assert window.state() == PLAYING
            event(CONTROL)
            assert window.focus, "the dummy driver gives no focus"
            time.sleep(0.2)
            # The window is 1152 by 648 and the video 640 by 360, so 1.8 to one.
            window.do("move", 576, 324)
            assert struct.unpack("<HH", event(MOVE)[10:14]) == (320, 180)
            window.do("press", 18, 36)
            assert struct.unpack("<HH", event(DOWN)[10:14]) == (10, 20)
            window.do("release", 18, 36)
            event(UP)
            window.do("keydown", 69)  # F12, an ordinary key now
            event(KEY_DOWN)
            window.do("keyup", 69)
            event(KEY_UP)
            window.do("blur")
            event(RELEASE)
            # A key that does not work there says so over the video, and ends nothing.
            helper.input_error = "key 'ñ' is not on the current keyboard layout"
            window.do("keydown", 4)
            event(KEY_DOWN)
            time.sleep(0.1)
            window.shot("notice")
            helper.input_error = "enable Accessibility for the desktop helper"
            window.do("keyup", 4)
            event(KEY_UP)
            time.sleep(0.1)
            window.shot("accessibility")
            helper.input_error = ""
            window.do("keydown", 5)
            event(KEY_DOWN)
            assert window.state() == PLAYING

        with Window(bench, "view") as window:
            window.until(PLAYING)
            while not helper.events.empty():
                helper.events.get()
            window.do("move", 100, 100)
            window.do("keydown", 4)
            try:
                raise AssertionError(helper.events.get(timeout=0.5))
            except Empty:
                pass


def relayed(bench):
    """Two computers that only the coordinator reaches, until they reach each other."""
    base = bench.base
    bench.start_helper()
    hub_key = cli("keygen", base / "hub.key").stdout.decode().strip()
    for name, key in (("server", bench.server_key), ("client", bench.client_key)):
        cli("trust", "add", base / "peers", key, name)
    hub, stale = port_for(), port_for()
    env = {**bench.clean, "ECO_HOME": str(base / "hub"), "ECO_RELAY_RATE": "256"}
    with background("relay", endpoint(hub), base / "hub.key", base / "peers", env=env) as process:
        assert b"listening" in process.stderr.readline()
        with Emulator(hub, "nat", ("symmetric",), rate=20, delay=10) as nats, \
                bench.server(ECO_RELAY=endpoint(nats.ports[1]), ECO_RELAY_PEER=hub_key):
            client = bench.client("relayed", endpoint(stale), ECO_RELAY=endpoint(nats.ports[0]), ECO_RELAY_PEER=hub_key)
            with Window(bench, "view", env=client) as window:
                window.failed("no direct path to that computer, and the coordinator does not carry its screen", "relayed", 14)
                nats.punch()
                deadline = time.monotonic() + 20
                while window.state() != PLAYING:
                    assert time.monotonic() < deadline, window.text()
                    if window.state() == FAILED:
                        window.press("retry")  # refused at once until then
                    time.sleep(0.3)
                window.playing()


def broken_install(bench):
    """Without the viewer library there is no window, only a message."""
    folder = bench.base
    result = subprocess.run([shutil.copy(BINARY, folder / "eco"), "desktop", "view"], env={**bench.clean, "ECO_HOME": str(folder)}, capture_output=True, timeout=5)
    assert result.returncode == 125 and b"cannot load" in result.stderr and b"eco-viewer" in result.stderr, result


def main():
    with tempfile.TemporaryDirectory(prefix="eco-view-", dir="/tmp") as directory, ExitStack() as stack:
        # The daemons that the viewers started.
        stack.callback(subprocess.run, ["pkill", "-f", f"{directory}/bin/eco client"], check=False)
        base = Path(directory)
        built = build(base)
        parts = (waiting, codecs, failures, strangers, control, relayed, broken_install)
        with ThreadPoolExecutor(len(parts)) as pool:
            for part, result in [(part, pool.submit(part, Bench(base / part.__name__, *built))) for part in parts]:
                result.result()
                print(part.__name__, "passed", flush=True)
    print("Viewer: waiting, every failure, retry, codecs, control and a relayed link passed")


if __name__ == "__main__":
    main()
