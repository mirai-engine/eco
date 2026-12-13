#!/usr/bin/env python3
"""Exercise interactive shells and shell-runner argv on isolated loopback connections."""
from contextlib import ExitStack
import os
from pathlib import Path
import pty
import select
import subprocess
import tempfile

from extended_test import endpoint, port_for, set_size, wait_ready
from shares_test import output, rejected, selection
from smoke import BINARY, background, cli


def interactive(env):
    master, slave = pty.openpty()
    try:
        set_size(slave, 29, 93)
        with subprocess.Popen([BINARY, "--host", "mac", "shell"], env=env, stdin=slave,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE) as shell:
            try:
                assert select.select([shell.stdout], [], [], 5)[0], "no shell prompt"
                os.write(master, b"stty size; cat marker; exit 23\n")
                out, err = shell.communicate(timeout=5)
                assert shell.returncode == 23 and not err, (out, err)
                assert b"29 93\r\n" in out and b"remote-root\r\n" in out, out
            finally:
                if shell.poll() is None:
                    shell.kill()
    finally:
        os.close(master)
        os.close(slave)


def main():
    with tempfile.TemporaryDirectory(prefix="eco-shell-", dir="/tmp") as tmp, ExitStack() as stack:
        base = Path(tmp)
        root, work = base / "root", base / "work"
        for folder in (root, work):
            folder.mkdir()
            (folder / "marker").write_text(f"remote-{folder.name}\n")
        clean = {k: v for k, v in os.environ.items() if not k.startswith("ECO_")}
        owner = dict(clean, ECO_HOME=str(base / "server"), HOME=str(root), ECO_JOBS="",
                     ECO_CONTROL_SOCKET=str(base / "ctl"), ENV="", BASH_ENV="")
        peer = output(owner, "keygen", base / "server.key").strip()
        client = dict(clean, ECO_HOME=str(base / "client"), ECO_PEER=peer)
        key = base / "client.key"
        public = output(client, "keygen", key).strip()
        output(owner, "trust", "add", base / "clients", public, "test")
        output(owner, "share", "add", "work", work)
        output(owner, "access", "set", public, "trusted")
        address = endpoint(port_for())
        server = stack.enter_context(background("serve", address, base / "server.key",
                                                base / "clients", root, "run", env=owner))
        assert b"listening" in server.stderr.readline()
        output(client, "host", "add", "mac", address, key)
        output(client, "use", "--default", "mac")
        selected = dict(client, ECO_HOST="mac")

        def connect(env):
            target = selection(env)
            path = Path(target["socket"])
            process = stack.enter_context(background("client", path, address, key, peer, env=env))
            wait_ready(path, process)

        connect(selected)
        host = ("--host", "mac")
        script = 'printf "%s\\n" "$0" "$#" "$@"; cat; printf problem >&2; exit 37'
        words = ["cmd name", "", "a b", "'quoted'", "$(echo test)", "line\nbreak", "*", "--host"]
        data = b"piped\x00bytes\n"
        result = cli(*host, "shell", "-c", script, *words, env=client, data=data, check=False)
        expected = "\n".join([words[0], str(len(words)-1), *words[1:], ""]).encode() + data
        actual = result.returncode, result.stdout, result.stderr
        assert actual == (37, expected, b"problem"), result
        assert output(client, *host, "-c", 'printf "%s" "$0"') == "sh"
        assert output(client, "shell", "-c", "cat marker") == "remote-root\n"
        runner = subprocess.run("cat marker; cat", shell=True, executable=BINARY, env=selected,
                                input=data, capture_output=True, timeout=5, check=True)
        assert runner.stdout == b"remote-root\n" + data and not runner.stderr, runner
        assert output(selected, "-c", "") == ""
        for flags in (("shell", "-lc"), ("-lc",)):
            login = output(selected, *flags, 'printf "%s:%s" "$0" "$1"', "login", "arg")
            assert login == "login:arg"
        for flag in ("-c", "-lc"):
            assert b"ECO_HOST" in rejected(client, flag, "echo unexpected")
            rejected(selected, flag)
        rejected(client, "--host", "missing", "shell", "-c", "echo unexpected")
        rejected(selected, "shell", "-i")
        interactive(client)

        output(owner, "access", "set", public, "guest")
        output(owner, "access", "grant", public, "work", "r")
        scoped = dict(selected, ECO_SHARE="work")
        connect(scoped)
        assert output(scoped, "read", "marker") == "remote-work\n"
        rejected(scoped, "-c", "cat marker")
        rejected(client, *host, "--share", "work", "shell", "-c", "cat marker")
    print("Remote interactive shell, shell argv, streams, host selection and policy passed")


if __name__ == "__main__":
    main()
