#!/usr/bin/env python3
"""Exercise the stdio MCP server against private loopback daemons and a fake desktop."""
import base64
from contextlib import ExitStack, contextmanager
import json
import os
from pathlib import Path
from queue import Queue
from select import select
from socketserver import ThreadingUnixStreamServer
import subprocess
from tempfile import TemporaryDirectory
from threading import Thread

from desktop_test import (DesktopHelper, LAYOUT, CAPTURE, CLICK, INFO, KEY, MOVE, TYPE,
                          png_fixture, pointer)
from extended_test import endpoint, port_for, wait_ready
from shares_test import output, rejected, selection
from smoke import BINARY, background, cli


def request(process, method, params=None, *, notify=False, code=None):
    msg = {"jsonrpc": "2.0", "method": method}
    if params is not None:
        msg["params"] = params
    if not notify:
        msg["id"] = process.sequence
        process.sequence += 1
    process.stdin.write(json.dumps(msg).encode() + b"\n")
    process.stdin.flush()
    if notify:
        return
    assert select([process.stdout], [], [], 8)[0], method
    line = process.stdout.readline()
    assert line, (method, process.poll(), process.stderr.read())
    reply = json.loads(line)
    assert reply["jsonrpc"] == "2.0" and reply["id"] == msg["id"], reply
    if code is not None:
        assert reply["error"]["code"] == code, reply
    else:
        return reply["result"]


def call(process, name, error=False, **args):
    result = request(process, "tools/call", {"name": "eco_" + name, "arguments": args})
    assert result["isError"] == error, (name, str(result)[:250])
    return result["content"]


@contextmanager
def tools(env, *flags):
    with subprocess.Popen([BINARY, "--host", "lab", *flags, "tools"], env=env,
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE) as process:
        try:
            process.sequence = 1
            request(process, "tools/list", code=-32002)
            result = request(process, "initialize", {
                "protocolVersion": "2025-06-18", "capabilities": {},
                "clientInfo": {"name": "fixture", "version": "1"},
            })
            assert result["protocolVersion"] == "2025-06-18" and "tools" in result["capabilities"]
            request(process, "notifications/initialized", notify=True)
            assert request(process, "ping") == {}
            yield process
            process.stdin.close()
            assert process.wait(3) == 0 and not process.stdout.read() and not process.stderr.read()
        finally:
            if process.poll() is None:
                process.kill()


def main():
    with TemporaryDirectory(prefix="eco-tools-", dir="/tmp") as directory, ExitStack() as stack:
        base = Path(directory)
        helper = stack.enter_context(ThreadingUnixStreamServer(str(base/"helper"), DesktopHelper))
        helper.requests, helper.mode, helper.png = Queue(), "", png_fixture(128 * 1024)
        thread = Thread(target=helper.serve_forever)
        thread.start()
        stack.callback(thread.join)
        stack.callback(helper.shutdown)
        env = {k: v for k, v in os.environ.items() if not k.startswith("ECO_")}
        env.update(ECO_HOME=str(base/"client"), ECO_LAN="0")
        owner = dict(env, ECO_HOME=str(base/"owner"), ECO_DESKTOP_SOCKET=helper.server_address,
                     ECO_JOBS="")
        address = endpoint(port_for())
        root, work = base/"root", base/"work"
        for folder in (root, work):
            folder.mkdir()
            (folder/"where").write_text(folder.name)
        client_key, server_key = base/"client.key", base/"server.key"
        peer = output(owner, "keygen", server_key).strip()
        pub = output(env, "keygen", client_key).strip()
        output(owner, "trust", "add", base/"clients", pub)
        output(owner, "share", "add", "work", work)
        output(owner, "access", "set", pub, "trusted")
        output(env, "host", "add", "lab", address, client_key)
        output(env, "use", "--default", "lab")
        flags = ["--host", "lab"]
        rejected(env, *flags, "tools")
        output(env, "trust", "add", base/"client"/"servers", peer, address)
        rejected(env, "tools")
        rejected(dict(env, ECO_HOST="lab"), "tools")
        rejected(env, *flags, "--pc", "tools")
        rejected(env, *flags, "tools", "extra")
        invalid = cli(*flags, "tools", env=env,
                      data=b'{bad\n[]\n{"jsonrpc":"2.0","id":"abc","method":"bogus"}\n')
        assert [json.loads(line)["error"]["code"] for line in invalid.stdout.splitlines()] == [
            -32700, -32600, -32601]
        assert json.loads(invalid.stdout.splitlines()[-1])["id"] == "abc"
        assert cli(*flags, "tools", env=env, data=b"x"*524288, check=False).returncode
        server = stack.enter_context(background("serve", address, server_key, base/"clients",
                                                root, "run", env=owner))
        assert b"listening" in server.stderr.readline()
        for scope in ([], ["--share", "work"]):
            target = selection(env, *flags, *scope)
            bridge = stack.enter_context(background("client", target["socket"], address,
                                                      client_key, peer,
                                                      env=dict(env, ECO_SHARE=target["share"])))
            wait_ready(Path(target["socket"]), bridge)

        with tools(env) as proc:
            catalog = request(proc, "tools/list")["tools"]
            assert len(catalog) == 9 and all(t["inputSchema"]["type"] == "object" for t in catalog)
            for args in [{}, {"host": "other", "path": "."}, {"path": 7}, {"path": "x\0y"}]:
                request(proc, "tools/call", {"name": "eco_list", "arguments": args}, code=-32602)
            request(proc, "tools/call", {"name": "eco_write", "arguments":
                    {"path": "ignored", "text": "unused"}}, notify=True)
            assert json.loads(call(proc, "list", path=".")[0]["text"]) == ["where"]
            path, text = 'a "quoted" $file', "--host other\n🎮" * 2400
            call(proc, "write", path=path, text=text)
            assert (root/path).read_text() == text == call(proc, "read", path=path)[0]["text"]
            call(proc, "write", path=path, text="")
            assert (root/path).read_bytes() == b""
            (root/path).write_bytes(b"\xff")
            call(proc, "read", path=path, error=True)
            (root/path).write_bytes(b"x"*65537)
            call(proc, "read", path=path, error=True)
            call(proc, "write", path=path, text="y"*65537, error=True)
            assert (root/path).stat().st_size == 65537
            call(proc, "read", path="../work/where", error=True)
            call(proc, "click", x=1, y=2, error=True)
            assert json.loads(call(proc, "screen_info")[0]["text"])["layout"] == LAYOUT
            capture = call(proc, "screenshot", monitor=2)
            assert json.loads(capture[0]["text"])["monitor"] == 2
            assert capture[1]["type"] == "image" and capture[1]["mimeType"] == "image/png"
            assert base64.b64decode(capture[1]["data"], validate=True) == helper.png
            call(proc, "move", x=1280, y=0, error=True)
            call(proc, "move", x=3, y=4)
            call(proc, "click", x=80, y=90, button="right")
            call(proc, "key", spec="Ctrl+Shift+t")
            call(proc, "type", text="--host other")
            sent = [helper.requests.get(timeout=2) for _ in range(6)]
            assert [packet[1] for packet in sent] == [INFO, CAPTURE, MOVE, CLICK, KEY, TYPE]
            assert sent[2] == pointer(MOVE, 3, 4, layout=LAYOUT, monitor=2)
            assert sent[3] == pointer(CLICK, 80, 90, layout=LAYOUT, monitor=2, button=1, count=1)
            assert sent[5][2:] == b"--host other"
            helper.mode = "bad magic"
            call(proc, "screenshot", error=True)
            call(proc, "click", x=5, y=5, error=True)
            assert helper.requests.get(timeout=2)[1] == CAPTURE and helper.requests.empty()
            output(env, "host", "scope", "lab", "work")
            assert "changed" in call(proc, "read", path="where", error=True)[0]["text"]
            output(env, "host", "scope", "lab")
            call(proc, "read", path="where", error=True)

        output(env, "host", "scope", "lab", "work")
        with tools(env) as proc:
            assert len(request(proc, "tools/list")["tools"]) == 3
            assert call(proc, "read", path="where")[0]["text"] == "work"
        output(env, "host", "scope", "lab")
        with tools(env, "--share", "work") as proc:
            assert len(request(proc, "tools/list")["tools"]) == 3
            request(proc, "tools/call", {"name": "eco_screenshot"}, code=-32602)
            assert call(proc, "read", path="where")[0]["text"] == "work"
            output(owner, "access", "set", pub, "guest")
            output(owner, "access", "grant", pub, "work", "r")
            call(proc, "write", path="where", text="denied", error=True)
            assert (work/"where").read_text() == "work"
        with tools(env) as proc:
            call(proc, "screen_info", error=True)
            assert helper.requests.empty()
            client_key.rename(base/"old.key")
            output(env, "keygen", client_key)
            assert "changed" in call(proc, "read", path="where", error=True)[0]["text"]
        with tools(env) as proc:
            output(env, "trust", "revoke", base/"client"/"servers", peer)
            assert "changed" in call(proc, "read", path="where", error=True)[0]["text"]
    print("MCP framing, scope, files, permission changes and fake desktop passed")


if __name__ == "__main__":
    main()
