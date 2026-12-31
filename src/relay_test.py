#!/usr/bin/env python3
"""Exercise the coordinator and its introductions entirely on loopback."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, contextmanager
import os
from pathlib import Path
from select import select
import socket
import subprocess
import tempfile
from threading import Event, Thread
import time

from extended_test import endpoint, port_for, wait_ready
from path_emulator import Emulator
from shares_test import output, rejected, selection
from smoke import BINARY, background


@contextmanager
def filtered_nat(relay_port, disconnected=None):
    """Pass traffic with one server only, and none once `disconnected` is set."""
    relay = ("127.0.0.1", relay_port)
    stop, blocked = Event(), Event()
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
        sock.bind(("127.0.0.1", 0))
        def forward():
            peer = None
            while not stop.is_set():
                if not select([sock], [], [], 0.1)[0]:
                    continue
                packet, sender = sock.recvfrom(65535)
                # Only the local peer knows this port before it registers with the coordinator.
                if disconnected is not None and disconnected.is_set():
                    continue
                if peer is None:
                    peer = sender
                if sender == peer:
                    sock.sendto(packet, relay)
                elif sender == relay:
                    sock.sendto(packet, peer)
                else:
                    blocked.set()

        thread = Thread(target=forward)
        thread.start()
        try:
            yield endpoint(sock.getsockname()[1]), blocked
        finally:
            stop.set()
            thread.join()


@contextmanager
def listening(env, *args):
    with background(*args, env=env) as process:
        line = process.stderr.readline()
        assert b"listening" in line, (args[0], line)
        yield process


HOST = ("--host", "lab")


def route(env, expected, address):
    mode, remote, delay = output(env, *HOST, "route").strip().split("\t")
    assert (mode, remote) == (expected, address), (mode, remote, delay)
    assert delay.endswith(" us") and int(delay[:-3]) >= 0
    assert output(env, *HOST, "ping") == "pong\n"


def relayed(server, client, stale, hub_port, work):
    """Nothing gets through between two NATs until it does, and no longer: what the coordinator carries."""
    big, medium, small = os.urandom(4 << 20), os.urandom(512 << 10), os.urandom(200 << 10)
    (work / "big").write_bytes(big)
    (work / "medium").write_bytes(medium)
    (work / "small").write_bytes(small)
    with Emulator(hub_port, "nat", ("symmetric",), rate=20, delay=10) as nats, \
            server(endpoint(nats.ports[1])), client(stale, ECO_RELAY=endpoint(nats.ports[0])) as env:
        here = Path(env["ECO_HOME"])
        (here / "medium").write_bytes(medium)

        def mode():
            return output(env, *HOST, "route").split("\t")[:2]

        def until(expected):
            start = time.monotonic()
            while mode()[0] != expected:
                assert time.monotonic() - start < 12, mode()
                time.sleep(0.2)

        # Commands, terminals, jobs, files (including >256 KiB) and tunnels go, rate-limited.
        assert output(env, *HOST, "-c", "printf relayed") == "relayed"
        assert mode() == ["relay", endpoint(nats.ports[0])]
        output(env, *HOST, "get", "small", here / "small")
        assert (here / "small").read_bytes() == small
        output(env, *HOST, "put", here / "small", "small2")
        assert (work / "small2").read_bytes() == small
        output(env, *HOST, "get", "medium", here / "medium-copy")
        assert (here / "medium-copy").read_bytes() == medium
        output(env, *HOST, "put", here / "medium", "medium2")
        assert (work / "medium2").read_bytes() == medium

        # TCP tunnels also go over the rate-limited coordinator relay.
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as srv:
            srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            srv.bind(("127.0.0.1", 0))
            srv.listen(1)
            remote_port = srv.getsockname()[1]
            local_port = port_for()
            def echo_once():
                conn, _ = srv.accept()
                with conn:
                    conn.sendall(b"echo:" + conn.recv(64))
            t = Thread(target=echo_once, daemon=True)
            t.start()
            with subprocess.Popen([BINARY, *HOST, "forward", f"127.0.0.1:{local_port}", f"127.0.0.1:{remote_port}"],
                                  env=env, stderr=subprocess.PIPE) as fwd:
                try:
                    deadline = time.monotonic() + 8
                    reply = b""
                    while time.monotonic() < deadline:
                        try:
                            with socket.create_connection(("127.0.0.1", local_port), timeout=2) as sock:
                                sock.sendall(b"tunnel-ok")
                                reply = sock.recv(64)
                                break
                        except OSError:
                            time.sleep(0.1)
                    assert reply == b"echo:tunnel-ok", reply
                finally:
                    fwd.terminate()
                    fwd.wait(timeout=5)
            t.join(timeout=5)

        # Screen streaming and captures still require a direct path.
        for command in (("desktop", "stream"), ("desktop", "capture")):
            start = time.monotonic()
            error = rejected(env, *HOST, *command)
            assert b"the coordinator does not carry its screen" in error and time.monotonic() - start < 9, (command, error)
        assert nats.stats()["direct"] == 0

        # The relay is left as soon as there is another way, and then all of it goes directly.
        with subprocess.Popen([BINARY, *HOST, "-c", 'while read line; do echo "$line"; done'], env=env,
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE) as command:
            def echo(text):
                command.stdin.write(text + b"\n")
                command.stdin.flush()
                assert command.stdout.readline() == text + b"\n"
            echo(b"by the relay")
            nats.punch()
            until("udp")
            echo(b"direct")
            output(env, *HOST, "get", "big", here / "copy")
            assert (here / "copy").read_bytes() == big

            # The direct path closes in the middle of a transfer: it finishes over the relay cleanly.
            with subprocess.Popen([BINARY, *HOST, "get", "medium", here / "again"], env=env, stderr=subprocess.PIPE) as get:
                nats.block()
                _, err = get.communicate(timeout=20)
                assert get.returncode == 0, err
            assert (here / "again").read_bytes() == medium
            echo(b"by the relay again")
            command.stdin.close()
            assert command.wait(5) == 0
        assert mode()[0] == "relay"


def main():
    clean = {k: v for k, v in os.environ.items() if not k.startswith("ECO_")}
    with tempfile.TemporaryDirectory(prefix="eco-wan-", dir="/tmp") as tmp, \
            socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as unused:
        base = Path(tmp)
        work = base / "work"
        work.mkdir()
        unused.bind(("127.0.0.1", 0))
        stale = endpoint(unused.getsockname()[1])
        relay_port = port_for()
        relay = endpoint(relay_port)
        admin = dict(clean, ECO_HOME=str(base / "admin"), ECO_LAN="0")
        keys = {name: output(admin, "keygen", base / name).strip()
                for name in ("relay", "server", "client", "server_only", "relay_only")}
        for name in ("server", "client", "relay_only"):
            output(admin, "trust", "add", base / "peers", keys[name], name)
        for name in ("client", "server_only"):
            output(admin, "trust", "add", base / "clients", keys[name], name)
        settings = dict(admin, ECO_RELAY=relay, ECO_RELAY_PEER=keys["relay"])
        (base / "jobs").mkdir(mode=0o700)
        owner = dict(settings, ECO_HOME=str(base / "owner"), ECO_JOBS=str(base / "jobs"),
                     ECO_CONTROL_SOCKET=str(base / "control"))
        hub = ("relay", relay, base / "relay", base / "peers")
        usual = output(admin, "relay", "status")
        assert usual.startswith("mirai.net.ar\t"), usual
        # An explicit local client is independent of the coordinator used by on-demand clients.
        local = dict(admin, ECO_SOCKET=str(base / "local"))
        for local_env in (local, dict(local, ECO_RELAY="off"), dict(settings, ECO_SOCKET=local["ECO_SOCKET"])):
            assert f"socket\t{local['ECO_SOCKET']}\n" in output(local_env, "status")
        output(admin, "relay", "off")
        assert output(admin, "relay", "status") == "off\n"
        rejected(admin, "relay", "set", relay, "invalid")
        output(admin, "relay", "set", relay, keys["relay"])
        saved = f"{relay}\t{keys['relay']}\n"
        assert output(admin, "relay", "status") == saved
        assert oct((base / "admin/relay.conf").stat().st_mode & 0o777) == "0o600"
        rejected(admin, "relay", "set", "0.0.0.0:8443", keys["relay"])
        assert output(admin, "relay", "status") == saved
        output(admin, "relay", "clear")
        assert output(admin, "relay", "status") == usual
        assert output(dict(admin, ECO_RELAY="off"), "relay", "status") == "off\n"
        rejected(dict(admin, ECO_RELAY_ONLY="1"), "relay", "status")

        @contextmanager
        def server(env):
            address = endpoint(port_for())
            with listening(env, "serve", address, base / "server", base / "clients", work, "run"):
                yield address

        @contextmanager
        def client(address, identity="client", persist=False, **options):
            with tempfile.TemporaryDirectory(dir=base) as home:
                env = dict(settings, ECO_HOME=home)
                env.update(options)
                if persist:
                    output(env, "relay", "set", env.pop("ECO_RELAY"), env.pop("ECO_RELAY_PEER"))
                secret = base / identity
                output(env, "trust", "add", Path(home) / "servers", keys["server"], address)
                output(env, "host", "add", "lab", address, secret)
                saved = selection(env, *HOST)
                assert saved["peer"] == keys["server"] and saved["identity"] == keys[identity]
                path = Path(saved["socket"])
                with background("client", path, address, secret, saved["peer"],
                                env=dict(env, ECO_HOST="lab")) as process:
                    wait_ready(path, process)
                    yield env
                    assert process.poll() is None
                    assert selection(env, *HOST) == saved

        with listening(admin, *hub) as process, server(owner) as address:
            with client(stale) as env:
                discovered = output(env, *HOST, "route").split("\t")[1]
                assert discovered.startswith("127.0.0.1:") and discovered not in (address, stale)
                route(env, "udp", discovered)
                # A warm direct daemon must not override new routing or trust settings.
                direct = selection(env, *HOST)["socket"]
                for change in (dict(ECO_RELAY=address), dict(ECO_RELAY_PEER=keys["server_only"]),
                               dict(ECO_PORTMAP="1")):
                    assert selection({**env, **change}, *HOST)["socket"] != direct
            rejected(dict(settings, ECO_RELAY_ONLY="1"), "relay", "status")
            with client(address, persist=True) as env:
                route(env, "udp", address)
                assert output(env, *HOST, "-c", "printf direct") == "direct"

            def denied(options):
                with client(stale, **options) as env:
                    error = rejected(env, *HOST, "route")
                    assert b"cannot establish Noise session" in error, (options, error)
                    # The coordinator knows this one and the listener does not: it learns no more than of nobody.
                    if options.get("identity") == "relay_only":
                        assert b"at the coordinator it is not there or does not know this device" in error, error

            with ThreadPoolExecutor(max_workers=4) as pool:
                pairing = pool.submit(rejected, dict(settings, ECO_KEY=str(base / "client")),
                                      "pair", relay, "unpaired")
                list(pool.map(denied, [dict(ECO_RELAY_PEER=keys["server_only"]),
                                       dict(identity="server_only"), dict(identity="relay_only")]))
                assert b"no pairing reply" in pairing.result()
                assert output(owner, "control", "pending") == "none\n"
            assert process.poll() is None
            process.terminate()
            process.wait(timeout=4)
            # One device may hold eight connections and leaves room for the others.
            with ExitStack() as stack:
                for _ in range(8):
                    route(stack.enter_context(client(address)), "udp", address)
                with client(address) as env:
                    assert b"no authenticated direct path" in rejected(env, *HOST, "route")
                with client(address, "server_only") as env:
                    route(env, "udp", address)

        with listening(dict(admin, ECO_RELAY_RATE="256"), *hub):
            relayed(lambda address: server(dict(owner, ECO_RELAY=address)), client, stale, relay_port, work)

        with listening(dict(admin, ECO_RELAY_RATE="0"), *hub), filtered_nat(relay_port) as (left, inbound), \
                filtered_nat(relay_port) as (right, outbound), \
                server(dict(owner, ECO_RELAY=left)), client(stale, ECO_RELAY=right) as env:
            error = rejected(env, *HOST, "-c", "echo unexpected > marker")
            assert b"no authenticated direct path" in error, error
            assert inbound.is_set() and outbound.is_set(), "missing direct peer probes"
            assert not (work / "marker").exists()

        # A command whose path is cut goes on over the one the coordinator introduces.
        cut = Event()
        with listening(admin, *hub), server(owner) as address, \
                filtered_nat(int(address.split(":")[1]), cut) as (direct, _), client(direct) as env:
            route(env, "udp", direct)
            script = 'echo once >> marker; read answer; echo "$answer"; cat marker'
            with subprocess.Popen([BINARY, *HOST, "-c", script], env=env, stdin=subprocess.PIPE,
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
                wait_ready(work / "marker", proc)
                cut.set()
                out, err = proc.communicate(b"resumed\n", timeout=11)
                assert (proc.returncode, out, err) == (0, b"resumed\nonce\n", b""), (out, err)
            assert output(env, *HOST, "route").split("\t")[1] != direct
    print("Introductions, peer trust, blocked NAT, relay and recovery of a cut path passed")


if __name__ == "__main__":
    main()
