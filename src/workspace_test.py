#!/usr/bin/env python3
"""Sandbox workspaces that an invite makes, and the network that a folder has only when its owner opens it."""
from contextlib import ExitStack
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import unittest
import unittest.mock

from extended_test import endpoint, port_for, wait_ready
from shares_test import output, rejected, wait_for
from smoke import background, cli
from unattended_test import Lab

# One attempt, seen from inside of the sandbox. "waiting" is a connection that was let out and nobody answered yet.
PROBE = r"""
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>
// Leaves its command, its group and its session where the system lets it.
static int stay(int first) {
    if (first && fork()) return pause();
    if (fork()) _exit(0);
    setsid();
    for (int i = 0; i < 100; ++i) {
        close(open("beat", O_CREAT | O_WRONLY | O_TRUNC, 0600));
        usleep(100000);
    }
    return 0;
}
int main(int count, char **args) {
    if (!strcmp(args[1], "stay")) return stay(count > 2);
    union { struct sockaddr any; struct sockaddr_in v4; struct sockaddr_in6 v6; struct sockaddr_un local; } to = {0};
    socklen_t size = sizeof(to.v4);
    if (!strcmp(args[1], "local")) {
        to.local.sun_family = AF_UNIX;
        strncpy(to.local.sun_path, args[2], sizeof(to.local.sun_path) - 1);
        size = sizeof(to.local);
    } else if (inet_pton(AF_INET6, args[2], &to.v6.sin6_addr) == 1) {
        to.v6.sin6_family = AF_INET6;
        to.v6.sin6_port = htons(atoi(args[3]));
        size = sizeof(to.v6);
    } else {
        to.v4.sin_family = AF_INET;
        inet_pton(AF_INET, args[2], &to.v4.sin_addr);
        to.v4.sin_port = htons(atoi(args[3]));
    }
    int udp = !strcmp(args[1], "udp"), error = 0;
    int fd = socket(to.any.sa_family, udp ? SOCK_DGRAM : SOCK_STREAM, 0);
    if (fd < 0) error = errno;
    else if (!strcmp(args[1], "listen")) {
        if (bind(fd, &to.any, size) < 0 || listen(fd, 1) < 0) error = errno;
    } else if (udp) {
        if (sendto(fd, "x", 1, 0, &to.any, size) < 0) error = errno;
    } else {
        fcntl(fd, F_SETFL, O_NONBLOCK);
        if (connect(fd, &to.any, size) < 0) error = errno;
        struct pollfd wait = {.fd = fd, .events = POLLOUT};
        socklen_t length = sizeof(error);
        if (error == EINPROGRESS && poll(&wait, 1, 300) == 1) getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length);
    }
    puts(!error ? "open" : error == EPERM || error == EACCES ? "denied" : error == EINPROGRESS ? "waiting" : strerror(error));
}
"""
MAC = sys.platform == "darwin"
NOWHERE = "192.0.2.1", "9"  # RFC 5737: a connection there leaves this computer and meets nobody


def with_jobs(lab, env, mode, listen=Lab.listen):
    env.pop("ECO_JOBS")
    return listen(lab, env, mode)


class Workspaces(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.folder = tempfile.TemporaryDirectory(prefix="eco-probe-")
        cls.addClassCleanup(cls.folder.cleanup)
        cls.probe = Path(cls.folder.name) / "probe"
        source = cls.probe.with_suffix(".c")
        source.write_text(PROBE)
        subprocess.run(["cc", "-o", cls.probe, source], check=True)

    def setUp(self):
        stack = ExitStack()
        self.addCleanup(stack.close)
        with unittest.mock.patch.object(Lab, "listen", with_jobs):
            self.lab = Lab(stack)
        self.host = self.lab.host
        self.home = self.lab.base / "casa"

    def workspace(self, device, *args):
        """A device with its own workspace, how to reach it and where its files are."""
        env = self.lab.new(device)
        name, grant = self.lab.join(env, self.lab.invite("--workspace", *args, "--name", device, direct=True))
        self.assertEqual((name, grant[0]), ("casa", "workspace"))
        self.lab.daemon(env, "casa")
        return env, grant[1], self.home / "workspaces" / grant[1]

    def eco(self, env, *args, check=True, **options):
        return cli("--host", "casa", *args, env=env, check=check, timeout=30, **options)

    def sh(self, env, script, check=True):
        return self.eco(env, "run", "--sh", "--", script, check=check)

    def install(self, env):
        self.eco(env, "put", self.probe, "probe")
        self.sh(env, "chmod 700 probe")

    def attempt(self, env, *args):
        return self.eco(env, "run", "--", "./probe", *map(str, args)).stdout.decode().strip()

    def settled(self, env, row):
        """Until a new link has what the owner changed. The one of before ends with an error."""
        wait_for(lambda: self.eco(env, "shares", check=False).stdout.decode() == "\t".join(row) + "\n")

    def shares(self):
        return {row.split("\t")[1]: row.split("\t")[2:] for row in output(self.host, "share", "list").splitlines()}

    def test_an_invite_makes_an_empty_one(self):
        before = self.shares()
        code = self.lab.invite("--workspace", "--name", "ana", "--for", "12h", direct=True)
        row = output(self.host, "invite", "list").rstrip("\n").split("\t")
        self.assertEqual(row[2:], ["ana", "workspace", "workspace-" + row[0], "rwx", "43200"])
        # Nothing exists for an invite that nobody used.
        self.assertFalse((self.home / "workspaces").exists())
        self.assertEqual(self.shares(), before)
        env = self.lab.new("mac")
        self.assertEqual(self.lab.join(env, code), ("casa", row[3:]))
        name = row[4]
        folder = self.home / "workspaces" / name
        self.assertEqual(self.shares(), {**before, name: [str(folder), "rwx", "3600", "workspace"]})
        self.assertEqual([p.stat().st_mode & 0o777 for p in (folder, folder.parent)], [0o700, 0o700])
        self.assertEqual(list(folder.iterdir()), [])
        # To ask again for a lost answer makes no other one.
        self.assertEqual(self.lab.join(env, code)[1], row[3:])
        self.assertEqual([p.name for p in folder.parent.iterdir()], [name])

        # The invite chose the folder on this side too.
        self.assertIn("\t" + name + "\n", output(env, "host", "list"))
        self.lab.daemon(env, "casa")
        self.assertRegex(output(env, "--host", "casa", "shares"), rf"^{name}\trwx\t43[12]\d\d\n$")
        self.eco(env, "write", "main.sh", data=b"echo built > out; cat out")
        self.assertEqual(self.sh(env, ". ./main.sh").stdout, b"built\n")
        self.assertEqual(self.eco(env, "read", "out").stdout, b"built\n")
        self.assertEqual((folder / "out").read_text(), "built\n")
        self.sh(env, """mkdir -p app/src && cd app/src && git init -q . && echo a > a && git add a &&
            git -c user.name=a -c user.email=a commit -qm a && test "$(git log --oneline | wc -l)" -eq 1""")

        # The rest of ECO_HOME and of the computer.
        key = self.lab.key_of(env)
        outside = [self.home / p for p in ("policy.conf", "server.key", "clients", "invites.conf", "private")]
        outside += [self.lab.project, Path("/etc/passwd"), Path(self.host["ECO_CONTROL_SOCKET"])]
        (folder / "link").symlink_to(self.home / "policy.conf")
        for path in (*outside, "../../policy.conf", "link"):
            self.assertNotEqual(self.sh(env, f"ls -l '{path}/' || cat '{path}'", check=False).returncode, 0, path)
            self.assertNotEqual(self.sh(env, f"echo no >> '{path}'", check=False).returncode, 0, path)
        for path in ("../../policy.conf", "link", str(self.home / "policy.conf")):
            rejected(env, "--host", "casa", "read", path)
        rejected(env, "--host", "casa", "desktop", "info")
        rejected(env, "--host", "casa", "tunnel", endpoint(port_for()), "127.0.0.1:22")
        for args in (("share", "preset", name, "rwxt", "0"), ("access", "grant", key, name, "rt"),
                     ("access", "grant", key, name, "rv")):
            rejected(self.host, *args)
        self.assertEqual(self.shares()[name][1:], ["rwx", "3600", "workspace"])

    def test_each_device_has_its_own(self):
        ana, first, ana_files = self.workspace("ana")
        eva, second, eva_files = self.workspace("eva")
        self.assertNotEqual(first, second)
        self.sh(ana, "echo secret > note")
        self.assertNotEqual(self.sh(eva, f"cat '{ana_files}/note' ../{first}/note", check=False).returncode, 0)
        self.assertNotIn(first, output(eva, "--host", "casa", "shares"))
        self.assertEqual(list(eva_files.iterdir()), [])

    def test_revoking_keeps_the_files_and_removing_deletes_them(self):
        env, name, folder = self.workspace("ana")
        key = self.lab.key_of(env)
        beat = "while :; do date > beat; sleep 0.1; done"
        self.eco(env, "start", "--sh", "--", beat)
        wait_for((folder / "beat").exists)
        output(self.host, "access", "revoke", key, name)
        rejected(env, "--host", "casa", "list", ".")
        def still():
            last = (folder / "beat").stat().st_mtime_ns
            time.sleep(0.4)
            return (folder / "beat").stat().st_mtime_ns == last
        wait_for(still)
        self.assertIn(name, self.shares())

        # What a guest can do to be in the way: running programs, closed permissions, links to outside and depth.
        output(self.host, "access", "grant", key, name, "rwx")
        self.settled(env, (name, "rwx", "0"))
        kept = self.lab.project / "kept"
        kept.mkdir()
        (kept / "file").write_text("mine")
        self.sh(env, f"""ln -s '{kept}' folder; ln -s '{kept}/file' file; ln -s nowhere broken; mkfifo pipe
            mkdir -p shut/in read && echo x > shut/in/x && echo x > read/x && chmod 000 shut/in/x shut/in shut && chmod 500 read
            i=0; while [ $i -lt 1500 ]; do : > "many $i"; i=$((i+1)); done
            i=0; while [ $i -lt 60 ]; do mkdir d && cd d; i=$((i+1)); done; echo x > x""")
        self.assertTrue(folder.joinpath(*"d" * 60, "x").exists())
        if MAC:
            self.sh(env, "mkdir fixed; echo x > fixed/x; chmod 000 fixed/x; chflags uchg fixed/x fixed")
        self.eco(env, "start", "--sh", "--", beat)
        output(self.host, "share", "remove", name)
        self.assertEqual(list(folder.parent.iterdir()), [])
        self.assertEqual((kept / "file").read_text(), "mine")
        self.assertNotIn(name, (self.home / "policy.conf").read_text())
        rejected(env, "--host", "casa", "list", ".")
        rejected(self.host, "share", "remove", name)
        # The folders of the owner are never deleted.
        output(self.host, "share", "remove", "docs")
        self.assertTrue((kept / "file").exists())

    def test_what_cannot_be_deleted_is_told(self):
        env, name, folder = self.workspace("ana")
        self.sh(env, "i=0; while [ $i -lt 120 ]; do mkdir d && cd d; i=$((i+1)); done; echo x > x")
        error = rejected(self.host, "share", "remove", name)
        self.assertIn(f"nobody has access any more, but files remain in {folder}", error.decode())
        self.assertNotIn(name, self.shares())
        rejected(env, "--host", "casa", "list", ".")
        shutil.rmtree(folder)

    def test_a_failure_gives_nothing(self):
        blocked = self.home / "workspaces"
        blocked.write_text("not a directory")
        env = self.lab.new("mac")
        code = self.lab.invite("--workspace", direct=True)
        policy = (self.home / "policy.conf").read_bytes()
        self.lab.refused(env, code, "cannot save the pairing")
        self.assertEqual((self.home / "policy.conf").read_bytes(), policy)
        blocked.unlink()
        self.assertEqual(self.lab.join(env, code)[1][0], "workspace")
        for args in (("--workspace", "rwt"), ("--workspace", "v"), ("--workspace", "rr"), ("--workspace", "--full")):
            rejected(self.host, "invite", "create", *args)

    def test_nothing_outlives_its_command(self):
        env, _, folder = self.workspace("ana")
        self.install(env)
        beat = folder / "beat"
        def ended():
            if not beat.exists(): return False
            last = beat.stat().st_mtime_ns
            time.sleep(0.4)
            return beat.stat().st_mtime_ns == last
        for start in (("run",), ("start",), ("start", "--tty")):
            self.eco(env, *start, "--", "./probe", "stay")
            # Either it was gone before its first beat, or no other one follows.
            time.sleep(0.3)
            self.assertTrue(not beat.exists() or ended(), start)
            beat.unlink(missing_ok=True)
        job = self.eco(env, "start", "--", "./probe", "stay", "wait").stdout.decode().strip()
        wait_for(beat.exists)
        self.assertFalse(ended())
        self.eco(env, "kill", job)
        wait_for(ended)

    def outside_is_closed(self, env):
        for path in (self.home / "policy.conf", self.home / "server.key", self.lab.project / "secret", "/etc/passwd"):
            self.assertNotEqual(self.sh(env, f"cat '{path}'", check=False).returncode, 0, path)
        self.assertNotEqual(self.sh(env, f"ls '{self.home}'", check=False).returncode, 0)
        for path in (self.home / "added", self.lab.project / "added", self.home / "workspaces/added"):
            self.assertNotEqual(self.sh(env, f"echo no > '{path}'", check=False).returncode, 0, path)
            self.assertFalse(path.exists())

    def test_the_network_is_a_choice(self):
        (self.lab.project / "secret").write_text("mine")
        env, name, folder = self.workspace("ana")
        self.install(env)
        control = self.host["ECO_CONTROL_SOCKET"]
        everything = [("tcp", *NOWHERE), ("udp", *NOWHERE), ("tcp", "2001:db8::1", 9), ("listen", "127.0.0.1", 0),
                      ("listen", "0.0.0.0", 0), ("tcp", "127.0.0.1", 9), ("local", control)]
        for args in everything:
            self.assertEqual(self.attempt(env, *args), "denied", args)
        job = self.eco(env, "start", "--tty", "--", "./probe", "tcp", *NOWHERE).stdout.decode().strip()
        self.eco(env, "wait", job)
        self.assertIn("denied", output(env, "--host", "casa", "snapshot", job))
        self.outside_is_closed(env)

        # The owner opens it for this device. What runs there next has it, also as a job.
        output(self.host, "access", "grant", self.lab.key_of(env), name, "rwxn")
        self.settled(env, (name, "rwxn", "0"))
        for kind in ("tcp", "udp"):
            self.assertNotEqual(self.attempt(env, kind, *NOWHERE), "denied")
        for flags in ((), ("--tty",)):
            job = self.eco(env, "start", *flags, "--", "./probe", "tcp", *NOWHERE).stdout.decode().strip()
            self.eco(env, "wait", job)
            self.assertNotIn(b"denied", self.eco(env, "attach", job, "0", "0").stdout)
        self.outside_is_closed(env)
        for args in (("listen", "127.0.0.1", 0), ("listen", "0.0.0.0", 0), ("local", control)):
            self.assertEqual(self.attempt(env, *args), "denied", args)

        # Programs that listen on this computer. Linux has no rule for the address, so they stay in reach there.
        if MAC:
            with socket.socket() as own, socket.socket(socket.AF_INET6) as own6, \
                 socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as route:
                own6.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
                own.bind(("0.0.0.0", 0))
                own6.bind(("::", 0))
                for listener in (own, own6):
                    listener.listen()
                    listener.setblocking(False)
                port, port6 = own.getsockname()[1], own6.getsockname()[1]
                addresses = ["127.0.0.1", "0.0.0.0"]
                try:
                    route.connect((NOWHERE[0], 9))
                    addresses.append(route.getsockname()[0])
                except OSError:
                    pass  # Without a network this computer has no other address.
                for address in addresses:
                    for shown, at in ((address, port), ("::ffff:" + address, port)):
                        self.assertEqual(self.attempt(env, "tcp", shown, at), "denied", shown)
                        self.assertEqual(self.attempt(env, "udp", shown, at), "denied", shown)
                for address in ("::1", "::"):
                    self.assertEqual(self.attempt(env, "tcp", address, port6), "denied", address)
                for listener in (own, own6):
                    self.assertRaises(BlockingIOError, listener.accept)

        # Without it again, and in a folder that was shared by hand.
        output(self.host, "access", "grant", self.lab.key_of(env), name, "rwx")
        self.settled(env, (name, "rwx", "0"))
        self.assertEqual(self.attempt(env, "tcp", *NOWHERE), "denied")

    def test_https_and_git_work_with_it(self):
        try:
            socket.create_connection(("github.com", 443), 3).close()
        except OSError:
            self.skipTest("no internet here")
        env, _, folder = self.workspace("ana", "rwxn")
        self.assertEqual(self.sh(env, "curl -sS -m 15 -o /dev/null -w '%{http_code}' https://github.com").stdout, b"200")
        self.sh(env, "git clone -q --depth 1 https://github.com/octocat/Hello-World.git && cd Hello-World && git log -1 --oneline")
        self.assertTrue((folder / "Hello-World/README").exists())
        self.outside_is_closed(env)

    def test_signed_grants_and_devices_with_full_access(self):
        base = self.lab.base / "signed"
        root = base / "root"
        (root / "scope").mkdir(parents=True)
        shutil.copy(self.probe, root / "scope/probe")
        env = {k: v for k, v in os.environ.items() if not k.startswith("ECO_")} | {"ECO_HOME": str(base)}
        base.chmod(0o700)
        host, device = [output(env, "keygen", base / name).strip() for name in ("server.key", "device.key")]
        issuer = output(env, "issuer-keygen", base / "issuer").strip()
        output(env, "trust", "add", base / "clients", device)
        issue = lambda rights, scope: ("grant", base / "issuer", host, device, rights, "60", scope)
        self.assertIn(b"directory scope", rejected(env, *issue("rxn", ".")))
        with ExitStack() as stack:
            address = endpoint(port_for())
            server = stack.enter_context(background("serve", address, base / "server.key", base / "clients", root, "run",
                                                    issuer, env=env))
            self.assertIn(b"listening", server.stderr.readline())
            for rights, denied in (("rx", True), ("rxn", False)):
                scoped = dict(env, ECO_SOCKET=str(base / rights), ECO_CAPABILITY=output(env, *issue(rights, "scope")).strip())
                client = stack.enter_context(background("client", base / rights, address, base / "device.key", host, env=scoped))
                wait_ready(base / rights, client)
                probe = lambda: cli("run", "--", "./probe", "tcp", *NOWHERE, env=scoped).stdout == b"denied\n"
                self.assertEqual(probe(), denied)
                job = output(scoped, "start", "--", "./probe", "tcp", *NOWHERE).strip()
                self.assertEqual(cli("attach", job, env=scoped).stdout == b"denied\n", denied)

        # Full access that selects a folder gets its sandbox, with a network only when that folder has one.
        env, name, _ = self.workspace("ana")
        self.install(env)
        output(self.host, "access", "set", self.lab.key_of(env), "trusted")
        output(self.host, "share", "remove", "docs")
        for rights, shown in (("rwx", "rwxvg"), ("rwxn", "rwxvgn")):
            output(self.host, "share", "preset", name, rights, "0")
            self.settled(env, (name, shown, "0"))
            self.assertEqual(self.attempt(env, "tcp", *NOWHERE) == "denied", rights == "rwx")


if __name__ == "__main__":
    unittest.main()
