#!/usr/bin/env python3
"""Exercise rendezvous and authenticated relay fallback entirely on loopback."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
import os
from pathlib import Path
from select import select
import socket
import subprocess
import sys
import tempfile
from threading import Event, Thread
from time import monotonic

from extended_test import endpoint, port_for, wait_ready
from shares_test import output, rejected, selection
from smoke import BINARY, background, cli
from tools_test import call, tools


@contextmanager
def filtered_nat(relay_port, one_way=None, disconnected=None, restore=None, needs_send=None):
    """Allow relay traffic and optionally forward direct traffic in one direction."""
    relay = ("127.0.0.1", relay_port)
    stop, blocked = Event(), Event()
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
        sock.bind(("127.0.0.1", 0))
        def forward():
            peer = remote = None
            while not stop.is_set():
                readers = [sock]
                if restore is not None and restore.is_set() and remote:
                    readers.append(one_way)
                ready, _, _ = select(readers, [], [], 0.1)
                if one_way in ready:
                    reply, source = one_way.recvfrom(65535)
                    if source == peer:
                        sock.sendto(reply, remote)
                if sock not in ready:
                    continue
                packet, sender = sock.recvfrom(65535)
                # Only the local peer knows this port before it registers with the relay.
                if disconnected is not None and disconnected.is_set():
                    continue
                if peer is None:
                    peer = sender
                if sender == peer:
                    if needs_send is not None:
                        needs_send.clear()
                    sock.sendto(packet, relay)
                elif sender == relay:
                    if needs_send is not None and needs_send.is_set():
                        blocked.set()
                    else:
                        sock.sendto(packet, peer)
                elif one_way is not None:
                    # The server sees a direct Hello, but its Welcome is lost until restoration.
                    remote = sender
                    one_way.sendto(packet, peer)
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
    forwarding = "--terminal-relay" in sys.argv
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
            if not forwarding:
                rejected(dict(settings, ECO_RELAY_ONLY="1"), "relay", "status")
                with client(address, persist=True) as env:
                    route(env, "udp", address)
                    assert output(env, *HOST, "-c", "printf direct") == "direct"
            else:
                with client(address, persist=True, ECO_RELAY_ONLY="1", ECO_BULK_TCP="1") as env:
                    route(env, "relay", relay)
                    assert output(env, *HOST, "-c", "printf relay") == "relay"
                    assert output(env, *HOST, "-c", "printf long #" + "a" * 3000) == "long"
                    job = output(env, *HOST, "start", "--tty", "--sh", "--",
                                 'test -t 0 && read line && echo "echo:$line"').strip()
                    output(env, *HOST, "send", job, "terminal", "--enter")
                    output(env, *HOST, "wait", job)
                    assert "echo:terminal" in output(env, *HOST, "attach", job)
                    (work / "forced").write_bytes(b"relay")
                    for args in [("stat", "forced"), ("list", "."), ("get", "forced", base / "download"),
                                 ("desktop", "info"), ("desktop", "capture"), ("desktop", "key", "a"),
                                 ("desktop", "clipboard", "get"), ("desktop", "type", "a" * 3000)]:
                        error = rejected(env, *HOST, *args)
                        assert b"direct connection" in error, (args[0], error)
                    with tools(env) as agent:
                        for name, args in [("read", dict(path="forced")), ("screenshot", {}),
                                           ("write", dict(path="agent", text="blocked"))]:
                            error = call(agent, name, error=True, **args)[0]["text"]
                            assert "direct connection" in error, (name, error)
                    assert not (work / "agent").exists()
                    route(env, "relay", relay)

            def denied(options):
                with client(stale, **options) as env:
                    error = rejected(env, *HOST, "route")
                    assert b"cannot establish Noise session" in error, (options, error)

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
            with client(address) as env:
                route(env, "udp", address)

        with listening(admin, *hub), filtered_nat(relay_port) as (left, inbound), \
                filtered_nat(relay_port) as (right, outbound), \
                server(dict(owner, ECO_RELAY=left)), client(stale, ECO_RELAY=right) as env:
            if not forwarding:
                error = rejected(env, *HOST, "-c", "echo unexpected > marker")
                assert b"no authenticated direct path" in error, error
                assert inbound.is_set() and outbound.is_set(), "missing direct peer probes"
                assert not (work / "marker").exists()
                print("Direct rendezvous, peer trust, blocked NAT and no relay fallback passed")
                return
            route(env, "relay", right)
            assert inbound.is_set() and outbound.is_set(), "missing direct peer probes"
            source, target = base / "source", base / "target"
            content = os.urandom(256 * 1024)
            source.write_bytes(content)
            assert b"direct connection" in rejected(env, *HOST, "put", source, "upload")
            assert not (work / "upload").exists()
            route(env, "relay", right)

        # A direct exchange can leave the listener unable to receive relay invitations
        # until it sends to the coordinator again. Recover within one connection attempt.
        needs_send = Event()
        with listening(admin, *hub), \
                filtered_nat(relay_port, needs_send=needs_send) as (left, dropped), \
                server(dict(owner, ECO_RELAY=left)) as address:
            with client(address) as env:
                route(env, "udp", address)
            needs_send.set()
            with client(address, ECO_RELAY_ONLY="1") as env:
                route(env, "relay", relay)
            assert dropped.is_set() and not needs_send.is_set()

        cut = Event()
        with listening(admin, *hub), filtered_nat(relay_port) as (left, _), \
                filtered_nat(relay_port) as (right, _), \
                server(dict(owner, ECO_RELAY=left)) as address, \
                filtered_nat(int(address.split(":")[1]), disconnected=cut) as (direct, _), \
                client(direct, ECO_RELAY=right) as env:
            route(env, "udp", direct)
            script = 'echo once >> marker; read answer; echo "$answer"; cat marker'
            cli(*HOST, "put", source, "upload", env=env)
            assert (work / "upload").read_bytes() == content
            with subprocess.Popen([BINARY, *HOST, "watch", "upload"], env=env,
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE) as watch, \
                 subprocess.Popen([BINARY, *HOST, "-c", script], env=env, stdin=subprocess.PIPE,
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
                try:
                    wait_ready(work / "marker", proc)
                    assert select([watch.stdout], [], [], 4)[0]
                    assert watch.stdout.readline().startswith(b"file\t")
                    cut.set()
                    out, err = proc.communicate(b"resumed\n", timeout=8)
                    assert (proc.returncode, out, err) == (0, b"resumed\nonce\n", b""), (out, err)
                    route(env, "relay", right)
                    _, error = watch.communicate(timeout=3)
                    assert watch.returncode and b"direct connection" in error, error
                    # The public NAT path remains blocked, but the saved LAN address works again.
                    cut.clear()
                    deadline = monotonic() + 21
                    while monotonic() < deadline:
                        if output(env, *HOST, "route").startswith(f"udp\t{direct}\t"):
                            break
                        Event().wait(0.5)
                    else:
                        raise AssertionError("session did not return to the saved address")
                    cli(*HOST, "get", "upload", target, env=env)
                    assert target.read_bytes() == content
                    assert (work / "marker").read_text() == "once\n"
                finally:
                    if watch.poll() is None:
                        watch.kill()
                    if proc.poll() is None:
                        proc.kill()

        restore = Event()
        with listening(admin, *hub) as broker, \
                socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sink, \
                filtered_nat(relay_port, sink, restore=restore) as (proxy, _), \
                server(dict(owner, ECO_RELAY=proxy)) as address, client(stale) as env:
            route(env, "relay", relay)
            sink.settimeout(1)
            reply, sender = sink.recvfrom(65535)
            assert endpoint(sender[1]) != address and reply, "expected a lost direct reply"
            restore.set()
            deadline = monotonic() + 21
            while monotonic() < deadline:
                if output(env, *HOST, "route").startswith("udp\t"):
                    break
                Event().wait(0.5)
            else:
                raise AssertionError("session stayed on relay after direct route recovered")
            broker.terminate()
            broker.wait(timeout=4)
            route(env, "udp", proxy)
    print("Rendezvous, symmetric and one-way fallback, terminal-only relay, recovery and trust passed")


if __name__ == "__main__":
    main()
