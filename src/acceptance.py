#!/usr/bin/env python3
"""What users need from Eco's transport, measured from outside over emulated network paths.

Runs any `eco` binary and never inspects a datagram. Prints one row per limit and exits with 1
when one is missed. `acceptance.py [--binary PATH] [--only REGEX]`. See acceptance.md."""
from argparse import ArgumentParser
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
import ctypes
import os
from pathlib import Path
import pty
import re
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time

if "--binary" in sys.argv:  # Before importing smoke, which reads it once.
    os.environ["ECO_BINARY"] = os.path.abspath(sys.argv[sys.argv.index("--binary") + 1])

from desktop_test import DesktopHelper, Queue, ThreadingUnixStreamServer, fixture
from extended_test import endpoint, port_for, set_size, wait_ready
from path_emulator import Emulator, check
from shares_test import wait_for
from smoke import BINARY, background, cli, read_exact

MB = 1_000_000
SHARE = 0.6  # Of the link rate, as file bytes over wall time.
PAYLOAD = os.urandom(50*MB)
HOME_LINK = dict(rate=20, delay=20)
rows, print_lock = [], threading.Lock()


def row(name, passed, measured, limit, noisy=False):
    with print_lock:
        rows.append((name, passed))
        print(f"{'ok  ' if passed else 'FAIL'} {name:34s} {measured:58s} {limit}{'  [busy machine]' if noisy else ''}",
              flush=True)


def usage(pid):
    """CPU milliseconds, memory in MiB and its peak. On macOS memory is the physical footprint."""
    if sys.platform == "darwin":
        lib, info, base = ctypes.CDLL("/usr/lib/libproc.dylib"), (ctypes.c_uint64*64)(), (ctypes.c_uint32*2)()
        assert lib.proc_pid_rusage(pid, 4, info) == 0, "process ended"
        ctypes.CDLL(None).mach_timebase_info(base)
        value = info[2:]  # After the 16-byte UUID.
        return (value[0]+value[1])*base[0]/base[1]/1e6, value[7]/2**20, value[28]/2**20
    fields = Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()
    status = dict(line.split(":", 1) for line in Path(f"/proc/{pid}/status").read_text().splitlines())
    return ((int(fields[11])+int(fields[12]))*1000/os.sysconf("SC_CLK_TCK"),
            int(status["VmRSS"].split()[0])/1024, int(status["VmHWM"].split()[0])/1024)


class World(ExitStack):
    """A server with its own home, keys and port, a path to it and any number of clients."""

    def __init__(self, server_env=(), **conditions):
        super().__init__()
        self.base = Path(self.enter_context(tempfile.TemporaryDirectory(prefix="eco-", dir="/tmp")))
        self.root, self.local = self.base/"root", self.base/"local"
        self.root.mkdir()
        self.local.mkdir()
        self.env = {k: v for k, v in os.environ.items() if not k.startswith("ECO_")}
        self.env.update(HOME=str(self.base), ECO_HOME=str(self.base/"home"), ECO_LAN="0")
        self.server_env = dict(self.env, ECO_JOBS="", **dict(server_env))
        self.server_key, self.client_key = self.key("server"), self.key("client")
        cli("trust", "add", self.base/"clients", self.client_key, "client", env=self.env)
        self.server_port = port_for()
        self.serve()
        self.path = self.enter_context(Emulator(self.server_port, **conditions))
        self.count = 0

    def key(self, name):
        return cli("keygen", self.base/name, env=self.env).stdout.decode().strip()

    def serve(self):
        self.server = self.enter_context(background("serve", endpoint(self.server_port), self.base/"server",
                                                    self.base/"clients", self.root, "run", env=self.server_env))
        line = self.server.stderr.readline()
        assert b"listening" in line, line

    def client(self, key="client", pin=None, port=None, **daemon_env):
        """Start a client daemon and return the environment that selects it."""
        self.count += 1
        path = self.base/f"s{self.count}"
        env = dict(self.env, ECO_SOCKET=str(path))
        process = self.enter_context(background("client", path, endpoint(port or self.path.port),
                                                self.base/key, pin or self.server_key,
                                                env=dict(env, **daemon_env)))
        wait_ready(path, process)
        self.daemon = process
        return env

    def noisy(self):
        self.path.stats()
        return self.path.late > 0.01*max(1, self.path.packets)


class Transfer:
    """put, get or read in its own directory, with its progress sampled from the partial file."""

    def __init__(self, world, env, command, size):
        world.count += 1
        self.payload, name = PAYLOAD[:size], f"t{world.count}"
        here, there = world.local/name, world.root/name
        here.mkdir()
        there.mkdir()
        source, self.target = (here, there/"file") if command == "put" else (there, here/"file")
        (source/"source").write_bytes(self.payload)
        remote = f"{name}/{'file' if command == 'put' else 'source'}"
        args = {"put": ("put", here/"source", remote), "get": ("get", remote, self.target), "read": ("read", remote)}
        self.output = open(self.target, "wb") if command == "read" else subprocess.DEVNULL
        self.samples, self.start = [(time.monotonic(), 0)], time.monotonic()
        self.process = subprocess.Popen([BINARY, *args[command]], env=env, stdout=self.output,
                                        stderr=subprocess.PIPE)
        self.thread = threading.Thread(target=self.sample)
        self.thread.start()

    def sample(self):
        while self.process.poll() is None:
            self.samples.append((time.monotonic(), self.size()))
            time.sleep(0.02)
        self.end = time.monotonic()
        self.error = self.process.stderr.read().decode().strip()
        self.samples.append((self.end, self.size()))

    def partial(self):
        return [p for p in self.target.parent.iterdir() if p != self.target]

    def size(self):
        """Bytes arrived so far. Eco removes the partial file of a stopped transfer."""
        try:
            return max(self.samples[-1][1], *(p.stat().st_size for p in self.target.parent.iterdir()), 0)
        except FileNotFoundError:  # Renamed between the two calls.
            return self.samples[-1][1]

    def finish(self, timeout):
        """Wait, then stop it. True when it ended by itself with the whole file."""
        self.thread.join(timeout)
        ended = not self.thread.is_alive()
        if not ended:
            self.process.kill()
            self.thread.join()
        self.process.stderr.close()
        if self.output is not subprocess.DEVNULL:
            self.output.close()
        return ended and self.process.returncode == 0 and self.target.read_bytes() == self.payload

    def rate(self, since=0, until=float("inf")):
        window = [s for s in self.samples if self.start+since <= s[0] <= self.start+until]
        return (window[-1][1]-window[0][1])*8/MB/max(0.001, window[-1][0]-window[0][0])

    def stall(self, since=0, until=float("inf")):
        """The longest time without progress."""
        longest, moved, size = 0, None, None
        for at, value in self.samples:
            if at < self.start+since or at > self.start+until:
                continue
            if value != size:
                moved, size = at, value
            longest = max(longest, at-moved)
        return longest


def emulator():
    for name, measured, passed in check():
        row(f"emulator: {name}", passed, measured, "accurate")


def bulk(rate, rtt, loss, size):
    def test():
        with World(rate=rate if rtt else 0, delay=rtt/2, loss=loss) as world:
            env = world.client()
            cli("ping", env=env)
            for command in ("put", "get"):
                transfer = Transfer(world, env, command, size)
                cpu = usage(world.server.pid)[0]
                whole = transfer.finish(1.5*size*8/MB/rate/SHARE)
                cpu = (usage(world.server.pid)[0]-cpu)/10/(transfer.end-transfer.start)
                name = f"{command} {rate} Mbit/s {rtt} ms {loss}% loss" if rtt else f"{command} with no conditions"
                row(name, whole and transfer.rate() >= SHARE*rate,
                    f"{transfer.rate():.1f} Mbit/s, {'verified' if whole else 'stopped early'}, server CPU {cpu:.0f}%",
                    f">= {SHARE*rate:.0f} Mbit/s, whole file", world.noisy())
    return test


def echo(command):
    def test():
        with World(**HOME_LINK) as world:
            env = world.client()
            master, slave = pty.openpty()
            set_size(slave, 24, 80)
            terminal = subprocess.Popen([BINARY, "tty", "--sh", "--", "stty raw -echo; printf ready; exec cat"],
                                        env=env, stdin=slave, stdout=subprocess.PIPE)
            try:
                assert terminal.stdout.read(5) == b"ready"
                transfer = Transfer(world, env, command, 50*MB) if command else None
                time.sleep(1.5 if command else 0)
                delays = []
                for i in range(50):
                    start = time.monotonic()
                    os.write(master, b"%c" % (97+i % 26))
                    assert terminal.stdout.read(1)[0] == 97+i % 26
                    delays.append((time.monotonic()-start)*1000)
                    time.sleep(0.05)
                load = ""
                if command:
                    assert transfer.process.poll() is None, "transfer ended"
                    load = f", bulk {transfer.rate(1.5):.1f} Mbit/s"
                    transfer.finish(0)
            finally:
                terminal.kill()
                terminal.communicate()
                os.close(master)
                os.close(slave)
            mean, worst, rtt = sum(delays)/len(delays), max(delays), 2*HOME_LINK["delay"]
            row(f"keystroke echo during {command}" if command else "keystroke echo alone", mean < rtt+30 and worst < rtt+100,
                f"mean {mean:.0f} ms, worst {worst:.0f} ms{load}", f"mean < {rtt+30} ms, worst < {rtt+100} ms", world.noisy())
    return test


def fairness(clients, each):
    def test():
        with World(rate=100, delay=20) as world:
            envs = [world.client() for _ in range(clients)]
            for env in envs:
                cli("ping", env=env)
            transfers = [Transfer(world, env, "read", 50*MB) for env in envs for _ in range(each)]
            time.sleep(6)
            for transfer in transfers:
                transfer.finish(0)
            rates = [t.rate(1, 6) for t in transfers]
            stall = max(t.stall(0.5, 6) for t in transfers)
            intact = all(PAYLOAD.startswith(t.target.read_bytes()) for t in transfers)
            what = f"{clients*each} transfers, {clients} client{'s'*(clients > 1)}"
            mean = sum(rates)/len(rates)
            row(f"{what}: fair", intact and min(rates) >= mean/2 and stall <= 1,
                f"slowest {min(rates)/mean if mean else 0:.0%} of the mean, longest stall {stall:.1f} s",
                ">= 50%, stall <= 1 s", world.noisy())
            row(f"{what}: total", sum(rates) >= 100*SHARE, f"{sum(rates):.1f} Mbit/s", ">= 60 Mbit/s", world.noisy())
    return test


def interrupted(command, outage):
    """Change the client's address, or lose every packet for 10 seconds, in mid-transfer."""
    def test():
        with World(**HOME_LINK) as world:
            env = world.client()
            cli("ping", env=env)
            transfer = Transfer(world, env, command, 12*MB)
            time.sleep(2)
            assert transfer.process.poll() is None, transfer.error
            at = time.monotonic()-transfer.start
            if outage:
                world.path.set(drop=True)
                time.sleep(10)
                world.path.set(drop=False)
            else:
                world.path.rebind()
            whole = transfer.finish(25)
            stall, allowed = transfer.stall(at)-outage, 3 if outage else 2
            result = "verified" if whole else transfer.error or f"stopped at {transfer.samples[-1][1]/MB:.1f} MB"
            row(f"{command}, {'10 s outage' if outage else 'address change'}", whole and stall <= allowed,
                f"resumed after {max(0, stall):.2f} s, {result}", f"<= {allowed} s, whole file", world.noisy())
    return test


def half_close():
    data = PAYLOAD[:MB]
    with World(**HOME_LINK, loss=1) as world, socket.create_server(("127.0.0.1", 0)) as target:
        env, target_port = world.client(), target.getsockname()[1]
        start = time.monotonic()

        def far_end():
            for first in (True, False):  # First the client closes its direction, then the target does.
                conn, _ = target.accept()
                with conn:
                    conn.settimeout(20)
                    if not first:
                        conn.sendall(b"hello")
                        conn.shutdown(socket.SHUT_WR)
                    received = b"".join(iter(lambda: conn.recv(65536), b""))
                    if first:
                        conn.sendall(received[::-1])
                    results.append(received == data)
        results, worker = [], threading.Thread(target=far_end, daemon=True)
        worker.start()
        local = port_for(socket.SOCK_STREAM)
        with background("forward", endpoint(local), endpoint(target_port), env=env) as tunnel:
            assert b"forwarding" in tunnel.stderr.readline()
            for first in (True, False):
                with socket.create_connection(("127.0.0.1", local), timeout=20) as near:
                    if not first:
                        assert read_exact(near, 5) == b"hello" and near.recv(1) == b""
                    near.sendall(data)
                    near.shutdown(socket.SHUT_WR)
                    if first:
                        assert read_exact(near, len(data)) == data[::-1] and near.recv(1) == b""
                    else:
                        worker.join(20)
        piped = cli("run", "--stdin", "--", "/bin/cat", data=data, env=env, timeout=30).stdout == data
        row("half-close both ways, 1% loss", results == [True, True] and piped,
            f"3 x 1 MB intact in {time.monotonic()-start:.1f} s" if results == [True, True] and piped else f"{results}, stdin {piped}",
            "intact", world.noisy())


def cancel(command):
    def test():
        with World(**HOME_LINK) as world:
            env = world.client()
            cli("ping", env=env)
            transfer = Transfer(world, env, command, 50*MB)
            time.sleep(2)
            start = time.monotonic()
            transfer.process.send_signal(signal.SIGINT)
            transfer.finish(5)
            took = transfer.end-start
            time.sleep(max(0, start+1-time.monotonic()))
            world.path.stats()
            time.sleep(1)
            traffic = world.path.stats()
            after = sum(traffic[way]["bytes"] for way in ("up", "down"))/1000
            wait_for(lambda: not transfer.partial() or None, 3)
            alive = cli("ping", env=env).stdout == b"pong\n"
            row(f"cancel {command}", took <= 1 and after < 20 and alive and not transfer.target.exists(),
                f"ended in {took:.1f} s, then {after:.0f} kB/s, no partial file", "<= 1 s, < 20 kB/s, session usable", world.noisy())
    return test


def server_restart():
    with World(**HOME_LINK) as world:
        env = world.client()
        cli("ping", env=env)
        transfer = Transfer(world, env, "get", 50*MB)
        time.sleep(1.5)
        world.server.kill()
        world.server.wait()
        world.serve()
        start = time.monotonic()

        def usable():
            while time.monotonic()-start < 20:
                try:
                    if cli("run", "--", "/bin/echo", "back", env=env, timeout=20, check=False).stdout == b"back\n":
                        return time.monotonic()-start
                except subprocess.TimeoutExpired:
                    break
                time.sleep(0.2)
            return None
        back = usable()
        transfer.thread.join(max(0, start+20-time.monotonic()))
        failed = transfer.end-start if not transfer.thread.is_alive() else None
        transfer.finish(0)
        row("server crash: transfer fails", failed is not None and failed <= 15 and bool(transfer.error),
            f"after {failed:.1f} s: {transfer.error}" if failed else "still waiting after 20 s", "error within 15 s")
        row("server crash: next command works", back is not None and back <= 5,
            f"after {back:.1f} s" if back else "not within 20 s", "within 5 s")


def rejected_keys():
    with World(**HOME_LINK) as world:
        def refused(env):
            start = time.monotonic()
            result = cli("run", "--sh", "--", "touch executed", env=env, check=False, timeout=30)
            message = result.stderr.decode().strip()
            passed = result.returncode and message and time.monotonic()-start <= 10 and not (world.root/"executed").exists()
            return bool(passed), f"{time.monotonic()-start:.1f} s: {message}"
        row("wrong pinned server key", *refused(world.client(pin=world.key("other"))), "refused with an error, <= 10 s")
        env = world.client()
        cli("ping", env=env)
        transfer = Transfer(world, env, "get", 50*MB)
        time.sleep(1.5)
        start = time.monotonic()
        cli("trust", "revoke", world.base/"clients", world.client_key, env=world.env)
        transfer.thread.join(20)
        ended = not transfer.thread.is_alive()
        transfer.finish(0)
        took = transfer.end-start
        row("revoked key: live transfer", ended and took <= 5 and bool(transfer.error),
            f"{took:.1f} s: {transfer.error}", "ends with an error, <= 5 s")
        row("revoked key: new session", *refused(world.client()), "refused with an error, <= 10 s")


def hostile_path():
    with World(**HOME_LINK, loss=1, reorder=2, duplicate=5, corrupt=2) as world:
        once = world.root/"once"

        def exchange():
            for command in ("put", "get"):
                transfer = Transfer(world, env, command, MB)
                assert transfer.finish(30), (command, transfer.error)
        world.path.record()
        env = world.client()
        cli("run", "--sh", "--", "printf x >> once", env=env)
        exchange()
        world.path.replay()  # Into the live session, also from an unknown address.
        time.sleep(1)
        exchange()
        world.path.record()
        cli("run", "--sh", "--", "printf y >> once", env=env)
        world.daemon.terminate()
        world.daemon.wait()
        time.sleep(1)
        world.path.replay()  # After the session has ended.
        time.sleep(1)
        env = world.client()
        exchange()
        row("corrupted and replayed packets", once.read_text() == "xy" and world.server.poll() is None,
            f"6 files intact, commands ran: {once.read_text()}", "intact, each command once", world.noisy())


def nat(symmetric):
    def test():
        with World() as world, socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as unused:
            unused.bind(("127.0.0.1", 0))
            hub = coordinator(world)
            nats = world.enter_context(Emulator(hub, "nat", (symmetric or "",), **HOME_LINK))
            world.server.terminate()
            world.server.wait()
            world.server_env.update(ECO_RELAY=endpoint(nats.ports[1]), ECO_RELAY_PEER=world.hub_key)
            world.serve()
            env = world.client(port=unused.getsockname()[1], ECO_RELAY=endpoint(nats.ports[0]), ECO_RELAY_PEER=world.hub_key)
            start = time.monotonic()
            result = cli("run", "--sh", "--", "printf ran | tee executed", env=env, check=False, timeout=30)
            took, message = time.monotonic()-start, result.stderr.decode().strip()
            if symmetric:
                whole = result.stdout == b"ran" and (world.root/"executed").read_bytes() == b"ran"
                row("two symmetric NATs, relayed", whole and took <= 6, f"{took:.1f} s {message}", "a command, <= 6 s")
                transfer = Transfer(world, env, "get", 4*MB)
                whole = transfer.finish(20)
                row("two symmetric NATs, large file", not whole and "no direct path" in transfer.error, transfer.error, "clear error")
                return
            assert result.stdout == b"ran", message
            transfer = Transfer(world, env, "put", 4*MB)
            whole, stats = transfer.finish(20), nats.stats()
            row("two NATs, hole punched", whole and took <= 5 and stats["up"]["bytes"] >= 4*MB,
                f"first command {took:.1f} s, 4 MB {'verified' if whole else transfer.error} directly", "<= 5 s, whole file")
    return test


def coordinator(world):
    world.hub_key, port = world.key("hub"), port_for()
    for key in (world.server_key, world.client_key):
        cli("trust", "add", world.base/"peers", key, key[:8], env=world.env)
    world.hub = world.enter_context(background("relay", endpoint(port), world.base/"hub", world.base/"peers",
                                               env=dict(world.env, ECO_HOME=str(world.base/"hub-home"))))
    assert b"listening" in world.hub.stderr.readline()
    return port


def idle():
    with World() as world:
        counter = world.enter_context(Emulator(coordinator(world)))
        world.server.terminate()
        world.server.wait()
        world.server_env.update(ECO_RELAY=endpoint(counter.port), ECO_RELAY_PEER=world.hub_key)
        world.serve()
        env = world.client()
        cli("ping", env=env)
        time.sleep(2)
        processes = {"server": world.server.pid, "client": world.daemon.pid, "coordinator": world.hub.pid}
        before = {name: usage(pid) for name, pid in processes.items()}
        for command in ("put", "get"):
            transfer = Transfer(world, env, command, 50*MB)
            assert transfer.finish(60), transfer.error
        time.sleep(2)
        after = {name: usage(pid) for name, pid in processes.items()}
        world.path.stats(), counter.stats()
        time.sleep(60)
        end = {name: usage(pid) for name, pid in processes.items()}
        for name, path in (("session", world.path), ("coordinator", counter)):
            stats = path.stats()
            packets = stats["up"]["packets"]+stats["down"]["packets"]
            row(f"idle {name}: packets", packets <= 10, f"{packets} per minute", "<= 10 per minute")
        for name in processes:
            cpu = end[name][0]-after[name][0]
            row(f"idle {name}: CPU", cpu <= 60, f"{cpu:.0f} ms per minute", "<= 60 ms per minute")
            row(f"memory: {name}", before[name][1] <= 8 and after[name][1] <= 16,
                f"idle {before[name][1]:.1f} MiB, after 100 MB {after[name][1]:.1f}, peak {after[name][2]:.1f}",
                "idle <= 8 MiB, after <= 16 MiB")


def silent_command():
    with World(**HOME_LINK) as world:
        result = cli("run", "--timeout-ms", "70000", "--sh", "--", "sleep 50; printf finished",
                     env=world.client(), timeout=65, check=False)
        row("command silent for 50 s", result.stdout == b"finished", (result.stdout+result.stderr).decode().strip(), "finishes")


def lost_path():
    with World(**HOME_LINK) as world:
        with subprocess.Popen([BINARY, "run", "--stdin", "--sh", "--", "echo $$; exec cat"], env=world.client(),
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as command:
            pid = int(command.stdout.readline())
            world.path.set(drop=True)
            start = time.monotonic()
            try:
                command.wait(60)
            except subprocess.TimeoutExpired:
                command.kill()
            took, message = time.monotonic()-start, command.stderr.read().decode().strip()

        def gone():
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                return True
        try:
            ended = wait_for(gone, max(1, start+60-time.monotonic()))
        except AssertionError:
            ended = False
        row("path lost for good", command.returncode > 0 and bool(message) and ended,
            f"{took:.0f} s: {message}; remote process {'ended' if ended else 'left running'}", "both ends stop, <= 60 s")


def small_packets():
    with World(**HOME_LINK, mtu=1280) as world:
        env = world.client()
        whole = [Transfer(world, env, command, MB).finish(20) for command in ("put", "get")]
        row("path MTU of 1,280 bytes", all(whole), f"put {whole[0]}, get {whole[1]}", "whole files", world.noisy())


def screen():
    with ExitStack() as stack, tempfile.TemporaryDirectory(prefix="eco-", dir="/tmp") as tmp:
        helper = stack.enter_context(ThreadingUnixStreamServer(f"{tmp}/helper", DesktopHelper))
        helper.requests, helper.mode, helper.frames = Queue(), "", 0
        threading.Thread(target=helper.serve_forever, daemon=True).start()
        stack.callback(helper.shutdown)
        world = stack.enter_context(World({"ECO_DESKTOP_SOCKET": helper.server_address}, **HOME_LINK, loss=1))
        with subprocess.Popen([BINARY, "desktop", "stream", "10"], env=world.client(), stdout=subprocess.PIPE) as video:
            data, times = b"", []
            while not times or time.monotonic()-times[0] < 5:
                chunk = os.read(video.stdout.fileno(), 65536)
                assert chunk, "stream ended"
                data += chunk
                times += [time.monotonic()]*(data.count(b"\xff\xd9")-len(times))
            video.kill()
        images = [image+b"\xff\xd9" for image in data.split(b"\xff\xd9")[:-1]]
        intact = all(image == fixture(image[2]) for image in images)
        fps, gap = len(images)/5, max(b-a for a, b in zip(times, times[1:]))
        row("screen at 10 fps, 1% loss", intact and fps >= 9 and gap <= 0.3,
            f"{fps:.1f} fps, longest gap {gap*1000:.0f} ms", ">= 9 fps, gap <= 300 ms, frames intact", world.noisy())


def existing(script, *args):
    def test():
        with tempfile.TemporaryDirectory(prefix="eco-", dir="/tmp") as home:
            env = {k: v for k, v in os.environ.items() if not k.startswith("ECO_") or k == "ECO_BINARY"}
            result = subprocess.run([sys.executable, "-B", Path(__file__).with_name(script), *args],
                                    env=dict(env, HOME=home), capture_output=True, text=True, timeout=180)
        error = "" if not result.returncode else (result.stderr.strip().splitlines() or ["failed"])[-1]
        row(f"existing {script}", not result.returncode, error or "passed", "passes")
    return test


# Full-rate and latency measurements run alone. The rest wait most of the time and run together.
ALONE = [emulator, bulk(100, 0, 0, 50*MB), bulk(100, 40, 0, 50*MB), bulk(100, 40, 1, 50*MB), bulk(100, 120, 2, 50*MB),
         bulk(20, 40, 0, 12*MB), echo(None), echo("put"), echo("get"), fairness(1, 4), fairness(2, 1)]
TOGETHER = [idle, silent_command, lost_path, *[interrupted(c, o) for o in (0, 10) for c in ("put", "get")],
            half_close, cancel("put"), cancel("get"), server_restart, rejected_keys, hostile_path, nat(False), nat(True),
            small_packets, screen, existing("smoke.py"), existing("relay_test.py"), existing("shares_test.py"),
            existing("pty_job_test.py"), existing("shell_test.py"), existing("tools_test.py"),
            existing("extended_test.py")]


def main():
    args = ArgumentParser(description=__doc__)
    args.add_argument("--binary", help="the eco executable (default: bin/eco of this checkout)")
    args.add_argument("--only", default="", help="run the tests whose name matches this expression, e.g. 'bulk|echo'")
    args = args.parse_args()

    def run(test):
        name = " ".join([test.__qualname__.split(".")[0], *(str(c.cell_contents) for c in test.__closure__ or ())])
        if not re.search(args.only, name):
            return
        try:
            test()
        except Exception as error:
            row(name, False, f"{type(error).__name__}: {error}"[:160], "completes")

    # Stopping the suite stops everything it started.
    def stop(number, _):
        signal.signal(signal.SIGTERM, signal.SIG_DFL)
        print("interrupted" if number == signal.SIGTERM else "stopped after 10 minutes", flush=True)
        os.killpg(0, signal.SIGTERM)
    if os.getpgrp() != os.getpid():
        os.setpgid(0, 0)
    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGALRM, stop)
    signal.alarm(600)

    start = time.monotonic()
    print(f"{BINARY}, load {os.getloadavg()[0]:.1f}", flush=True)
    for test in ALONE:
        run(test)
    with ThreadPoolExecutor(6) as pool:
        list(pool.map(run, TOGETHER))
    failed = sum(not passed for _, passed in rows)
    print(f"{len(rows)-failed} passed, {failed} failed in {time.monotonic()-start:.0f} s, load {os.getloadavg()[0]:.1f}")
    return bool(failed)


if __name__ == "__main__":
    sys.exit(main())
