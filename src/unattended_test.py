#!/usr/bin/env python3
"""Invites that pair a computer while nobody is at the other one, over a real coordinator on loopback.

The coordinator never hears of the computers that are invited: no test adds them to its trust store."""
import base64
from contextlib import ExitStack
import json
from pathlib import Path
import re
import time
import unittest

from agents_test import ClientSide, Pair
from extended_test import endpoint, port_for, wait_ready
from path_emulator import Emulator
from relay_test import listening
from shares_test import output, rejected, selection, wait_for
from smoke import BINARY, background, cli


class Lab(Pair):
    """casa makes the invites. The coordinator trusts casa and nobody else."""

    def __init__(self, stack, nat=False, mode="run"):
        self.stack, self.nats, self.mode = stack, None, mode
        self.prepare(stack)
        self.host, self.hostkey = self.computer("casa")
        self.hub, self.hubkey = self.computer("hub")
        self.peers = self.base / "peers"
        output(self.hub, "trust", "add", self.peers, self.hostkey)
        self.relay = self.friend_relay = endpoint(port_for())
        stack.enter_context(listening(self.hub, "relay", self.relay, self.base / "hub/server.key", self.peers))
        if nat:
            # Nothing gets through between the two, so all of it goes by the coordinator.
            self.nats = stack.enter_context(Emulator(int(self.relay.split(":")[1]), "nat", ("symmetric",), rate=50, delay=5))
            self.friend_relay, self.relay = map(endpoint, self.nats.ports)
        output(self.host, "relay", "set", self.relay, self.hubkey)
        self.guest = "mac"
        self.serve()

    def serve(self):
        output(self.host, "share", "add", "docs", self.project)
        self.address = self.listen(self.host, self.mode)

    def listen(self, env, mode="run"):
        home, address = Path(env["HOME"]), endpoint(port_for())
        process = self.stack.enter_context(background("serve", address, home / "server.key", home / "clients",
                                                      home / "private", mode, env=env))
        assert b"listening" in process.stderr.readline()
        return address

    def new(self, name):
        """A computer that never ran Eco: no key, no coordinator, nobody paired."""
        env, _ = self.computer(name)
        (Path(env["HOME"]) / "server.key").unlink()
        return env

    def invite(self, *args, env=None, direct=False):
        # Without the control endpoint it does not know its own address, and the coordinator is the only way.
        env = env or self.host
        hidden = {} if direct else {"ECO_CONTROL_SOCKET": str(self.base / "nowhere/control")}
        code = output(dict(env, ECO_RELAY=self.friend_relay, ECO_RELAY_PEER=self.hubkey, **hidden), "invite", "create", *args)
        assert re.fullmatch("eco-invite-1:[A-Za-z0-9_-]{100,300}\n", code), code
        return code.strip()

    def join(self, env, code, *args):
        """As Eco Control does it, with the code on stdin."""
        rows = cli("invite", "join", "-", *args, env=env, data=code.encode() + b"\n", timeout=30).stdout.decode()
        paired, grant = rows.splitlines()
        assert paired.split("\t")[0::2] == ["paired", self.hostkey], rows
        return paired.split("\t")[1], grant.split("\t")

    def refused(self, env, code, reason, *args):
        before = output(self.host, "trust", "list", self.base / "casa/clients"), output(self.host, "access", "list")
        result = cli("invite", "join", code, *args, env=env, check=False, timeout=30)
        assert result.returncode and not result.stdout and reason in result.stderr.decode(), (reason, result)
        assert before == (output(self.host, "trust", "list", self.base / "casa/clients"), output(self.host, "access", "list"))
        assert output(env, "host", "list") == "", "a refused invite left a computer behind"
        assert output(env, "relay", "status") == "off\n", "a refused invite changed the coordinator"

    def daemon(self, env, name, *flags):
        spec = selection(env, "--host", name, *flags)
        key = next(r for r in output(env, "host", "list").splitlines() if r.startswith(name + "\t")).split("\t")[2]
        process = self.stack.enter_context(background("client", spec["socket"], spec["addr"], key, spec["peer"],
                                                      env=dict(env, ECO_HOST=name, ECO_SHARE=spec["share"])))
        wait_ready(Path(spec["socket"]), process)
        return process

    def key_of(self, env):
        return cli("--host", "casa", "--pc", "whoami", env=env).stdout.decode().split("identity\t")[1].split("\n")[0]


class Unattended(unittest.TestCase):
    def lab(self, **options):
        stack = ExitStack()
        self.addCleanup(stack.close)
        return Lab(stack, **options)

    def acp(self, lab, env, provider="claude"):
        """A whole conversation, with files and commands in a folder of the invited computer."""
        case = ClientSide()
        self.addCleanup(case.doCleanups)
        case.pair = lab
        lab.client, lab.acp = env, [BINARY, "--host", "casa", "acp"]
        root = Path(env["HOME"]) / "any folder"
        root.mkdir(exist_ok=True)
        root.joinpath("seed").write_text("hello")
        channel = case.open(provider, root)
        stop, said, asked, results = case.turn(channel, "go")
        self.assertEqual((stop, said, len(asked), len(results)), ("end_turn", "done", 3, 5))
        self.assertEqual((root / (provider + ".copy")).read_text(), "hola ☀\n")
        channel.close()

    def test_agents_through_a_coordinator_that_does_not_know_them(self):
        lab = self.lab(mode="read")
        trusted = lab.peers.read_bytes()
        code = lab.invite("--name", "tomas")
        row = output(lab.host, "invite", "list").rstrip("\n").split("\t")
        self.assertEqual(row[2:], ["tomas", "agents", "codex,claude,agy", "usage", "604800"])
        self.assertTrue(86390 < int(row[1]) <= 86400)
        kept = (lab.base / "casa/invites.conf").read_text()
        self.assertEqual((lab.base / "casa/invites.conf").stat().st_mode & 0o777, 0o600)

        friend = lab.new("mac")
        name, grant = lab.join(friend, code)
        self.assertEqual((name, grant), ("casa", ["agents", "codex,claude,agy", "usage", "604800"]))
        self.assertEqual(output(friend, "relay", "status"), f"{lab.friend_relay}\t{lab.hubkey}\n")
        self.assertEqual(lab.peers.read_bytes(), trusted, "the trust store of the coordinator is its owner's")
        self.assertEqual(output(lab.host, "invite", "list"), "")
        self.assertEqual(output(lab.host, "control", "pending"), "none\n")

        # The name that the owner chose, and only what the invite says.
        key = lab.key_of(friend)
        self.assertIn(f"{key}\ttomas\t", output(lab.host, "trust", "list", lab.base / "casa/clients"))
        policy = output(lab.host, "access", "list", key).splitlines()
        self.assertEqual(policy[0], f"peer\t{key}\tguest")
        agents = policy[1].split("\t")
        self.assertEqual(agents[:1] + agents[4:6] + agents[7:], ["agents", "codex,claude,agy", "", "usage"])
        self.assertTrue(604700 < int(agents[6]) - time.time() <= 604800)
        self.assertEqual(len(policy), 2)
        # Nothing on the disk of either opens the invite.
        token = base64.urlsafe_b64decode(code.split(":")[1] + "==")[1:17]
        for path in (*Path(lab.host["HOME"]).rglob("*"), *Path(friend["HOME"]).rglob("*")):
            if path.is_file():
                data = path.read_bytes()
                self.assertFalse(token in data or token.hex().encode() in data or code.encode() in data, path)
        self.assertNotIn(token.hex(), kept)

        lab.daemon(friend, "casa")
        self.assertIn("--agents\tcodex,claude,agy\t", output(friend, "--host", "casa", "--pc", "permissions"))
        for command in (("list", "."), ("run", "--", "/usr/bin/true"), ("desktop", "info")):
            rejected(friend, "--host", "casa", *command)
        self.acp(lab, friend)

        # What "Add to T3 Code" runs.
        t3 = lab.base / "t3"
        (t3 / "userdata").mkdir(parents=True)
        self.assertIn("any project", output(dict(friend, T3CODE_HOME=str(t3)), "--host", "casa", "t3", "add"))
        entries = json.loads((t3 / "userdata/settings.json").read_text())["providerInstances"]
        self.assertEqual(sorted(entries), ["eco-casa-agy", "eco-casa-claude", "eco-casa-codex"])

    def test_by_the_relay_when_nothing_else_gets_through(self):
        lab = self.lab(nat=True)
        friend = lab.new("mac")
        self.assertEqual(lab.join(friend, lab.invite("--agents", "claude", "--no-usage", "--for", "12h"))[1],
                         ["agents", "claude", "no-usage", "43200"])
        self.assertEqual(lab.nats.stats()["direct"], 0)
        self.assertIn("casa\t192.0.2.", output(friend, "host", "list"))
        lab.daemon(friend, "casa")
        self.assertEqual(output(friend, "--host", "casa", "--pc", "route").split("\t")[0], "relay")
        self.acp(lab, friend)

    def test_one_computer_uses_it_once(self):
        lab = self.lab()
        first, second = lab.new("one"), lab.new("two")
        code = lab.invite(direct=True)
        lab.join(first, "  eco://invite/" + code.split(":")[1] + "  ")
        lab.refused(second, code, "already used, expired or was withdrawn")
        # The one that used it may lose the answer and ask again. That gives nothing more.
        before = output(lab.host, "access", "list")
        self.assertEqual(lab.join(first, code)[0], "casa")
        self.assertEqual(output(lab.host, "access", "list"), before)
        self.assertEqual(output(first, "host", "list").count("\n"), 1)
        store = lab.base / "casa/invites.conf"
        lines = store.read_text().splitlines()
        used = lines[1].split("\t")
        used[-1] = str(int(used[-1]) - 61)
        store.write_text("\n".join([lines[0], "\t".join(used), *lines[2:]]) + "\n")
        self.assertIn("already used", self.failure(lab, first, code))
        # Nor does it give back what the owner took away.
        third = lab.new("three")
        code = lab.invite(direct=True)
        lab.join(third, code)
        output(lab.host, "trust", "revoke", lab.base / "casa/clients", lab.key_of(third))
        self.assertIn("already used", self.failure(lab, third, code))

    def failure(self, lab, env, code):
        result = cli("invite", "join", code, env=env, check=False, timeout=30)
        self.assertTrue(result.returncode and not result.stdout, result)
        return result.stderr.decode()

    def test_expired_withdrawn_and_forged(self):
        lab = self.lab()
        friend = lab.new("mac")
        short = lab.invite("--expires", "1", direct=True)
        time.sleep(1.1)
        lab.refused(friend, short, "expired")
        code = lab.invite("--name", "ana", direct=True)
        self.assertEqual(len(output(lab.host, "invite", "list").splitlines()), 1)
        rejected(lab.host, "invite", "revoke", "0" * 12)
        output(lab.host, "invite", "revoke", output(lab.host, "invite", "list").split("\t")[0])
        self.assertEqual(output(lab.host, "invite", "list"), "")
        lab.refused(friend, code, "was withdrawn")
        # A code that was cut or changed is not one.
        good = lab.invite(direct=True)
        for bad in (good[:-1], good[:-5], good[:40] + ("A" if good[40] != "A" else "B") + good[41:], good + "AAAA",
                    good.replace("-1:", "-2:")):
            lab.refused(friend, bad, "not a whole Eco invite")
        # The invite of another computer, whose secret this one does not know.
        store = lab.base / "casa/invites.conf"
        text = store.read_text()
        proof, tag = text.splitlines()[1].split("\t")[1:3]
        flip = lambda digest: ("0" if digest[0] != "0" else "1") + digest[1:]
        store.write_text(text.replace(proof, flip(proof)))
        lab.refused(friend, good, "was withdrawn")
        relayed = lab.invite()
        text = store.read_text()
        tag = text.splitlines()[-1].split("\t")[2]
        store.write_text(text.replace(tag, flip(tag)))
        time.sleep(1.2)  # The coordinator hears of the changed one, and never of the first.
        lab.refused(friend, relayed, "coordinator does not know this invite")
        store.write_text(text)
        time.sleep(1.2)
        self.assertEqual(lab.join(friend, relayed)[0], "casa")

    def test_folder_and_full_access(self):
        lab = self.lab()
        rejected(lab.host, "invite", "create", "--share", "missing", "rw")
        rejected(lab.host, "invite", "create", "--share", "docs", "v")
        rejected(lab.host, "invite", "create", "--full", "--share", "docs", "r")
        rejected(lab.host, "invite", "create", "--agents", "bash")
        friend = lab.new("mac")
        self.assertEqual(lab.join(friend, lab.invite("--share", "docs", "rw", "--for", "1d"), "office"),
                         ("office", ["share", "docs", "rw", "86400"]))
        lab.daemon(friend, "office")
        self.assertEqual(output(friend, "--host", "office", "read", "seed"), "hello")
        rejected(friend, "--host", "office", "run", "--", "/usr/bin/true")
        rejected(friend, "--host", "office", "--pc", "list", ".")
        # A device that is here already gets no more than its owner can take back, nor loses what it has.
        code = lab.invite("--full", "--for", "12h")
        self.assertIn("already paired there", self.failure(lab, friend, code))
        self.assertEqual(len(output(lab.host, "invite", "list").splitlines()), 1)
        other = lab.new("full")
        self.assertEqual(lab.join(other, code), ("casa", ["full", "", "", "43200"]))
        lab.daemon(other, "casa")
        self.assertEqual(output(other, "--host", "casa", "-c", "printf ran"), "ran")
        rows = output(lab.host, "trust", "list", lab.base / "casa/clients").splitlines()
        ends = int(next(r for r in rows if "\tfull\t" in r).split("\t")[3])
        self.assertTrue(43100 < ends - time.time() <= 43200)

    def test_only_who_the_coordinator_trusts_brings_others(self):
        lab = self.lab()
        friend = lab.new("mac")
        lab.join(friend, lab.invite())
        output(friend, "keygen", Path(friend["HOME"]) / "server.key")
        lab.hostkey, own = output(friend, "identity").strip(), lab.hostkey
        lab.listen(friend)
        self.assertIn("coordinator does not know", self.failure(lab, lab.new("third"), lab.invite(env=friend)))
        lab.hostkey = own
        # Without the owner's trust the coordinator forgets the device too.
        lab.daemon(friend, "casa")
        self.assertEqual(output(friend, "--host", "casa", "--pc", "ping"), "pong\n")
        output(lab.host, "trust", "revoke", lab.base / "casa/clients", lab.key_of(friend))
        wait_for(lambda: cli("--host", "casa", "--pc", "ping", env=friend, check=False).returncode, 5)

    def test_another_coordinator(self):
        lab = self.lab()
        friend, code = lab.new("mac"), lab.invite()
        output(friend, "relay", "set", "127.0.0.1:9", "11" * 32)
        self.assertIn("--replace-coordinator", self.failure(lab, friend, code))
        self.assertEqual(output(friend, "relay", "status"), "127.0.0.1:9\t" + "11" * 32 + "\n")
        self.assertEqual(lab.join(friend, code, "--replace-coordinator")[0], "casa")
        self.assertEqual(output(friend, "relay", "status"), f"{lab.friend_relay}\t{lab.hubkey}\n")

    def test_same_network_without_a_coordinator(self):
        lab = self.lab()
        output(lab.host, "relay", "clear")
        code = output(lab.host, "invite", "create", "--agents", "codex").strip()
        friend = lab.new("mac")
        self.assertEqual(lab.join(friend, code)[0], "casa")
        self.assertEqual(output(friend, "relay", "status"), "off\n")
        self.assertIn(b"this invite is from this computer", rejected(lab.host, "invite", "join", code))
        self.assertIn(b"nobody could reach this computer",
                      rejected(dict(lab.host, ECO_CONTROL_SOCKET=str(lab.base / "none/control")), "invite", "create"))


if __name__ == "__main__":
    unittest.main()
