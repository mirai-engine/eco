#!/usr/bin/env python3
"""Exercise mapped ports and a silent gateway inside a private Linux network namespace."""
from contextlib import ExitStack
import os
from pathlib import Path
from select import select
import socket
import struct
import subprocess
import sys
import tempfile
from threading import Event, Thread

from extended_test import endpoint, port_for, wait_ready
from lan_test import ip
from relay_test import filtered_nat, listening, route, HOST
from shares_test import output, selection
from smoke import background

ROUTER = "10.44.0.1"
LOOP = "127.0.0.1"


def exercise(protocol):
    with ExitStack() as stack:
        base = Path(stack.enter_context(tempfile.TemporaryDirectory(dir="/tmp")))
        clean = {k: v for k, v in os.environ.items() if not k.startswith("ECO_")}
        admin = dict(clean, ECO_HOME=str(base / "admin"), ECO_LAN="0")
        keys = {party: output(admin, "keygen", base / party).strip()
                for party in ("server", "client", "hub")}
        for name in ("server", "client"):
            output(admin, "trust", "add", base / "peers", keys[name], name)
        output(admin, "trust", "add", base / "clients", keys["client"], "client")
        hub = port_for()
        stack.enter_context(listening(admin, "relay", endpoint(hub), base / "hub", base / "peers"))
        if protocol == "silent":
            left = right = endpoint(hub)
        else:
            left, _ = stack.enter_context(filtered_nat(hub))
            right, _ = stack.enter_context(filtered_nat(hub))

        def bound(address):
            sock = stack.enter_context(socket.socket(socket.AF_INET, socket.SOCK_DGRAM))
            sock.bind(address)
            return sock

        router = bound((ROUTER, 5351))
        external = bound((LOOP, 0))
        outside = external.getsockname()[1]
        stop, renewed, released, fallback = Event(), Event(), Event(), Event()
        requests, errors = [], []

        def respond():
            peer = inside = nonce = None
            count = 0
            try:
                while not stop.is_set():
                    for sock in select([router, external], [], [], 0.05)[0]:
                        packet, sender = sock.recvfrom(4096)
                        if sock == external:
                            if inside is not None:
                                if sender == inside:
                                    if peer:
                                        external.sendto(packet, peer)
                                else:
                                    peer = sender
                                    external.sendto(packet, inside)
                            continue
                        requests.append(packet[:2])
                        if protocol == "silent":
                            if packet[:2] == b"\0\1":
                                fallback.set()
                            continue
                        if packet[:2] == b"\x02\x01":
                            assert len(packet) == 60 and packet[36] == 17
                            assert packet[8:24] == bytes(10) + b"\xff\xff" + socket.inet_aton(ROUTER)
                            if protocol == "natpmp":
                                router.sendto(b"\0\x81\0\x01" + bytes(4), sender)
                                continue
                            port = int.from_bytes(packet[40:42], "big")
                            lifetime = int.from_bytes(packet[4:8], "big")
                            if nonce is None:
                                nonce = packet[24:36]
                            assert nonce == packet[24:36]
                            reply = bytearray(packet)
                            reply[1] = 0x81
                            reply[4:8] = struct.pack("!I", 2)
                            reply[42:44] = struct.pack("!H", outside)
                            reply[56:] = socket.inet_aton(LOOP)
                            wrong = reply.copy()
                            wrong[24] ^= 1
                            wrong[42:44] = b"\0\x01"
                            router.sendto(wrong, sender)
                        elif packet == bytes(2):
                            assert protocol == "natpmp"
                            router.sendto(b"\0\x80" + bytes(6) + socket.inet_aton(LOOP), sender)
                            continue
                        else:
                            assert protocol == "natpmp"
                            version, opcode, _, port, _, lifetime = struct.unpack("!BBHHHI", packet)
                            assert (version, opcode) == (0, 1)
                            reply = struct.pack("!BBHIHHI", 0, 129, 0, 0, port, outside, 2)
                        assert port and inside in (None, (LOOP, port))
                        inside = LOOP, port
                        if not lifetime:
                            released.set()
                            return
                        router.sendto(reply, sender)
                        count += 1
                        if count >= 2:
                            renewed.set()
            except Exception as error:
                errors.append(error)

        thread = Thread(target=respond)
        thread.start()
        stack.callback(thread.join)
        stack.callback(stop.set)
        owner = dict(admin, ECO_HOME=str(base / "owner"), ECO_JOBS="")
        output(owner, "relay", "set", left, keys["hub"], "--map")
        assert output(owner, "relay", "status").endswith("\tmap\n")
        client = dict(admin, ECO_HOME=str(base / "remote"), ECO_RELAY=right,
                      ECO_RELAY_PEER=keys["hub"], ECO_HOST="lab")
        (base / "remote").mkdir(mode=0o700)
        stale = endpoint(port_for())
        output(client, "trust", "add", base / "remote/servers", keys["server"], stale)
        output(client, "host", "add", "lab", stale, base / "client")
        path = Path(selection(client, *HOST)["socket"])
        with listening(owner, "serve", f"0.0.0.0:{port_for()}", base / "server", base / "clients",
                       base, "run"):
            with background("client", path, stale, base / "client", keys["server"], env=client) as proc:
                wait_ready(path, proc)
                if protocol == "silent":
                    discovered = output(client, *HOST, "route").split("\t")[1]
                    assert discovered not in (stale, left, endpoint(outside))
                    route(client, "udp", discovered)
                else:
                    route(client, "udp", endpoint(outside))
                ready = fallback if protocol == "silent" else renewed
                assert ready.wait(4), (requests, errors)
                assert output(client, *HOST, "-c", "printf mapped") == "mapped"
        assert requests[0] == b"\x02\x01"
        if protocol == "silent":
            assert not errors and b"\0\1" in requests, (requests, errors)
            print("Silent gateway, direct rendezvous without a lease passed")
            return
        assert released.wait(3) and not errors, (requests, errors)
        print(protocol, "mapped direct handshake, renewal and release passed")


def isolated():
    assert [name for _, name in socket.if_nameindex()] == ["lo"]
    ip("link", "set", "lo", "up")
    ip("link", "add", "eco0", "type", "dummy")
    ip("link", "set", "eco0", "up")
    ip("addr", "add", "10.44.0.2/24", "dev", "eco0")
    ip("route", "add", "default", "via", ROUTER, "dev", "eco0")
    ip("addr", "add", ROUTER + "/32", "dev", "lo")
    for protocol in ("pcp", "natpmp", "silent"):
        exercise(protocol)


if __name__ == "__main__":
    subprocess.run(["unshare", "-Urnpf", "--kill-child", sys.executable, "-B", "-c",
                    "from portmap_test import isolated; isolated()"],
                   check=True, cwd=Path(__file__).resolve().parent, timeout=40)
