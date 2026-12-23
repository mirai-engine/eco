#!/usr/bin/env python3
"""Two independent authenticated Eco listeners. No real logins or inference."""
import base64
from contextlib import ExitStack
from http.client import HTTPConnection
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import unittest.mock
from urllib.parse import urlsplit

from extended_test import endpoint, port_for, wait_ready
from shares_test import selection, output, rejected, wait_for
from smoke import BINARY, background, cli

sys.path.insert(0, str(Path(__file__).parent / "agents"))
from common import Child, Error
from agy import Agy
from sessions import Session
from agent_fixture import PNG


class Pair:
    def __init__(self, stack, overrides=None, rendezvous=False, invite=False, one_way=False, tee=False):
        self.prepare(stack, overrides, invite and not rendezvous)
        base, computer = self.base, self.computer
        self.client, self.clientkey = computer("mac")
        self.host, self.hostkey = computer("casa")
        if tee:
            # Keep all that the project computer sends to the agent runtime of the other one.
            self.wire = base / "wire"
            wrapper = self.test_bin / "python"
            wrapper.write_text(f"#!/bin/sh\ntee -a '{self.wire}' | '{sys.executable}' \"$@\"\n")
            wrapper.chmod(0o700)
            self.host["ECO_AGENT_PYTHON"] = str(wrapper)
        if rendezvous:
            from relay_test import listening
            hub, pub = computer("hub")
            addr = endpoint(port_for())
            peers = base / "peers"
            for key in [self.clientkey, self.hostkey]:
                output(hub, "trust", "add", peers, key)
            stack.enter_context(listening(hub, "relay", addr, base / "hub/server.key", peers))
            for env in [self.client, self.host]:
                output(env, "relay", "set", addr, pub)

        def stale_address():
            unused = stack.enter_context(socket.socket(socket.AF_INET, socket.SOCK_DGRAM))
            unused.bind(("127.0.0.1", 0))
            return endpoint(unused.getsockname()[1])

        def start(env, mode):
            home = Path(env["HOME"])
            addr = endpoint(port_for())
            if mode == "run":
                output(env, "share", "add", "mirai", self.project)
            p = stack.enter_context(background("serve", addr, home / "server.key", home / "clients",
                                               home / "private", mode, env=env))
            assert b"listening" in p.stderr.readline()
            return addr

        def connect(env, alias, addr, key, share=None):
            home = Path(env["HOME"])
            keyfile = home / "server.key"
            flags = ["--host", alias] + (["--share", share] if share else [])
            spec = selection(env, *flags)
            assert spec["addr"] == addr and spec["peer"] == key
            proc = stack.enter_context(background("client", spec["socket"], addr, keyfile, key,
                                                  env=dict(env, ECO_SHARE=share or "")))
            wait_ready(Path(spec["socket"]), proc)
            return proc

        mac = None if one_way else start(self.client, "run")
        casa = start(self.host, "read")
        self.connect = lambda: connect(self.client, "casa", casa, self.hostkey)
        if one_way:
            self.pair_one_way(casa)
            self.daemon = self.connect()
            return
        if invite:
            self.invite_pair(mac, rendezvous)
            mac = selection(self.host, "--host", "mac")["addr"]
            casa = selection(self.client, "--host", "casa")["addr"]
        else:
            # Pair at a reachable address before simulating a move to another network.
            with subprocess.Popen([BINARY, "pair", casa, "casa", "--both", mac.split(":")[1]],
                                  env=self.client, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as pairing:
                try:
                    row = wait_for(lambda: next((r for r in output(self.host, "control", "pending").splitlines()
                                                if r.startswith("pending\t")), None))
                    _, code, key, label, _, ticket = row.split("\t")
                    assert code in pairing.stdout.readline() and key == self.clientkey and label.endswith(":mac")
                    output(self.host, "control", "approve", code + "@" + ticket, "both")
                    assert pairing.wait(timeout=5) == 0, pairing.stderr.read()
                finally:
                    if pairing.poll() is None:
                        pairing.kill()
        for env, peer in [(self.client, self.hostkey), (self.host, self.clientkey)]:
            assert output(env, "access", "list", peer).strip() == f"peer\t{peer}\tguest"
        output(self.client, "access", "grant", self.hostkey, "mirai", "rwx", "3600")
        if rendezvous and not invite:
            # Neither saved address can reach the listener without the coordinator.
            mac, casa = stale_address(), stale_address()
            for env, alias, addr, key in [(self.client, "casa", casa, self.hostkey),
                                          (self.host, "mac", mac, self.clientkey)]:
                home = Path(env["HOME"])
                output(env, "host", "add", alias, addr, home / "server.key")
                output(env, "trust", "add", home / "servers", key, addr)
        self.daemon = self.connect()
        connect(self.host, "mac", mac, self.clientkey)
        connect(self.host, "mac", mac, self.clientkey, "mirai")

    def prepare(self, stack, overrides=None, lan=False):
        self.stack, self.lan = stack, lan
        base = Path(stack.enter_context(tempfile.TemporaryDirectory(prefix="eco-ag-", dir="/tmp"))).resolve()
        self.base = base
        self.project = base / "Project"
        self.project.mkdir()
        self.project.joinpath("seed").write_text("hello")
        self.test_bin = base / "bin"
        self.test_bin.mkdir()
        self.flags = ["--host", "casa"]
        self.guest = "mac"  # The name of the project computer on the agent computer.
        self.acp = [BINARY, *self.flags, "--share", "mirai", "acp"]
        self.cli = {}
        for driver in ("codex", "claude", "agy", "mcp"):
            exe = self.test_bin / driver
            shutil.copyfile(Path(__file__).parent / "agent_fixture.py", exe)
            exe.chmod(0o700)
            self.cli["ECO_AGENT_" + driver.upper()] = str(exe)
        self.cli.update(overrides or {})
        self.cli["ECO_AGENT_PYTHON"] = sys.executable

    def computer(self, alias):
        """The environment and the public key of one that ran Eco before."""
        home = self.base / alias
        home.mkdir(mode=0o700)
        (home / "private").mkdir()
        env = dict(HOME=str(home), PATH=os.environ["PATH"], ECO_HOME=str(home), TMPDIR=str(self.base), HOSTNAME=alias,
                   ECO_CONTROL_SOCKET=str(home / "control"),
                   ECO_LAN="1" if self.lan else "0", ECO_JOBS="", LANG="en_US.UTF-8", **self.cli)
        key = output(env, "keygen", home / "server.key").strip()
        assert output(env, "identity").strip() == key
        return env, key

    def pair_one_way(self, casa):
        """The project computer can reach the agent computer. The way back does not exist."""
        with subprocess.Popen([BINARY, "pair", casa, "casa"],
                              env=dict(self.client, ECO_KEY=str(self.base / "mac/server.key")),
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as pairing:
            try:
                row = wait_for(lambda: next((r for r in output(self.host, "control", "pending").splitlines()
                                             if r.startswith("pending\t")), None))
                _, code, _, self.guest, _, ticket = row.split("\t")
                output(self.host, "control", "approve", code + "@" + ticket, "guest")
                assert pairing.wait(timeout=5) == 0, pairing.stderr.read()
            finally:
                if pairing.poll() is None:
                    pairing.kill()
        assert output(self.host, "host", "list") == ""

    def invite_pair(self, mac, internet):
        owner, joining = self.client, self.host
        mode = "internet" if internet else "lan"
        _, locator, seconds = output(owner, "invite", mode).strip().split("\t")
        assert 290 <= int(seconds) <= 300 and len(locator) == 9
        rejected(owner, "invite", mode)
        assert "pending\t" not in output(owner, "control", "pending")
        args = [BINARY, "join"] if internet else [BINARY, "join", "mac", mac.split(":")[1]]
        with subprocess.Popen(args, env=joining, stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as pairing:
            try:
                pairing.stdin.write(locator.lower().replace("-", "") + "\n")
                pairing.stdin.flush()
                def pending():
                    if pairing.poll() is not None:
                        raise AssertionError(pairing.communicate())
                    return next((r for r in output(owner, "control", "pending").splitlines()
                                 if r.startswith("pending\t")), None)
                row = wait_for(pending, 15)
                _, code, key, label, _, ticket = row.split("\t")
                assert code in pairing.stdout.readline() and key == self.hostkey and label.endswith(":casa")
                assert "invite\t" not in output(owner, "control", "status")
                assert not output(owner, "host", "list") and not output(joining, "host", "list")
                rejected(owner, "control", "approve", code + "@" + ticket, "trusted")
                output(owner, "control", "approve", code + "@" + ticket, "both")
                assert pairing.wait(timeout=5) == 0, pairing.stderr.read()
            finally:
                if pairing.poll() is None:
                    pairing.kill()
        assert "invite\t" not in output(owner, "control", "status")

    def allow(self, *providers):
        output(self.host, "--host", self.guest, "agents", "allow", *providers)

    def revoke(self):
        output(self.host, "--host", self.guest, "agents", "revoke")

    def reconnect(self):
        self.daemon.terminate()
        self.daemon.wait(timeout=5)
        self.daemon = self.connect()

    def request(self):
        p = self.stack.enter_context(subprocess.Popen(
            [BINARY, *self.flags, "--share", "mirai", "agents", "request"],
            env=self.client, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True))
        self.stack.callback(lambda: p.kill() if p.poll() is None else None)

        def pending():
            if p.poll() is not None:
                raise AssertionError(p.communicate())
            row = output(self.host, "control", "pending").strip()
            if row == "none":
                return
            kind, ticket, key, name, folder = row.split("\t")
            assert (kind, key, name, folder) == ("agents-request", self.clientkey, "mac", "mirai"), row
            return ticket
        return p, wait_for(pending, 10)

    def approve(self, duration, providers="codex,claude,agy", usage="usage"):
        p, ticket = self.request()
        output(self.host, "control", "allow-agents", ticket, duration, providers, usage)
        result, err = p.communicate(timeout=5)
        assert p.returncode == 0 and providers in result and duration in result and usage in result, (result, err)
        return ticket


class AntigravityTests(unittest.TestCase):
    def test_agy_trusts_physical_temporary_directory(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            alias = root / "alias"
            alias.symlink_to(root, target_is_directory=True)
            self.assertEqual(Agy("agy", str(alias)).cwd, str(root.resolve()))


    def test_agy_message_limit(self):
        """The CLI cuts the end of a long message, so nothing may push the request out of it."""
        sent = []

        class Fake(Agy):
            def start(self, *_):
                self.child = self

            def write(self, row):
                sent.append(row["message"]["content"][0]["text"])

            def next(self, _):
                return {"event": "result", "result": {"status": "SUCCESS", "structured_output": {
                    "action": "eco_read", "path": "x"} if len(sent) == 1 else {"action": "answer", "text": "ok"}}}

        class Workspace:
            say = staticmethod(lambda text: None)
            call = staticmethod(lambda tool, args: (True, 'ñ"\n' * 120000, []))

        with tempfile.TemporaryDirectory() as tmp, unittest.mock.patch.dict(os.environ, {"ECO_HOME": tmp}):
            session = Session("a" * 64, "agy", "")
            for i in range(300):
                session.agent(f"{i} " + "ñ\n" * 600)
            with session:
                Fake("agy", tmp, [], session).prompt("REQUEST", [], None, None, Workspace)
                with self.assertRaisesRegex(Error, "too long"):
                    Fake("agy", tmp, [], session).prompt("x" * 200000, [], None, None, Workspace)
        self.assertTrue(sent[0].endswith("User request:\nREQUEST"))
        self.assertIn("299 ñ", sent[0])
        self.assertIn("Earlier messages omitted", sent[0])
        self.assertIn("offset and limit", sent[1])
        self.assertTrue(all(150000 < len(t.encode()) <= 180000 for t in sent), [len(t.encode()) for t in sent])


class Case(unittest.TestCase):
    options = {}

    def setUp(self):
        stack = ExitStack()
        self.addCleanup(stack.close)
        self.pair = Pair(stack, **self.options)

    def session(self, provider="codex", cwd=None):
        p = self.pair
        channel = Child([*p.acp, provider], env=p.client)
        self.addCleanup(channel.close)
        channel.write({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": 2}})
        self.assertEqual(channel.next(5)["result"]["protocolVersion"], 1)
        channel.write({"jsonrpc": "2.0", "id": 2, "method": "session/new",
                       "params": {"cwd": str(cwd or p.project), "mcpServers": []}})
        response = channel.next(10)
        self.assertIn("result", response, response)
        sid = response["result"]["sessionId"]
        options = response["result"]["configOptions"][0]
        channel.write({"jsonrpc": "2.0", "id": 3, "method": "session/set_config_option",
                       "params": {"sessionId": sid, "configId": "model",
                                  "value": options["options"][-1]["value"]}})
        self.assertEqual(channel.next(3)["result"]["configOptions"][0]["currentValue"],
                         options["options"][-1]["value"])
        channel.sid = sid
        return channel

    def prompt(self, channel, text, decision="allow", reconnect=False):
        channel.write({"jsonrpc": "2.0", "id": 4, "method": "session/prompt",
                       "params": {"sessionId": channel.sid, "prompt": [{"type": "text", "text": text}]}})
        calls, approvals, output_text = [], [], ""
        while True:
            row = channel.next(15)
            if row.get("method") == "session/request_permission":
                approvals.append(row["params"]["toolCall"]["kind"])
                if decision == "cancel":
                    channel.write({"jsonrpc": "2.0", "method": "session/cancel",
                                   "params": {"sessionId": channel.sid}})
                else:
                    channel.write({"jsonrpc": "2.0", "id": row["id"], "result": {
                        "outcome": {"outcome": "selected", "optionId": decision}}})
            elif row.get("method") == "session/update":
                update = row["params"]["update"]
                if update["sessionUpdate"] == "tool_call":
                    calls.append(update["kind"])
                if update["sessionUpdate"] == "agent_message_chunk":
                    output_text += update["content"]["text"]
            else:
                self.assertEqual(row.get("id"), 4)
                if "error" in row:
                    raise Error(row["error"]["message"])
                if decision == "cancel":
                    self.assertEqual(row["result"]["stopReason"], "cancelled")
                else:
                    self.assertEqual(row["result"]["stopReason"], "end_turn")
                    if reconnect:
                        self.assertIn("fresh provider context", output_text)
                        self.assertTrue(output_text.endswith("done"))
                    else:
                        self.assertEqual(output_text, "done")
                return calls, approvals

class Tests(Case):
    def test_gate(self):
        pair = self.pair
        for stage in ["off", "enabled", "revoked"]:
            denied = stage != "enabled"
            result = cli(*pair.flags, "agents", "--json", env=pair.client, check=False)
            self.assertEqual(bool(result.returncode), denied, result.stderr)
            if not denied:
                self.assertEqual([x["id"] for x in json.loads(result.stdout)], ["claude"])
            rejected(pair.client, *pair.flags, "run", "--", "/usr/bin/true")
            rejected(pair.client, *pair.flags, "list", ".")
            if stage == "off":
                pair.allow("claude")
            elif stage == "enabled":
                pair.revoke()

    def test_inventory(self):
        p = self.pair
        p.allow()
        stdout = output(p.client, *p.flags, "agents", "--json")
        self.assertNotIn("PRIVATE", stdout)
        agents = json.loads(stdout)
        self.assertEqual([a["id"] for a in agents], ["codex", "claude", "agy"])
        self.assertTrue(all(a["authenticated"] and len(a["models"]) == 2 for a in agents), agents)
        data = json.loads(output(p.client, *p.flags, "usage", "--instance", "codex=my-codex"))
        self.assertEqual(data["version"], 1)
        self.assertEqual(data["accounts"][0]["providerInstanceId"], "my-codex")
        self.assertEqual([a["windows"][0]["usedPercent"] for a in data["accounts"]], [23, 44, 60])

    def test_http_quota_source(self):
        p = self.pair
        p.allow()
        rejected(p.client, *p.flags, "usage", "--instance", "codex=invalid id")
        server = subprocess.Popen([BINARY, *p.flags, "usage", "--serve", "0",
                                   "--instance", "claude=remote-claude"],
                                  env=dict(p.client, ECO_USAGE_TOKEN="test-only"),
                                  stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, text=True)
        self.addCleanup(server.communicate, timeout=5)
        self.addCleanup(server.terminate)
        url = urlsplit(server.stdout.readline().strip())
        self.assertEqual((url.scheme, url.hostname, url.path), ("http", "127.0.0.1", "/usage"))

        def get(token=None, host=None):
            conn = HTTPConnection(url.hostname, url.port, timeout=2)
            headers = {"Authorization": f"Bearer {token}"} if token else {}
            if host:
                headers["Host"] = host
            try:
                conn.request("GET", url.path, headers=headers)
                response = conn.getresponse()
                return response.status, response.read()
            finally:
                conn.close()

        self.assertEqual(get()[0], 401)
        self.assertEqual(get("wrong")[0], 401)
        self.assertEqual(get("test-only", "unrelated.invalid")[0], 404)
        deadline = time.monotonic() + 12
        while True:
            status, data = get("test-only")
            if status != 503 or time.monotonic() >= deadline:
                break
            time.sleep(.05)
        self.assertEqual(status, 200)
        self.assertNotIn(b"PRIVATE", data)
        self.assertNotIn(b"test-only", data)
        self.assertEqual(json.loads(data)["accounts"][1]["providerInstanceId"], "remote-claude")

    def test_sessions(self):
        p = self.pair
        p.allow()
        for provider in ("codex", "claude", "agy"):
            with self.subTest(provider=provider):
                channel = self.session(provider)
                self.assertEqual(self.prompt(channel, "go"), (
                    ["search", "read", "edit", "edit", "execute"], ["edit", "edit", "execute"]))
                self.assertEqual((p.project / (provider + ".copy")).read_text(), "hola ☀\n")
                self.assertFalse((Path(p.host["HOME"]) / (provider + ".txt")).exists())
                self.assertEqual(self.prompt(channel, "second"), (["read"], []))
                self.assertEqual(self.prompt(channel, "deny", "deny"), (["edit"], ["edit"]))
                self.assertFalse((p.project / "denied").exists())
                self.assertEqual(self.prompt(channel, "unsafe"), ([], []))
                channel.close()

    def test_folder_permissions(self):
        p = self.pair
        p.allow()
        with self.assertRaisesRegex(Error, "exact folder"):
            self.prompt(self.session(cwd=p.base), "go")
        output(p.client, "access", "grant", p.hostkey, "mirai", "r")
        self.assertEqual(self.prompt(self.session(), "readonly"), (["edit"], ["edit"]))
        self.assertFalse((p.project / "denied").exists())

    def test_cancel(self):
        self.pair.allow()
        channel = self.session()
        self.prompt(channel, "deny", "cancel")
        self.assertFalse((self.pair.project / "denied").exists())
        self.prompt(channel, "go")

    def test_revoke_active(self):
        p = self.pair
        p.allow()
        channel = self.session()
        p.revoke()
        # The connection was already established, the worker must be stopped.
        time.sleep(1)
        with self.assertRaisesRegex(Error, "did not open its agents"):
            self.prompt(channel, "go")
        self.assertFalse((p.project / "codex.txt").exists())
        p.allow()
        self.prompt(channel, "go", reconnect=True)
        output(p.client, "access", "revoke", p.hostkey, "mirai")
        with self.assertRaisesRegex(Error, "Give that computer access"):
            self.prompt(channel, "second")

    def test_model_and_provider_limits(self):
        p = self.pair
        p.allow("codex")
        channel = self.session()
        channel.write({"jsonrpc": "2.0", "id": 5, "method": "session/set_model",
                       "params": {"sessionId": channel.sid, "modelId": "not-listed"}})
        self.assertIn("Unknown model", channel.next()["error"]["message"])
        channel.write({"jsonrpc": "2.0", "id": 6, "method": "session/prompt",
                       "params": {"sessionId": channel.sid, "prompt": [{"type": "image"}]}})
        self.assertIn("PNG", channel.next()["error"]["message"])
        with Child([*p.acp, "claude"], env=p.client) as denied:
            denied.write({"jsonrpc": "2.0", "id": 1, "method": "session/new",
                          "params": {"cwd": str(p.project), "mcpServers": []}})
            self.assertIn("not enabled", denied.next()["error"]["message"])

    def test_unconfirmed_isolation(self):
        with ExitStack() as stack:
            self.pair = Pair(stack, {"NO_ISOLATION": "1"})
            self.pair.allow("codex", "agy")
            for provider, message in (("codex", "isolatedDynamicTools"), ("agy", "profile and its permissions")):
                with self.assertRaisesRegex(Error, message):
                    self.prompt(self.session(provider), "go")
                self.assertFalse((self.pair.project / (provider + ".txt")).exists())

    def test_agy_refuses_native_actions(self):
        self.pair.allow("agy")
        images = {"ToolName": "image", "Arguments": {"number": 1}}
        for tool, args in (("run_command", {"CommandLine": "id"}), ("read_file", {"Path": "/etc/hosts"}),
                           # Nor by way of the folder of the images. Those never go by a path.
                           ("read_file", {"Path": "_eco_images/../../secret"}), ("read_file", {}),
                           ("call_mcp_tool", {"ServerName": "personal", **images}),
                           ("call_mcp_tool", {**images}), ("read_resource", {"ServerName": "personal", "Uri": "file:///"})):
            with self.subTest(tool=tool, args=args):
                with self.assertRaisesRegex(Error, "native tool"):
                    self.prompt(self.session("agy"), "native " + json.dumps([tool, args]))
        time.sleep(.6)
        self.assertFalse((Path(self.pair.host["HOME"]) / "survived").exists(), "it went on after a native tool")

    def test_agy_rejects_plain_text_actions(self):
        self.pair.allow("agy")
        with self.assertRaisesRegex(Error, "structured decision"):
            self.prompt(self.session("agy"), "plain")
        self.assertFalse((self.pair.project / "unsafe").exists())

    def test_role_and_identity(self):
        p = self.pair
        p.allow("codex")
        rejected(p.host, "--host", "mac", "agents", "allow", "gemini")
        rejected(p.host, "--host", "mac", "agents", "allow", "agy", "agy")
        self.assertIn("agents\t", output(p.host, "access", "list", p.clientkey))
        channel = self.session()
        other = p.base / "other.key"
        output(p.client, "keygen", other)
        output(p.client, "host", "add", "casa", selection(p.client, *p.flags)["addr"], other)
        with self.assertRaisesRegex(Error, "changed"):
            self.prompt(channel, "go")
        output(p.host, "access", "set", p.clientkey, "trusted")
        output(p.host, "--host", "mac", "agents", "allow", "agy")
        output(p.host, "access", "set", p.clientkey, "guest")
        self.assertIn("\tagy\n", output(p.host, "access", "list", p.clientkey))

    def test_invite_lan(self):
        with ExitStack() as stack:
            p = self.pair = Pair(stack, invite=True)
            rejected(p.client, "invite", "internet")
            p.approve("once", "codex")
            self.prompt(self.session(), "go")
            self.assertTrue((p.project / "codex.copy").exists())

    def test_invite_cancel_deny_and_reuse(self):
        with ExitStack() as stack:
            p = Pair(stack, invite=True)
            owner, joining = p.client, p.host
            addr = output(owner, "control", "invite", "join-info")
            args = ["join", "unused", addr.split(":")[1]]
            before = [output(env, "host", "list") for env in (owner, joining)]

            def refused(code):
                r = cli(*args, env=joining, data=(code+"\n").encode(), check=False)
                self.assertNotEqual(r.returncode, 0)
                self.assertEqual(output(owner, "control", "pending"), "none\n")

            first = output(owner, "invite").split("\t")[1]
            output(owner, "invite", "cancel")
            refused(first)
            for action in ("deny", "cancel"):
                locator = output(owner, "invite").split("\t")[1]
                self.assertNotEqual(locator, first)
                refused("not a valid code")
                refused(locator[:-1] + ("A" if locator[-1] != "A" else "B"))
                self.assertIn(locator, output(owner, "control", "status"))
                with subprocess.Popen([BINARY, *args], env=joining, stdin=subprocess.PIPE,
                                      stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as proc:
                    try:
                        proc.stdin.write(locator+"\n")
                        proc.stdin.flush()
                        row = wait_for(lambda: next((r for r in output(owner, "control", "pending").splitlines()
                                                     if r.startswith("pending\t")), None))
                        _, code, _, _, _, ticket = row.split("\t")
                        if action == "deny":
                            output(owner, "control", "deny", code+"@"+ticket)
                        else:
                            output(owner, "invite", "cancel")
                        self.assertNotEqual(proc.wait(5), 0)
                        rejected(owner, "control", "approve", code+"@"+ticket, "both")
                    finally:
                        if proc.poll() is None:
                            proc.kill()
                refused(locator)
            self.assertEqual(before, [output(env, "host", "list") for env in (owner, joining)])

    def test_invite_requires_coordinator_admission(self):
        with ExitStack() as stack:
            p = Pair(stack, rendezvous=True, invite=True)
            output(p.host, "trust", "revoke", p.base / "peers", p.hostkey)
            code = output(p.client, "invite", "internet").split("\t")[1]
            result = cli("join", "other", env=p.host, data=(code + "\n").encode(), check=False)
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(output(p.client, "control", "pending"), "none\n")
            self.assertIn(code, output(p.client, "control", "status"))

    def test_invite_internet(self):
        with ExitStack() as stack:
            p = self.pair = Pair(stack, rendezvous=True, invite=True)
            p.approve("12h", "claude")
            self.prompt(self.session("claude"), "go")
            self.assertTrue((p.project / "claude.copy").exists())

    def test_coordinator_both_directions(self):
        with ExitStack() as stack:
            p = self.pair = Pair(stack, rendezvous=True)
            p.approve("12h", "codex")
            with self.session() as channel:
                self.prompt(channel, "go")
            self.assertEqual((p.project / "codex.copy").read_text(), "hola ☀\n")

    def test_request_denial_and_cancel(self):
        p = self.pair
        rejected(p.client, *p.flags, "agents", "request")
        rejected(p.client, *p.flags, "--share", "other", "agents", "request")
        request, ticket = p.request()
        rejected(p.host, "control", "allow-share", ticket, "always")
        rejected(p.host, "control", "reject-share", ticket)
        rejected(p.host, "control", "allow-agents", ticket, "2d", "codex", "usage")
        rejected(p.host, "control", "allow-agents", ticket, "1d", "agy,agy", "usage")
        rejected(p.host, "control", "allow-agents", ticket, "1d", "codex", "yes")
        rejected(p.client, *p.flags, "--share", "mirai", "agents", "request")
        output(p.host, "control", "reject-agents", ticket)
        self.assertIn("declined", request.communicate(timeout=5)[1])
        request, other = p.request()
        self.assertNotEqual(ticket, other)
        rejected(p.host, "control", "allow-agents", ticket, "always", "agy", "usage")
        request.kill()
        request.wait(timeout=5)
        wait_for(lambda: output(p.host, "control", "pending") == "none\n")
        rejected(p.host, "control", "allow-agents", other, "always", "agy", "usage")
        rejected(p.client, *p.flags, "agents")
        self.assertNotIn("agents\t", output(p.host, "access", "list"))

    def test_once(self):
        p = self.pair
        p.approve("once", "claude,agy", "no-usage")
        self.assertNotIn("agents\t", output(p.host, "access", "list"))
        self.assertIn("agents-once\t" + p.clientkey + "\tmirai\tclaude,agy\tno-usage",
                      output(p.host, "control", "status"))
        self.assertEqual([r["id"] for r in json.loads(output(p.client, *p.flags, "agents", "--json"))],
                         ["claude", "agy"])
        self.assertIn(b"not shared", rejected(p.client, *p.flags, "usage"))
        self.prompt(self.session("claude"), "go")
        p.reconnect()
        rejected(p.client, *p.flags, "agents")
        p.approve("once", "codex")
        output(p.host, "control", "end-agents", p.clientkey)
        rejected(p.client, *p.flags, "agents")
        p.approve("once", "codex")
        p.revoke()
        rejected(p.client, *p.flags, "agents")

    def test_changed_return_route(self):
        p = self.pair
        request, ticket = p.request()
        output(p.host, "host", "remove", "mac")
        rejected(p.host, "control", "allow-agents", ticket, "1d", "codex", "usage")
        self.assertIn("changed", request.communicate(timeout=5)[1])
        self.assertNotIn("agents\t", output(p.host, "access", "list"))
        rejected(p.client, *p.flags, "--share", "mirai", "agents", "request")

    def test_local_grant_while_pending(self):
        p = self.pair
        request, ticket = p.request()
        rejected(p.host, "--host", "mac", "agents", "allow", "--for", "once")
        rejected(p.host, "--host", "mac", "agents", "allow", "--for", "0")
        p.allow("--for", "1w", "--no-usage", "claude")
        rejected(p.host, "control", "allow-agents", ticket, "always", "agy", "usage")
        self.assertIn("changed", request.communicate(timeout=5)[1])
        self.assertIn("claude", output(p.client, *p.flags, "agents", "--json"))
        self.assertIn(b"not shared", rejected(p.client, *p.flags, "usage"))

    def test_preauthorize_one_folder(self):
        p = self.pair
        rejected(p.host, "--host", "mac", "--pc", "agents", "allow")
        rejected(p.host, "--host", "mac", "--share", "mirai", "agents", "revoke")
        output(p.host, "--host", "mac", "--share", "mirai", "agents", "allow",
               "--for", "12h", "--no-usage", "codex")
        self.assertIn("\tcodex\tmirai\t", output(p.host, "access", "list"))
        self.prompt(self.session(), "go")
        output(p.client, "share", "add", "other", p.base / "mac/private")
        output(p.client, "access", "grant", p.hostkey, "other", "rw")
        with Child([BINARY, *p.flags, "--share", "other", "acp", "codex"], env=p.client) as other:
            other.write({"jsonrpc": "2.0", "id": 1, "method": "session/new",
                         "params": {"cwd": str(p.base / "mac/private"), "mcpServers": []}})
            self.assertIn("different folder", other.next()["error"]["message"])

    def test_timed_approval(self):
        p = self.pair
        for value, seconds in (("12h", 43200), ("1d", 86400), ("1w", 604800), ("always", 0)):
            start = int(time.time())
            ticket = p.approve(value, "codex")
            row = next(r for r in output(p.host, "access", "list").splitlines() if r.startswith("agents\t"))
            _, key, name, own, providers, share, expiry, usage = row.split("\t")
            self.assertEqual((key, name, own, providers, share, usage),
                             (p.clientkey, "mac", p.hostkey, "codex", "mirai", "usage"))
            if seconds:
                self.assertTrue(start + seconds <= int(expiry) <= int(time.time()) + seconds)
            else:
                self.assertEqual(expiry, "0")
            rejected(p.host, "control", "allow-agents", ticket, "always", "agy", "usage")
            rejected(p.client, *p.flags, "--share", "mirai", "agents", "request")
            self.assertIn(row, output(p.host, "access", "list"))
            p.reconnect()
            self.assertIn("codex", output(p.client, *p.flags, "agents", "--json"))
            p.revoke()
            p.reconnect()
            rejected(p.client, *p.flags, "agents")

    def test_expire_active(self):
        p = self.pair
        p.approve("12h", "codex", "no-usage")
        p.daemon.terminate()
        p.daemon.wait(timeout=5)
        # Shorten only the disposable policy, before connecting. Do not change
        # the policy or clock while the session is running.
        policy = Path(p.host["HOME"]) / "policy.conf"
        row = next(r for r in policy.read_text().splitlines() if r.startswith("agents\t"))
        deadline = int(time.time()) + 4
        policy.write_text(policy.read_text().replace(row.split("\t")[6], str(deadline)))
        p.daemon = p.connect()
        channel = self.session()
        self.assertIn(b"not shared", rejected(p.client, *p.flags, "usage"))
        with Child([BINARY, *p.flags, "--share", "elsewhere", "acp", "codex"], env=p.client) as other:
            other.write({"jsonrpc": "2.0", "id": 1, "method": "session/new",
                         "params": {"cwd": str(p.project), "mcpServers": []}})
            self.assertIn("different folder", other.next()["error"]["message"])
        self.assertLess(time.time(), deadline)
        wait_for(lambda: time.time() > deadline + 0.5, 6)
        with self.assertRaisesRegex(Error, "did not open its agents"):
            self.prompt(channel, "go")
        rejected(p.client, *p.flags, "agents")
        self.assertFalse((p.project / "codex.txt").exists())
        p.approve("1d", "claude")
        self.assertIn("claude", output(p.client, *p.flags, "agents", "--json"))

    def test_t3_settings(self):
        p = self.pair
        t3 = p.base / "t3"
        settings = t3 / "userdata/settings.json"
        env = dict(p.client, T3CODE_HOME=str(t3))
        eco = lambda action, *flags: output(env, *p.flags, *flags, "t3", action)
        rejected(env, *p.flags, "t3", "add")
        output(p.host, "--host", "mac", "--share", "mirai", "agents", "allow", "--for", "1d", "codex", "claude")
        self.assertIn(b"not found", rejected(env, *p.flags, "t3", "add"))
        settings.parent.mkdir(parents=True)
        # Unreadable settings stay exactly as they are.
        settings.write_text('{"a": 1, // comment\n}')
        self.assertIn(b"unchanged", rejected(env, *p.flags, "t3", "add"))
        self.assertEqual(settings.read_text(), '{"a": 1, // comment\n}')
        mine = {"favorites": ["ñ"], "providerInstances": {"codex": {"driver": "codex", "enabled": True}}}
        settings.write_text(json.dumps(mine, ensure_ascii=False))
        settings.chmod(0o640)
        self.assertIn("Codex · casa, Claude · casa", eco("add"))
        data = json.loads(settings.read_text())
        self.assertEqual(settings.stat().st_mode & 0o777, 0o640)
        self.assertEqual((data["favorites"], data["providerInstances"]["codex"]),
                         (mine["favorites"], mine["providerInstances"]["codex"]))
        entry = data["providerInstances"]["eco-casa-codex"]
        self.assertEqual((entry["driver"], entry["displayName"], entry["config"]["source"]),
                         ("acpRegistry", "Codex · casa", "local"))
        self.assertEqual(entry["config"]["commandArgs"], ["--host", "casa", "--share", "mirai", "acp", "codex"])
        self.assertEqual(data["usageLimitSources"]["eco"]["url"], "http://127.0.0.1:9843/usage")
        self.assertEqual(json.loads((Path(env["ECO_HOME"]) / "t3-settings.backup.json").read_text()), mine)
        # The configured command works as T3 would launch it.
        command = [entry["config"]["commandPath"], *entry["config"]["commandArgs"]]
        extra = {v["name"]: v["value"] for v in entry["environment"]}
        with Child(command, env=dict(env, **extra)) as agent:
            agent.write({"jsonrpc": "2.0", "id": 1, "method": "session/new",
                         "params": {"cwd": str(p.project), "mcpServers": []}})
            self.assertIn("result", agent.next(10))
        # Updating keeps the user's changes and follows a narrower approval.
        entry["displayName"], entry["enabled"] = "My Codex", False
        settings.write_text(json.dumps(data))
        p.revoke()
        output(p.host, "--host", "mac", "--share", "mirai", "agents", "allow", "--no-usage", "codex")
        rejected(env, *p.flags, "--share", "other", "t3", "add")
        eco("add")
        data = json.loads(settings.read_text())
        self.assertEqual(set(data["providerInstances"]), {"codex", "eco-casa-codex"})
        self.assertEqual(data["providerInstances"]["eco-casa-codex"], entry)
        self.assertNotIn("usageLimitSources", data)
        # Removing works with the other computer unreachable and leaves the rest alone.
        p.revoke()
        eco("remove")
        self.assertEqual(json.loads(settings.read_text()), mine)
        rejected(env, *p.flags, "t3", "remove")
        # An unrelated provider with the same ID is never replaced.
        p.allow("codex")
        p.reconnect()
        mine["providerInstances"]["eco-casa-codex"] = {"driver": "codex"}
        settings.write_text(json.dumps(mine))
        self.assertIn(b"different provider", rejected(env, *p.flags, "t3", "add"))
        self.assertEqual(json.loads(settings.read_text()), mine)

    def test_agents_with_full_access(self):
        """Each computer controls the other and still lends its agents, as separate permissions."""
        p = self.pair
        allowed = lambda env, *flags: [r.split("\t") for r in output(env, *flags, "--pc", "permissions").splitlines()]
        self.assertEqual(allowed(p.client, *p.flags), [["--limit", "Read", "0"]])
        for env, key in ((p.client, p.hostkey), (p.host, p.clientkey)):
            output(env, "access", "set", key, "trusted")
        p.reconnect()
        self.assertEqual(allowed(p.client, *p.flags)[0][0], "--pc")
        rejected(p.client, *p.flags, "agents")  # Full access alone does not lend them.
        p.approve("1d", "codex")
        rows = allowed(p.client, *p.flags)
        self.assertEqual([r[0] for r in rows], ["--pc", "--agents", "--limit"])
        self.assertEqual((rows[1][1], rows[1][3]), ("codex", "mirai"))
        self.assertTrue(86000 < int(rows[1][2]) <= 86400)
        self.prompt(self.session(), "go")
        self.assertEqual((p.project / "codex.copy").read_text(), "hola ☀\n")
        # Ending the agents stops them, not other work on the same connection.
        channel = self.session()
        watch = subprocess.Popen([BINARY, *p.flags, "--pc", "watch", "."], env=p.client,
                                 stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.addCleanup(watch.communicate, timeout=5)
        self.addCleanup(watch.kill)
        time.sleep(.3)
        p.revoke()
        time.sleep(1)
        with self.assertRaisesRegex(Error, "did not open its agents"):
            self.prompt(channel, "second")
        self.assertIsNone(watch.poll())
        self.assertEqual([r[0] for r in allowed(p.client, *p.flags)], ["--pc", "--limit"])

    def test_agents_with_watching(self):
        p = self.pair
        p.allow("codex")
        output(p.host, "access", "view", p.clientkey, "allow")
        p.reconnect()
        self.assertIn("codex", output(p.client, *p.flags, "agents", "--json"))
        rows = output(p.client, *p.flags, "--pc", "permissions").splitlines()
        self.assertEqual([r.split("\t")[0] for r in rows], ["--view", "--agents", "--limit"])
        rejected(p.client, *p.flags, "--pc", "list", ".")
        output(p.host, "access", "view", p.clientkey, "revoke")
        self.assertIn("agents\t", output(p.host, "access", "list", p.clientkey))

    def test_request_above_the_limit(self):
        """A computer limited to reading still shows the owner a request for full access."""
        p = self.pair
        for target, choice in (("--view", "deny"), ("--pc", "always")):
            ask = self.enterContext(subprocess.Popen([BINARY, *p.flags, "request", target], env=p.client,
                                    stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True))
            row = wait_for(lambda: next((r for r in output(p.host, "control", "pending").splitlines()
                                         if r.startswith("request\t")), None))
            ticket = row.split("\t")[1]
            self.assertIn(b"limit", rejected(p.host, "control", "allow-share", ticket, "once"))
            if choice == "deny":
                output(p.host, "control", "reject-share", ticket)
                self.assertNotEqual(ask.wait(5), 0)
                self.assertNotIn("trusted", output(p.host, "access", "list"))
                continue
            output(p.host, "control", "allow-share", ticket, choice)
            self.assertIn("applying the change", ask.communicate(timeout=5)[0])
        self.assertIn(f"peer\t{p.clientkey}\ttrusted", output(p.host, "access", "list"))
        # The saved permission does not lift the limit by itself.
        rejected(p.client, *p.flags, "run", "--", "/usr/bin/true")
        self.assertIn(b"limits all devices", rejected(p.client, *p.flags, "request", "--pc"))


class ClientSide(Case):
    """No --share: the tools run in the folder of each session, on the project computer."""

    options = {"one_way": True, "tee": True, "overrides": {"ECO_AGENT_BEAT": ".25"}}

    def setUp(self):
        super().setUp()
        p = self.pair
        p.acp = [BINARY, *p.flags, "acp"]
        p.project.joinpath("shot.png").write_bytes(base64.b64decode(PNG))
        output(p.host, "--host", p.guest, "agents", "allow")

    def open(self, provider, cwd=None, servers=(), load=None):
        """A session over a new process, with what the client got when it opened."""
        p = self.pair
        channel = Child([*p.acp, provider], env=dict(p.client, T3_ACP_MCP_AUTHORIZATION="PRIVATE-T3"))
        self.addCleanup(channel.close)
        channel.write({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": 1}})
        channel.capabilities = channel.next(5)["result"]["agentCapabilities"]
        params = {"cwd": str(cwd or p.project), "mcpServers": list(servers)}
        channel.write({"jsonrpc": "2.0", "id": 2, "method": "session/load" if load else "session/new",
                       "params": {**params, **({"sessionId": load} if load else {})}})
        channel.replayed = []
        while "id" not in (row := channel.next(10)):
            update = row["params"]["update"]
            channel.replayed.append((update["sessionUpdate"], update["content"]["text"]))
        if "error" in row:
            raise Error(row["error"]["message"])
        channel.setup = row["result"]
        channel.sid = load or row["result"]["sessionId"]
        self.assertEqual("sessionId" in row["result"], not load)
        return channel

    def turn(self, channel, text, blocks=(), cancel=None):
        """One prompt with every approval granted: the reply, the titles and the results of its tools."""
        prompt = ([{"type": "text", "text": text}] if text else []) + list(blocks)
        channel.write({"jsonrpc": "2.0", "id": 4, "method": "session/prompt",
                       "params": {"sessionId": channel.sid, "prompt": prompt}})
        said, asked, results = "", [], []
        while True:
            row = channel.next(20)
            update = row.get("params", {}).get("update", {})
            if row.get("method") == "session/request_permission":
                asked.append(row["params"]["toolCall"]["title"])
                channel.write({"jsonrpc": "2.0", "id": row["id"], "result": {
                    "outcome": {"outcome": "selected", "optionId": "allow"}}})
            elif update.get("sessionUpdate") == "agent_message_chunk":
                said += update["content"]["text"]
            elif update.get("status") in ("completed", "failed"):
                results.append((update["status"], [b["content"] for b in update["content"]]))
            elif update.get("status") == "in_progress" and cancel:
                cancel()
                channel.write({"jsonrpc": "2.0", "method": "session/cancel", "params": {"sessionId": channel.sid}})
            elif row.get("id") == 4:
                if "error" in row:
                    raise Error(row["error"]["message"])
                return row["result"]["stopReason"], said, asked, results

    def test_any_folder(self):
        p = self.pair
        self.assertIn(b"both ways", rejected(p.host, "--host", p.guest, "--share", "mirai", "agents", "allow"))
        self.assertIn(p.clientkey.encode(), rejected(p.host, "--host", "nobody", "agents", "allow"))
        output(p.host, "--host", p.clientkey, "agents", "allow")
        for provider in ("codex", "claude", "agy"):
            for name in ("first", "second tree"):
                with self.subTest(provider=provider, folder=name):
                    root = p.base / name
                    root.mkdir(exist_ok=True)
                    root.joinpath("seed").write_text("hello")
                    channel = self.open(provider, root)
                    stop, said, asked, results = self.turn(channel, "go")
                    self.assertEqual((stop, said, len(asked), len(results)), ("end_turn", "done", 3, 5))
                    self.assertEqual((root / (provider + ".copy")).read_text(), "hola ☀\n")
                    channel.close()
        self.assertFalse(list(Path(p.host["HOME"]).rglob("*.copy")))
        with self.assertRaisesRegex(Error, "existing project folder"):
            self.open("codex", p.base / "missing")
        # A folder needs the way back, and this pairing does not have it.
        p.acp = [BINARY, *p.flags, "--share", "mirai", "acp"]
        with self.assertRaisesRegex(Error, "Pair both ways"):
            self.open("codex")

    def test_paths_and_environment(self):
        p = self.pair
        outside = p.base / "outside"
        outside.mkdir()
        outside.joinpath("secret").write_text("x")
        p.project.joinpath("out").symlink_to(outside)
        p.project.joinpath("long").write_text("line\n" * 120000)
        channel = self.open("codex")
        results = self.turn(channel, "links")[3]
        self.assertEqual([p.name for p in outside.iterdir()], ["secret"])
        self.assertEqual(results[4], ("completed", [{"type": "text", "text": "line\n"}]))
        self.assertIn("offset", results[5][1][0]["text"])
        self.turn(channel, "environment")
        text = p.project.joinpath("environment").read_text()
        self.assertIn("HOME=", text)
        self.assertNotRegex(text, "ECO_|PRIVATE")

    def test_images(self):
        block = {"type": "image", "data": PNG, "mimeType": "image/png"}
        for provider in ("codex", "claude", "agy"):
            with self.subTest(provider=provider):
                channel = self.open(provider)
                self.assertTrue(channel.capabilities["promptCapabilities"]["image"])
                _, said, asked, results = self.turn(channel, "see", [block, block])
                self.assertEqual((said, asked), ("saw [True, True, True]", []))
                self.assertEqual([r[0] for r in results], ["completed", "failed"])
                self.assertEqual(results[0][1][1], block)
                self.assertEqual(self.turn(channel, "", [block])[1], "done")
                for bad in ({**block, "mimeType": "image/svg+xml"}, {**block, "data": "bm90IGFuIGltYWdl"},
                            {**block, "data": "%"}, {"type": "audio"}):
                    with self.assertRaises(Error):
                        self.turn(channel, "see", [bad])
        # Those that Antigravity looked at do not stay on its computer.
        self.assertFalse(list(self.pair.base.rglob("img_*")))

    def choose(self, channel, option, value):
        """Change an option as T3 Code does, and return all of them by name."""
        channel.write({"jsonrpc": "2.0", "id": 5, "method": "session/set_config_option",
                       "params": {"sessionId": channel.sid, "configId": option, "value": value}})
        row = channel.next(5)
        if "error" in row:
            raise Error(row["error"]["message"])
        return {o["id"]: o for o in row["result"]["configOptions"]}

    def test_effort(self):
        levels = {"codex": ["low", "medium", "high", "xhigh"], "claude": ["low", "medium", "high", "xhigh", "max"],
                  "agy": ["low", "high"]}
        # What each CLI is told: Codex goes back to the usual effort by its name, and Antigravity has a model for each.
        told = {"codex": ("gpt-test high", "gpt-test low", "gpt-test medium"),
                "claude": ("sonnet-test high", "sonnet-test low", "sonnet-test None"),
                "agy": ("gem-test-high None", "gem-test-low None", "gem-test None")}
        for provider in levels:
            with self.subTest(provider=provider):
                channel = self.open(provider)
                # Initial discovery already advertises effort on default and per model in _meta.
                initial = {o["id"]: o for o in channel.setup["configOptions"]}
                self.assertIn("effort", initial)
                listed = channel.setup["models"]["availableModels"]
                self.assertTrue(all("efforts" not in m for m in listed))
                advertised = [o["value"] for o in listed[-1]["_meta"]["reasoningEfforts"]]
                self.assertEqual(advertised, ["default", *levels[provider]])
                self.assertEqual(self.turn(channel, "PINEAPPLE")[1], "done")
                models = self.choose(channel, "model", "default")["model"]["options"]
                options = self.choose(channel, "model", models[-1]["value"])
                effort = options["effort"]
                self.assertEqual((effort["category"], effort["type"], effort["currentValue"], effort["configId"]),
                                 ("thought_level", "select", "default", "effort"))
                self.assertEqual([o["value"] for o in effort["options"]], ["default", *levels[provider]])
                for bad in ("turbo", "none", ""):
                    with self.assertRaisesRegex(Error, "does not take that effort"):
                        self.choose(channel, "effort", bad)
                for value, seen in zip(("high", "low", "default"), told[provider]):
                    self.assertEqual(self.choose(channel, "effort", value)["effort"]["currentValue"], value)
                    self.assertEqual(self.turn(channel, "effort")[1], seen)
                # A new process for another effort still knows the conversation.
                self.choose(channel, "effort", "high")
                self.assertEqual(self.turn(channel, "recall")[1], "remembers")
                channel.close()
        # A choice that T3 Code saved when each effort was a model.
        channel = self.open("agy")
        options = self.choose(channel, "model", "gem-test-low")
        self.assertEqual((options["model"]["currentValue"], options["effort"]["currentValue"]), ("gem-test", "low"))
        # The CLI takes an effort for its own choice of a model too.
        self.assertEqual(self.choose(channel, "model", "default")["effort"]["currentValue"], "low")
        self.assertEqual(self.turn(channel, "effort")[1], "None low")
        with self.assertRaisesRegex(Error, "Unknown model"):
            self.choose(channel, "model", "gem-test-max")
        with self.assertRaisesRegex(Error, "Only the model and its effort"):
            self.choose(channel, "mode", "x")

    def test_long_commands(self):
        for provider in ("codex", "claude", "agy"):
            with self.subTest(provider=provider):
                # Silence would end the session after two seconds here.
                results = self.turn(self.open(provider), "slow")[3]
                self.assertEqual(results[0], ("completed", [{"type": "text", "text": "late\n"}]))
                self.assertEqual(results[1][0], "failed")
                self.assertRegex(results[1][1][0]["text"], "Stopped after 1 s|timed out")
                self.assertIn("before", results[1][1][0]["text"])

    def test_cancel_command(self):
        p = self.pair
        channel = self.open("claude")
        self.turn(channel, "PINEAPPLE")
        started = time.monotonic()
        stop = self.turn(channel, "hang", cancel=lambda: wait_for(
            lambda: (p.project / "pid").exists() and (p.project / "pid").read_text().strip()))[0]
        self.assertEqual(stop, "cancelled")
        self.assertLess(time.monotonic() - started, 5)
        for name in ("pid", "parent"):
            pid = int((p.project / name).read_text())
            wait_for(lambda: subprocess.run(["ps", "-p", str(pid)], stdout=subprocess.DEVNULL).returncode)
        self.assertEqual(self.turn(channel, "recall")[1], "remembers")

    def test_cancel_while_reconnecting(self):
        p = self.pair
        channel = self.open("codex")
        self.turn(channel, "PINEAPPLE")
        p.reconnect()
        channel.write({"jsonrpc": "2.0", "id": 4, "method": "session/prompt",
                       "params": {"sessionId": channel.sid, "prompt": [{"type": "text", "text": "go"}]}})
        channel.write({"jsonrpc": "2.0", "method": "session/cancel", "params": {"sessionId": channel.sid}})
        self.assertEqual(channel.next(20)["result"]["stopReason"], "cancelled")
        time.sleep(1)
        self.assertFalse((p.project / "codex.txt").exists())
        self.assertEqual(p.wire.read_text().count('"text":"go"'), 0)
        self.assertEqual(self.turn(channel, "recall")[1], "remembers")

    def mcp(self):
        return {"name": "t3-code", "command": str(self.pair.test_bin / "mcp"),
                "args": ["--serve", "PRIVATE-ARGUMENT"], "env": [{"name": "MCP_TOKEN", "value": "PRIVATE-TOKEN"}]}

    def test_mcp_servers(self):
        p = self.pair
        broken = [{"name": "gone", "command": "/nonexistent/PRIVATE", "args": [], "env": []},
                  {"type": "sse", "name": "old", "url": "http://127.0.0.1/PRIVATE", "headers": []}]
        for provider in ("codex", "claude", "agy"):
            with self.subTest(provider=provider):
                channel = self.open(provider, servers=[self.mcp(), *broken])
                _, said, asked, results = self.turn(channel, "mcp")
                self.assertEqual((said, asked), ("done", ["t3-code · who", "t3-code · fails"]))
                self.assertEqual(results[0], ("completed", [
                    {"type": "text", "text": f"I am {p.project}"},
                    {"type": "image", "data": PNG, "mimeType": "image/png"}]))
                self.assertEqual(results[1], ("failed", [{"type": "text", "text": "It failed"}]))
                pid = (p.project / "mcp.pid").read_text()
                channel.write({"jsonrpc": "2.0", "id": 9, "method": "session/close",
                               "params": {"sessionId": channel.sid}})
                self.assertEqual(channel.next()["result"], {})
                self.assertTrue(subprocess.run(["ps", "-p", pid], stdout=subprocess.DEVNULL).returncode)
        stop = self.turn(self.open("codex", servers=[self.mcp()]), "mcp-hang", cancel=lambda: None)[0]
        self.assertEqual(stop, "cancelled")
        wire = p.wire.read_text()
        self.assertIn("mcp_t3-code_who", wire)
        self.assertNotRegex(wire, "PRIVATE|MCP_TOKEN|/bin/mcp|--serve")

    def test_mcp_over_http(self):
        seen = []

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_DELETE(self):
                seen.append("closed")
                self.send_response(204)
                self.end_headers()

            def do_POST(self):
                row = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                seen.append((self.headers["Authorization"], self.headers["Mcp-Session-Id"]))
                if "id" not in row:
                    self.send_response(202)
                    self.end_headers()
                    return
                result = {"initialize": {"protocolVersion": "2025-06-18"},
                          "tools/list": {"tools": [{"name": "echo", "inputSchema": {"type": "object"}}]},
                          "tools/call": {"content": [{"type": "text", "text": str(row["params"].get("arguments"))}]},
                          }[row["method"]]
                data = json.dumps({"jsonrpc": "2.0", "id": row["id"], "result": result})
                stream = row["method"] == "tools/call"
                if stream:
                    data = f'event: message\ndata: {{"method": "notifications/progress"}}\n\ndata: {data}\n\n'
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream" if stream else "application/json")
                self.send_header("Mcp-Session-Id", "abc")
                self.end_headers()
                self.wfile.write(data.encode())

        with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
            threading.Thread(target=server.serve_forever, daemon=True).start()
            channel = self.open("codex", servers=[{
                "type": "http", "name": "web", "url": f"http://127.0.0.1:{server.server_port}/PRIVATE-PATH",
                "headers": [{"name": "Authorization", "value": "PRIVATE-HEADER"}]}])
            results = self.turn(channel, "mcp-http")[3]
            self.assertEqual(results, [("completed", [{"type": "text", "text": "{'text': 'hi'}"}])])
            channel.close()
            wait_for(lambda: "closed" in seen)
            server.shutdown()
        self.assertEqual(seen[:2], [("PRIVATE-HEADER", None), ("PRIVATE-HEADER", "abc")])
        self.assertNotIn("PRIVATE", self.pair.wire.read_text())

    def test_resume(self):
        p = self.pair
        kept = Path(p.host["HOME"]) / "agent-sessions" / p.clientkey
        for provider in ("codex", "claude", "agy"):
            with self.subTest(provider=provider):
                first = self.open(provider)
                self.turn(first, "PINEAPPLE")
                # The connection between the computers drops in the middle of the conversation.
                p.reconnect()
                self.assertEqual(self.turn(first, "recall")[1], "remembers")
                first.close()
                again = self.open(provider, load=first.sid)
                self.assertTrue(again.capabilities["loadSession"])
                self.assertEqual(again.replayed, [
                    ("user_message_chunk", "PINEAPPLE"), ("agent_message_chunk", "done"),
                    ("user_message_chunk", "recall"), ("agent_message_chunk", "remembers")])
                self.assertEqual(self.turn(again, "recall")[1], "remembers")
                again.close()
                self.assertEqual(self.turn(self.open(provider), "recall")[1], "forgot")
                other = "claude" if provider == "codex" else "codex"
                for bad, agent in ((first.sid, other), ("0" * 32, provider), ("../" + first.sid, provider)):
                    with self.assertRaises(Error):
                        self.open(agent, load=bad)
        # Listing the models leaves nothing behind.
        self.open("claude").close()
        wait_for(lambda: all((d / "session.json").exists() for d in kept.iterdir()))
        self.assertEqual(kept.stat().st_mode & 0o777, 0o700)
        projects = Path(p.host["HOME"]) / ".claude/projects"
        self.assertTrue(list(projects.rglob("*.jsonl")))
        mine = projects / "mine/personal.jsonl"
        mine.parent.mkdir()
        mine.write_text("{}")
        p.revoke()
        self.assertFalse(kept.exists())
        self.assertEqual(list(projects.rglob("*")), [mine.parent, mine])
        p.allow()
        with self.assertRaisesRegex(Error, "not stored"):
            self.open("claude", load=first.sid)

    def test_lost_transcript(self):
        """Claude Code deletes old conversations by itself. Eco's copy continues them."""
        channel = self.open("claude")
        self.turn(channel, "PINEAPPLE")
        channel.close()
        shutil.rmtree(Path(self.pair.host["HOME"]) / ".claude")
        self.assertEqual(self.turn(self.open("claude", load=channel.sid), "recall")[1], "remembers")

    def test_t3_any_folder(self):
        p = self.pair
        t3 = p.base / "t3"
        (t3 / "userdata").mkdir(parents=True)
        env = dict(p.client, T3CODE_HOME=str(t3))
        self.assertIn("any project", output(env, *p.flags, "t3", "add"))
        entries = json.loads((t3 / "userdata/settings.json").read_text())["providerInstances"]
        self.assertEqual({k: v["config"]["commandArgs"] for k, v in entries.items()}, {
            f"eco-casa-{a}": ["--host", "casa", "acp", a] for a in ("codex", "claude", "agy")})
        output(env, *p.flags, "t3", "remove")
        self.assertFalse((Path(env["ECO_HOME"]) / "t3.conf").exists())


class SharedFolder(ClientSide):
    """The same tools through --share, which stays limited to one folder."""

    options = {"overrides": {"ECO_AGENT_BEAT": ".25"}, "tee": True}
    test_any_folder = test_paths_and_environment = test_mcp_over_http = None
    test_lost_transcript = test_t3_any_folder = test_cancel_command = None
    test_cancel_while_reconnecting = None

    def setUp(self):
        super().setUp()
        self.pair.acp = [BINARY, *self.pair.flags, "--share", "mirai", "acp"]

    def test_only_that_folder(self):
        output(self.pair.host, "--host", "mac", "--share", "mirai", "agents", "allow")
        with self.assertRaisesRegex(Error, "exact folder"):
            self.turn(self.open("codex", self.pair.base), "go")
        self.pair.acp = [BINARY, *self.pair.flags, "acp"]
        with self.assertRaisesRegex(Error, "different folder"):
            self.open("codex")


if __name__ == "__main__":
    unittest.main()
