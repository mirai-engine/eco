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

from extended_test import endpoint, port_for, wait_ready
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
        assert output(admin, "relay", "status") == "off\n"
        rejected(admin, "relay", "set", relay, "invalid")
        output(admin, "relay", "set", relay, keys["relay"])
        saved = f"{relay}\t{keys['relay']}\n"
        assert output(admin, "relay", "status") == saved
        assert oct((base / "admin/relay.conf").stat().st_mode & 0o777) == "0o600"
        rejected(admin, "relay", "set", "0.0.0.0:8443", keys["relay"])
        assert output(admin, "relay", "status") == saved
        output(admin, "relay", "clear")
        assert output(admin, "relay", "status") == "off\n"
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
                    assert b"too many connections" in rejected(env, *HOST, "route")
                with client(address, "server_only") as env:
                    route(env, "udp", address)

        with listening(admin, *hub), filtered_nat(relay_port) as (left, inbound), \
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
    print("Introductions, peer trust, blocked NAT and recovery of a cut path passed")


if __name__ == "__main__":
    main()
