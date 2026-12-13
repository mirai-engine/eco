#!/usr/bin/env python3
"""Measure warm eco tty traffic on POSIX loopback after building with src/build.sh.

Run python3 -B src/terminal_bench.py. Each synthetic sample includes a one-byte
start key and excludes the identical initial screen. UDP counts include Eco
control traffic and acknowledgments, excluding IP and UDP headers. Occupied
time bins count stdout activity, not display refreshes or application frames.
"""
from contextlib import contextmanager
import os
from pathlib import Path
import pty
import re
import select
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import tty

from extended_test import endpoint, port_for, set_size, wait_ready
from smoke import BINARY, background, cli

ROWS, COLS = 40, 120
SECONDS, FPS, KEYS_PER_SECOND = 3, 60, 10
KEYS = bytes(97 + i % 26 for i in range(SECONDS * KEYS_PER_SECOND))
READY = b"READY"


def frame(number, full):
    # Same screen and final cursor in both modes. Only the last eight cells can change.
    counter = b"%08d" % number
    if not full:
        return b"\033[%d;%dH" % (ROWS, COLS - 7) + counter
    rows = [b"\033[%d;1H" % row + (b"READY row %02d " % row).ljust(COLS, b".")
            for row in range(1, ROWS + 1)]
    return b"".join(rows)[:-8] + counter


def emit(full):
    tty.setraw(0)
    assert os.get_terminal_size() == (COLS, ROWS)
    sys.stdout.buffer.write(frame(0, True))
    sys.stdout.buffer.flush()
    os.read(0, 1)
    start = time.monotonic()
    for n in range(SECONDS * FPS):
        time.sleep(max(0, start + n / FPS - time.monotonic()))
        sys.stdout.buffer.write(frame(n + 1, full))
        sys.stdout.buffer.flush()
    os.read(0, 1)


class Relay:
    """Forward this benchmark's encrypted UDP datagrams unchanged while draining CLI stdout."""

    def __init__(self, sock, port):
        self.sock = sock
        self.server = ("127.0.0.1", port)
        self.client = None

    def forward(self):
        data, address = self.sock.recvfrom(65535)
        if address == self.server:
            self.sock.sendto(data, self.client)
            return len(data), 0
        self.client = address
        self.sock.sendto(data, self.server)
        return 0, len(data)

    def sample(self, seconds, keys=b"", closing=False):
        output = bytearray()
        down = up = packets = sent = 0
        active = set()
        start = time.monotonic()
        while (elapsed := time.monotonic() - start) < seconds:
            timeout = seconds - elapsed
            if sent < len(keys):
                timeout = sent / KEYS_PER_SECOND - elapsed
                if timeout <= 0:
                    os.write(self.master, keys[sent:sent + 1])
                    sent += 1
                    continue
            ready, _, _ = select.select([self.sock, self.process.stdout], [], [], timeout)
            if self.sock in ready:
                received, transmitted = self.forward()
                down += received
                up += transmitted
                packets += 1
            if self.process.stdout in ready:
                data = os.read(self.process.stdout.fileno(), 65536)
                if not data:
                    assert self.process.wait(timeout=3) == 0 and closing, output[-256:]
                    return
                active.add(int((time.monotonic() - start) * FPS))
                output.extend(data)
        assert not closing, "eco tty did not exit"
        return bytes(output), down, up, packets, len(active)

    def measure(self, label, keys=b""):
        output, down, up, packets, active = self.sample(SECONDS, keys)
        clears = len(re.findall(rb"\033\[(?:2)?J", output))
        positions = len(re.findall(rb"\033\[[0-9;]*[Hf]", output))
        print(f"{label:16} {len(output):9} {down:9} {up:8} {packets:7} "
              f"{active:6} {positions:6} {clears:6}", flush=True)
        return output

    @contextmanager
    def terminal(self, env, *command):
        self.master, slave = pty.openpty()
        try:
            set_size(slave, ROWS, COLS)
            with subprocess.Popen([BINARY, "tty", "--", *command], env=env,
                                  stdin=slave, stdout=subprocess.PIPE) as self.process:
                try:
                    startup, *_ = self.sample(1)
                    assert READY in startup, startup[-256:]
                    yield
                    self.sample(5, closing=True)
                finally:
                    if self.process.poll() is None:
                        self.process.kill()
        finally:
            os.close(slave)
            os.close(self.master)


def run(relay, env, root):
    print(f"{COLS}x{ROWS}, {SECONDS}s per sample, {FPS} fps or {KEYS_PER_SECOND} keys/s")
    print("UDP payload bytes down/up, total packets, active stdout bins (1/60s), "
          "cursor positions (H/f), erase display (J or 2J)")
    print("workload          stdout_B    down_B     up_B packets   bins    pos  erase")
    for mode in ("full", "incremental"):
        with relay.terminal(env, sys.executable, "-B", Path(__file__).resolve(), "--emit", mode):
            os.write(relay.master, b"g")
            out = relay.measure(mode)
            assert out == b"".join(frame(i, mode == "full") for i in range(1, SECONDS * FPS + 1))
            os.write(relay.master, b"q")

    editor = shutil.which("nvim") or shutil.which("vim")
    if not editor:
        print("Skipping TUI samples (requires nvim or vim)")
        return
    print(subprocess.check_output([editor, "--version"], env=env, text=True).splitlines()[0])
    with relay.terminal(env, editor, "-u", "NONE", "-i", "NONE", "-n",
                        "-c", "call setline(1, 'READY')", "-c", "startinsert!"):
        relay.measure("editor idle")
        relay.measure("editor typing", KEYS)
        os.write(relay.master, b"\033:wq! result\r")
    assert (root / "result").read_bytes().rstrip() == READY + KEYS


def main():
    with tempfile.TemporaryDirectory(prefix="eco-", dir="/tmp") as directory:
        base = Path(directory)
        root = base / "root"
        root.mkdir()
        path, clients = base / "s", base / "clients"
        server, client = base / "server", base / "client"
        env = dict(PATH=os.environ["PATH"], HOME=directory, TMPDIR=directory, TERM="xterm-256color",
                   ECO_HOME=str(base / "home"), ECO_SOCKET=str(path))
        server_key = cli("keygen", server, env=env).stdout.decode().strip()
        client_key = cli("keygen", client, env=env).stdout.decode().strip()
        cli("trust", "add", clients, client_key, "bench", env=env)
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
            sock.bind(("127.0.0.1", 0))
            port = port_for()
            proxy = endpoint(sock.getsockname()[1])
            command = ("serve", endpoint(port), server, clients, root, "run")
            with background(*command, env=env) as daemon:
                assert b"listening" in daemon.stderr.readline()
                with background("client", path, proxy, client, server_key, env=env) as local:
                    wait_ready(path, local)
                    run(Relay(sock, port), env, root)


if __name__ == "__main__":
    if sys.argv[1:2] == ["--emit"]:
        emit(sys.argv[2] == "full")
    else:
        main()
