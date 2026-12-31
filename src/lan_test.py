#!/usr/bin/env python3
"""Exercise LAN recovery on an isolated Linux dummy network, including actual UDP broadcast."""
from concurrent.futures import ThreadPoolExecutor
import os
import socket
from pathlib import Path
import subprocess
import sys
import tempfile

from extended_test import port_for, wait_ready
from shares_test import output, rejected, selection
from smoke import BINARY, background


def ip(*args):
    subprocess.run(["ip", *args], check=True)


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
    print("Discovery, live IP changes, shell, server restart, identity pin and LAN opt-out passed")


if __name__ == "__main__":
    # The PID namespace also owns all auto-started client daemons.
    subprocess.run(["unshare", "-Urnpf", "--kill-child", sys.executable, "-B", "-c",
                    "from lan_test import isolated; isolated()"],
                   check=True, cwd=Path(__file__).resolve().parent, timeout=40)
