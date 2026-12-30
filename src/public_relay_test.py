#!/usr/bin/env python3
"""The coordinator that serves everybody, as the one that Eco comes with does, on loopback: two computers that
nobody announced to it pair with a code and with an invite, also when nothing gets through between them."""
from contextlib import ExitStack
from pathlib import Path
import subprocess
import time
import unittest

from agents_test import Pair
from extended_test import endpoint, port_for
from path_emulator import Emulator
from relay_test import listening
from shares_test import output, wait_for
from smoke import BINARY, background, cli


class Lab(Pair):
    """casa and mac, each behind its NAT. The two only know the address and the key of the coordinator."""

    def __init__(self, stack, symmetric, **options):
        self.stack = stack
        self.prepare(stack)
        self.hub, key = self.computer("hub")
        address = endpoint(port_for())
        stack.enter_context(listening(dict(self.hub, **options), "relay", address, self.base / "hub/server.key"))
        flags = ("symmetric",) if symmetric else ()
        self.nats = stack.enter_context(Emulator(int(address.split(":")[1]), "nat", flags, rate=50, delay=5))
        self.computers = {}
        for name, port in zip(("casa", "mac"), self.nats.ports):
            env, _ = self.computer(name)
            output(env, "relay", "set", endpoint(port), key)
            self.listen(env)
            self.computers[name] = env

    def listen(self, env):
        home = Path(env["HOME"])
        process = self.stack.enter_context(background("serve", endpoint(port_for()), home / "server.key",
                                                      home / "clients", home / "private", "run", env=env))
        assert b"listening" in process.stderr.readline()

    def join(self, env, code):
        return subprocess.Popen([BINARY, "join"], env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, text=True)


class Public(unittest.TestCase):
    def lab(self, symmetric=False, **options):
        stack = ExitStack()
        self.addCleanup(stack.close)
        return Lab(stack, symmetric, **options)

    def pair(self, symmetric):
        lab = self.lab(symmetric)
        casa, mac = lab.computers.values()
        code = output(casa, "invite").split("\t")[1]
        time.sleep(1.2)  # The listener tells the coordinator within a second.
        joining = lab.join(mac, code)
        self.addCleanup(lambda: joining.poll() is None and joining.kill())
        joining.stdin.write(code + "\n")
        joining.stdin.flush()

        def pending():
            self.assertIsNone(joining.poll(), joining.poll() is not None and joining.communicate())
            return next((r for r in output(casa, "control", "pending").splitlines() if r.startswith("pending\t")), None)
        _, digits, _, _, _, ticket = wait_for(pending, 15).split("\t")
        self.assertEqual(digits, "known")
        self.assertIn("approve it on casa", joining.stdout.readline(), "there is no number to compare")
        output(casa, "control", "approve", f"{digits}@{ticket}", "both")
        out, error = joining.communicate(timeout=8)
        self.assertEqual(joining.returncode, 0, error)
        # Each reaches the other from then on, by the way that there is.
        for env, other in ((casa, "mac"), (mac, "casa")):
            self.assertIn(f"{other}\t", output(env, "host", "list"))
            key = output(env, "access", "list").split("\t")[1]
            output(env, "access", "set", key, "full")
        for env, other in ((casa, "mac"), (mac, "casa")):
            self.assertEqual(output(env, "--host", other, "-c", "printf $HOSTNAME"), other)
        # On loopback casa reaches the port of mac's listener, which no router would let through.
        self.assertEqual(output(mac, "--host", "casa", "route").split("\t")[0], "relay" if symmetric else "udp")
        return lab

    def test_a_code_between_two_networks(self):
        self.pair(False)

    def test_a_code_when_nothing_gets_through(self):
        self.pair(True)

    def test_a_wrong_code(self):
        lab = self.lab()
        casa, mac = lab.computers.values()
        code = output(casa, "invite").split("\t")[1]
        time.sleep(1.2)
        wrong = code[:-1] + ("A" if code[-1] != "A" else "B")
        result = cli("join", env=mac, data=wrong.encode() + b"\n", check=False, timeout=20)
        self.assertIn(b"code not found", result.stderr)
        self.assertEqual(output(casa, "control", "pending"), "none\n")

    def test_an_invite_and_what_is_left_of_it(self):
        lab = self.lab(True)
        casa, mac = lab.computers.values()
        code = output(dict(casa, ECO_RELAY=endpoint(lab.nats.ports[1]), ECO_RELAY_PEER=output(lab.hub, "identity").strip(),
                           ECO_CONTROL_SOCKET=str(lab.base / "none")), "invite", "create", "--full").strip()
        time.sleep(1.2)
        self.assertTrue(cli("invite", "join", "-", env=mac, data=code.encode() + b"\n", timeout=30).stdout.startswith(b"paired\tcasa\t"))
        self.assertEqual(output(mac, "--host", "casa", "-c", "printf yes"), "yes")
        other, _ = lab.computer("other")
        time.sleep(1.2)
        refused = cli("invite", "join", "-", env=other, data=code.encode() + b"\n", check=False, timeout=30)
        self.assertIn(b"the coordinator does not know this invite", refused.stderr)

    def test_the_day_ends(self):
        lab = self.lab(True, ECO_RELAY_DAY="1")
        casa, mac = lab.computers.values()
        code = output(dict(casa, ECO_RELAY=endpoint(lab.nats.ports[1]), ECO_RELAY_PEER=output(lab.hub, "identity").strip(),
                           ECO_CONTROL_SOCKET=str(lab.base / "none")), "invite", "create", "--full").strip()
        time.sleep(1.2)
        cli("invite", "join", "-", env=mac, data=code.encode() + b"\n", timeout=30)
        # An eighth of it is for each address, which here is one for the two.
        result = cli("--host", "casa", "-c", "head -c 400000 /dev/zero", env=mac, check=False, timeout=40)
        self.assertNotEqual(result.returncode, 0)
        self.assertLess(len(result.stdout), 128 << 10)


if __name__ == "__main__":
    unittest.main()
