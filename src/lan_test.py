#!/usr/bin/env python3
"""Exercise LAN recovery on an isolated Linux dummy network, including actual UDP broadcast."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
import os
from select import select
import socket
from pathlib import Path
import subprocess
import sys
import tempfile
from threading import Event, Thread
import time

from extended_test import port_for, wait_ready
from shares_test import output, rejected, selection
from smoke import BINARY, background


def ip(*args):
    subprocess.run(["ip", *args], check=True)


@contextmanager
def nat_to(bind_ip, target):
    """Forward UDP strictly between one local peer and target, blocking all other senders."""
    stop = Event()
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
        sock.bind((bind_ip, 0))
        def forward():
            peer = None
            while not stop.is_set():
                if not select([sock], [], [], 0.05)[0]:
                    continue
                packet, sender = sock.recvfrom(65535)
                if peer is None and sender != target:
                    peer = sender
                if sender == peer:
                    sock.sendto(packet, target)
                elif sender == target and peer is not None:
                    sock.sendto(packet, peer)
        thread = Thread(target=forward)
        thread.start()
        try:
            yield f"{bind_ip}:{sock.getsockname()[1]}"
        finally:
            stop.set()
            thread.join()


def isolated():
    assert [name for _, name in socket.if_nameindex()] == ["lo"]
    ip("link", "set", "lo", "up")
    ip("link", "add", "eco0", "type", "dummy")
    ip("link", "set", "eco0", "up")
    ip("addr", "add", "10.44.0.1/24", "dev", "eco0")
    ip("route", "add", "default", "dev", "eco0")
    with tempfile.TemporaryDirectory(prefix="eco-lan-", dir="/tmp") as tmp:
        root = Path(tmp)
        work = root / "work"
        work.mkdir()
        clean = {k: v for k, v in os.environ.items() if not k.startswith("ECO_")}
        owner = dict(clean, ECO_HOME=str(root / "owner"), ECO_JOBS="")
        client = dict(clean, ECO_HOME=str(root / "client"))
        (root / "client").mkdir(mode=0o700)
        port = port_for()
        stale = f"10.44.0.2:{port}"
        server_key = output(owner, "keygen", root / "server.key").strip()
        key = output(client, "keygen", root / "client.key").strip()
        output(owner, "trust", "add", root / "clients", key, "test")
        output(client, "trust", "add", root / "client/servers", server_key, stale)
        output(client, "host", "add", "studio", stale, root / "client.key")
        host = ("--host", "studio")
        saved = selection(client, *host)
        assert saved["peer"] == server_key
        # With no route, the kernel rejects every send. This is different from a silent peer.
        ip("route", "add", "unreachable", "10.44.0.2/32")
        reason = rejected(dict(client, ECO_LAN="0", ECO_RELAY="off"), *host, "route")
        assert b"local UDP send failed" in reason and b"no response" not in reason, reason
        ip("route", "del", "unreachable", "10.44.0.2/32")
        serve = ("serve", f"0.0.0.0:{port}", root / "server.key", root / "clients", work, "run")
        with background(*serve, env=owner) as server:
            assert b"listening" in server.stderr.readline()

            def route(ip):
                mode, addr, delay = output(client, *host, "route").strip().split("\t")
                assert mode == "udp" and addr == f"{ip}:{port}", (mode, addr, delay)
                assert int(delay.removesuffix(" us")) >= 0

            route("10.44.0.1")
            assert output(client, *host, "ping") == "pong\n"
            # Change the source of both the client and server while the Noise session is live.
            ip("addr", "del", "10.44.0.1/24", "dev", "eco0")
            ip("addr", "add", "10.44.0.3/24", "dev", "eco0")
            ip("route", "replace", "default", "dev", "eco0")
            route("10.44.0.3")
            script = "echo once >> marker; read value; echo \"$value\"; cat marker"
            with subprocess.Popen([BINARY, *host, "-c", script], env=client, stdin=subprocess.PIPE,
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE) as process:
                try:
                    wait_ready(work / "marker", process)
                    ip("addr", "del", "10.44.0.3/24", "dev", "eco0")
                    ip("addr", "add", "10.44.0.4/24", "dev", "eco0")
                    ip("route", "replace", "default", "dev", "eco0")
                    out, err = process.communicate(b"resumed\n", timeout=8)
                    assert (process.returncode, out, err) == (0, b"resumed\nonce\n", b"")
                finally:
                    if process.poll() is None:
                        process.kill()
            assert (work / "marker").read_text() == "once\n"
            route("10.44.0.4")
            assert selection(client, *host) == saved
        with background(*serve, env=owner) as server:
            assert b"listening" in server.stderr.readline()
            with ThreadPoolExecutor(max_workers=3) as pool:
                list(pool.map(route, ["10.44.0.4"] * 3))
            assert output(client, *host, "read", "marker") == "once\n"
            for config in (dict(client, ECO_PEER=key), dict(client, ECO_LAN="0")):
                reason = rejected(config, *host, "route")
                assert b"Noise" in reason and b"no response" in reason and b"HOST:PORT" in reason, reason

            # Multi-interface: default route on another interface (eco1) sends 255.255.255.255
            # away from eco0, so directed subnet broadcast 10.44.0.255 must discover 10.44.0.4.
            ip("link", "add", "eco1", "type", "dummy")
            ip("link", "set", "eco1", "up")
            ip("addr", "add", "198.51.100.1/24", "dev", "eco1")
            ip("route", "replace", "default", "dev", "eco1")
            client2 = dict(clean, ECO_HOME=str(root / "client2"))
            (root / "client2").mkdir(mode=0o700)
            output(client2, "trust", "add", root / "client2/servers", server_key, stale)
            output(client2, "host", "add", "studio", stale, root / "client.key")
            mode, addr, delay = output(client2, *host, "route").strip().split("\t")
            assert mode == "udp" and addr == f"10.44.0.4:{port}", (mode, addr, delay)

        # Coordinator-assisted LAN upgrade: start with no private IP (only TEST-NET-2 eco1),
        # fall back to relay through filtered NATs, then bring eco0 up with a new DHCP IP and
        # verify the server re-advertises its n.udp LAN address and the link upgrades to udp.
        ip("link", "set", "eco0", "down")
        ip("addr", "flush", "dev", "eco0")
        relay_port = port_for()
        relay_addr = f"198.51.100.1:{relay_port}"
        relay_env = dict(clean, ECO_HOME=str(root / "relay"))
        relay_key = output(relay_env, "keygen", root / "relay.key").strip()
        for k, name in ((server_key, "server"), (key, "client")):
            output(relay_env, "trust", "add", root / "relay_peers", k, name)
        with background("relay", relay_addr, root / "relay.key", root / "relay_peers", env=relay_env) as hub:
            assert b"listening" in hub.stderr.readline()
            with nat_to("198.51.100.1", ("198.51.100.1", relay_port)) as srv_nat, \
                    nat_to("198.51.100.1", ("198.51.100.1", relay_port)) as cli_nat:
                srv_env = dict(owner, ECO_RELAY=srv_nat, ECO_RELAY_PEER=relay_key)
                cli_env = dict(clean, ECO_HOME=str(root / "client3"), ECO_LAN="0",
                               ECO_RELAY=cli_nat, ECO_RELAY_PEER=relay_key)
                (root / "client3").mkdir(mode=0o700)
                output(cli_env, "trust", "add", root / "client3/servers", server_key, stale)
                output(cli_env, "host", "add", "studio", stale, root / "client.key")
                with background(*serve, env=srv_env) as server:
                    assert b"listening" in server.stderr.readline()
                    # Wait briefly for listener registration, then connect via coordinator -> relay.
                    mode = ""
                    deadline = time.monotonic() + 8
                    while time.monotonic() < deadline:
                        try:
                            mode, addr, _ = output(cli_env, *host, "route").strip().split("\t")
                            if mode == "relay":
                                break
                        except AssertionError:
                            time.sleep(0.2)
                    assert mode == "relay", (mode, addr)

                    # Simulate DHCP assigning a new LAN IP on eco0; server re-advertises and upgrades.
                    ip("addr", "add", "10.44.0.5/24", "dev", "eco0")
                    ip("link", "set", "eco0", "up")
                    deadline = time.monotonic() + 14
                    while time.monotonic() < deadline:
                        mode, addr, _ = output(cli_env, *host, "route").strip().split("\t")
                        if mode == "udp":
                            break
                        time.sleep(0.25)
                    assert mode == "udp" and addr == f"10.44.0.5:{port}", (mode, addr)
                    assert output(cli_env, *host, "ping") == "pong\n"
    print("Discovery, multi-interface broadcast, coordinator LAN upgrade, live IP changes and LAN opt-out passed")


if __name__ == "__main__":
    # The PID namespace also owns all auto-started client daemons.
    subprocess.run(["unshare", "-Urnpf", "--kill-child", sys.executable, "-B", "-c",
                    "from lan_test import isolated; isolated()"],
                   check=True, cwd=Path(__file__).resolve().parent, timeout=40)
