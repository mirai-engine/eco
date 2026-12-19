#!/usr/bin/env python3
"""Two independent authenticated Eco listeners. No real logins or inference."""
from contextlib import ExitStack
from http.client import HTTPConnection
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import unittest
from urllib.parse import urlsplit

from extended_test import endpoint, port_for, wait_ready
from shares_test import selection, output, rejected
from smoke import BINARY, background, cli

sys.path.insert(0, str(Path(__file__).parent / "agents"))
from common import Child, Error


class Pair:
    def __init__(self, stack, overrides=None, rendezvous=False):
        base = Path(stack.enter_context(tempfile.TemporaryDirectory(prefix="eco-ag-", dir="/tmp"))).resolve()
        self.base = base
        self.project = base / "Project"
        self.project.mkdir()
        self.project.joinpath("seed").write_text("hello")
        self.test_bin = base / "bin"
        self.test_bin.mkdir()
        self.flags = ["--host", "casa"]
        self.acp = [BINARY, *self.flags, "--share", "mirai", "acp"]
        self.cli = {}
        for driver in ("codex", "claude", "agy"):
            exe = self.test_bin / driver
            shutil.copyfile(Path(__file__).parent / "agent_fixture.py", exe)
            exe.chmod(0o700)
            self.cli["ECO_AGENT_" + driver.upper()] = str(exe)
        self.cli.update(overrides or {})
        self.cli["ECO_AGENT_PYTHON"] = sys.executable

        def computer(alias):
            home = base / alias
            home.mkdir(mode=0o700)
            (home / "private").mkdir()
            env = dict(HOME=str(home), PATH=os.environ["PATH"], ECO_HOME=str(home), TMPDIR=str(base),
                       ECO_LAN="0", ECO_JOBS="", LANG="en_US.UTF-8", **self.cli)
            key = output(env, "keygen", home / "server.key").strip()
            return env, key

        self.client, self.clientkey = computer("mac")
        self.host, self.hostkey = computer("casa")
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

        def start(env, peer, mode):
            home = Path(env["HOME"])
            addr = endpoint(port_for())
            output(env, "trust", "add", home / "clients", peer)
            output(env, "access", "set", peer, "guest")
            if mode == "run":
                output(env, "share", "add", "mirai", self.project)
                output(env, "access", "grant", peer, "mirai", "rwx", "3600")
            p = stack.enter_context(background("serve", addr, home / "server.key", home / "clients",
                                               home / "private", mode, env=env))
            assert b"listening" in p.stderr.readline()
            return addr

        def connect(env, alias, addr, key, share=None):
            home = Path(env["HOME"])
            keyfile = home / "server.key"
            if not share:
                output(env, "host", "add", alias, addr, keyfile)
                output(env, "trust", "add", home / "servers", key, addr)
            flags = ["--host", alias] + (["--share", share] if share else [])
            spec = selection(env, *flags)
            proc = stack.enter_context(background("client", spec["socket"], addr, keyfile, key,
                                                  env=dict(env, ECO_SHARE=share or "")))
            wait_ready(Path(spec["socket"]), proc)

        mac = start(self.client, self.hostkey, "run")
        casa = start(self.host, self.clientkey, "read")
        if rendezvous:
            # Neither saved address can reach the listener without the coordinator.
            mac, casa = stale_address(), stale_address()
        connect(self.client, "casa", casa, self.hostkey)
        connect(self.host, "mac", mac, self.clientkey)
        connect(self.host, "mac", mac, self.clientkey, "mirai")

    def allow(self, *providers):
        output(self.host, "--host", "mac", "agents", "allow", *providers)

    def revoke(self):
        output(self.host, "--host", "mac", "agents", "revoke")


class Tests(unittest.TestCase):
    def setUp(self):
        stack = ExitStack()
        self.addCleanup(stack.close)
        self.pair = Pair(stack)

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
        self.prompt(channel, "go", reconnect=True)

    def test_revoke_active(self):
        p = self.pair
        p.allow()
        channel = self.session()
        p.revoke()
        # The connection was already established, the worker must be stopped.
        time.sleep(1)
        with self.assertRaisesRegex(Error, "channel|closed"):
            self.prompt(channel, "go")
        self.assertFalse((p.project / "codex.txt").exists())
        p.allow()
        self.prompt(channel, "go", reconnect=True)
        output(p.client, "access", "revoke", p.hostkey, "mirai")
        with self.assertRaisesRegex(Error, "Grant this guest"):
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
        self.assertIn("text", channel.next()["error"]["message"])
        with Child([*p.acp, "claude"], env=p.client) as denied:
            denied.write({"jsonrpc": "2.0", "id": 1, "method": "session/new",
                          "params": {"cwd": str(p.project), "mcpServers": []}})
            self.assertIn("not enabled", denied.next()["error"]["message"])

    def test_unconfirmed_isolation(self):
        with ExitStack() as stack:
            self.pair = Pair(stack, {"NO_ISOLATION": "1"})
            self.pair.allow("codex", "agy")
            for provider, message in (("codex", "isolatedDynamicTools"), ("agy", "strict permissions")):
                with self.assertRaisesRegex(Error, message):
                    self.prompt(self.session(provider), "go")
                self.assertFalse((self.pair.project / (provider + ".txt")).exists())

    def test_agy_refuses_native_actions(self):
        self.pair.allow("agy")
        with self.assertRaisesRegex(Error, "native tool"):
            self.prompt(self.session("agy"), "native")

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
        rejected(p.host, "--host", "mac", "agents", "allow")
        output(p.host, "access", "set", p.clientkey, "guest")
        self.assertNotIn("agents\t", output(p.host, "access", "list", p.clientkey))

    def test_coordinator_both_directions(self):
        with ExitStack() as stack:
            p = self.pair = Pair(stack, rendezvous=True)
            p.allow("codex")
            with self.session() as channel:
                self.prompt(channel, "go")
            self.assertEqual((p.project / "codex.copy").read_text(), "hola ☀\n")


if __name__ == "__main__":
    unittest.main()
