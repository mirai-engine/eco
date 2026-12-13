#!/usr/bin/env python3
"""Integration coverage for persistent PTY jobs: start --tty, interactive attach and snapshot."""
from contextlib import ExitStack
import base64
import json
import os
from pathlib import Path
import pty
import re
import select
import signal
import subprocess
import tempfile
import time

from smoke import BINARY, background, cli
from extended_test import endpoint, port_for, set_size, wait_ready

SCRIPT = r"""
printf '\033[2J\033[H\033[1;32mready\033[0m %s\n' "$(stty size)"
while IFS= read -r line; do
    printf 'got:\033[7m%s\033[0m size:%s\n' "$line" "$(stty size)"
    [ "$line" = quit ] && exit 3
done
"""


class Attached:
    """`eco attach ID` on a local pseudo-terminal of the given size."""

    def __init__(self, job, env, rows, cols):
        self.master, slave = pty.openpty()
        set_size(slave, rows, cols)
        self.process = subprocess.Popen([BINARY, "attach", job], env=env, stdin=slave, stdout=slave,
                                        stderr=slave, start_new_session=True)
        os.close(slave)
        self.output = b""

    def expect(self, pattern, timeout=6):
        deadline = time.monotonic() + timeout
        while not re.search(pattern, self.output):
            left = deadline - time.monotonic()
            assert left > 0, (pattern, self.output)
            ready, _, _ = select.select([self.master], [], [], left)
            if ready:
                try:
                    chunk = os.read(self.master, 65536)
                except OSError:
                    chunk = b""
                assert chunk, (pattern, self.output)
                self.output += chunk
        return self.output

    def write(self, data):
        os.write(self.master, data)

    def resize(self, rows, cols):
        set_size(self.master, rows, cols)

    def wait(self, timeout=6):
        deadline = time.monotonic() + timeout
        while self.process.poll() is None and time.monotonic() < deadline:
            ready, _, _ = select.select([self.master], [], [], 0.05)
            if ready:
                try:
                    self.output += os.read(self.master, 65536)
                except OSError:
                    pass
        assert self.process.poll() is not None, self.output
        return self.process.returncode

    def close(self):
        if self.process.poll() is None:
            self.process.kill()
            self.process.wait(timeout=3)
        os.close(self.master)


def snapshot(job, env):
    result = cli("snapshot", job, env=env)
    assert b"\x1b" not in result.stdout, result.stdout
    header, *lines = result.stdout.decode().split("\n")
    fields = dict(field.split("=", 1) for field in header.split())
    return fields, lines[:-1]


def wait_snapshot(job, env, predicate, timeout=6):
    deadline = time.monotonic() + timeout
    while True:
        fields, lines = snapshot(job, env)
        if predicate(fields, lines):
            return fields, lines
        assert time.monotonic() < deadline, (fields, lines)
        time.sleep(0.05)


def start_daemons(stack, base, root, port, server_secret, client_secret, server_key, env, name):
    server = stack.enter_context(background("serve", endpoint(port), server_secret, base / "clients", root,
                                            "run", env=env))
    assert b"listening" in server.stderr.readline()
    local = base / name
    client = stack.enter_context(background("client", local, endpoint(port), client_secret, server_key))
    wait_ready(local, client)
    return {**env, "ECO_SOCKET": str(local)}, server


def main():
    with tempfile.TemporaryDirectory(prefix="eco-", dir="/tmp") as directory:
        base = Path(directory)
        root, jobs = base / "root", base / "jobs"
        root.mkdir()
        jobs.mkdir(mode=0o700)
        server_secret, client_secret = base / "server", base / "client"
        server_key = cli("keygen", server_secret).stdout.decode().strip()
        client_key = cli("keygen", client_secret).stdout.decode().strip()
        cli("trust", "add", base / "clients", client_key, "test")
        port = port_for()
        env = {**os.environ, "ECO_JOBS": str(jobs)}
        daemons = (base, root, port, server_secret, client_secret, server_key, env)

        with ExitStack() as stack:
            env, server = start_daemons(stack, *daemons, "s")
            for bad in (["--rows", "0"], ["--cols", "1001"], ["--rows", "x"]):
                assert cli("start", "--tty", *bad, "--", "/bin/true", env=env, check=False).returncode
            assert cli("start", "--rows", "5", "--", "/bin/true", env=env, check=False).returncode
            plain = cli("start", "--", "/bin/echo", "plain", env=env).stdout.decode().strip()
            refused = cli("snapshot", plain, env=env, check=False)
            assert refused.returncode and b"no terminal" in refused.stderr, refused
            assert cli("attach", plain, env=env).stdout == b"plain\n"
            assert b"no terminal" in cli("send", plain, "x", env=env, check=False).stderr
            assert cli("wait", plain, env=env).stdout == b""
            assert cli("wait", "0"*32, env=env, check=False).returncode == 125
            binary = cli("start", "--sh", "--", r"printf 'A\000\377'; printf 'error' >&2; exit 7",
                         env=env).stdout.decode().strip()
            status = cli("wait", binary, env=env, check=False)
            assert status.returncode == 7 and not status.stdout and not status.stderr, status
            events = cli("events", binary, "1", "2", env=env, check=False)
            assert events.returncode == 7, events
            records = [json.loads(line) for line in events.stdout.splitlines()]
            assert records.pop() == {"event": "exit", "code": 7}
            for channel, start, expected in (("stdout", 1, b"\0\xff"), ("stderr", 2, b"ror")):
                data = b""
                for record in records:
                    if record["event"] == channel:
                        assert record["offset"] == start + len(data)
                        data += base64.b64decode(record["base64"], validate=True)
                assert data == expected, records
            agent = cli("start", "--tty", "--rows", "10", "--cols", "40", "--sh", "--", SCRIPT,
                        env=env).stdout.decode().strip()
            wait_snapshot(agent, env, lambda f, l: l and l[0].startswith("ready"))
            for text in ("", "x"*2000):
                assert cli("send", agent, text, env=env, check=False).returncode == 125
            waiter = subprocess.Popen([BINARY, "wait", agent], env=env, stdout=subprocess.PIPE)
            try:
                cli("send", agent, "hel", env=env)
                cli("send", agent, "lo", "--enter", env=env)
                wait_snapshot(agent, env, lambda f, l: "got:hello size:10 40" in l)
                assert waiter.poll() is None
                cli("send", agent, "quit", "--enter", env=env)
                assert waiter.communicate(timeout=5)[0] == b"" and waiter.returncode == 3
            finally:
                if waiter.poll() is None:
                    waiter.terminate()
                    waiter.wait(timeout=5)
            assert b"exited" in cli("send", agent, "quit", env=env, check=False).stderr

            job = cli("start", "--tty", "--rows", "10", "--cols", "40", "--sh", "--", SCRIPT,
                      env=env).stdout.decode().strip()
            assert len(job) == 32
            fields, lines = wait_snapshot(job, env, lambda f, l: l and l[0].startswith("ready"))
            assert (fields["rows"], fields["cols"], fields["state"]) == ("10", "40", "running"), fields
            assert lines[0] == "ready 10 40" and len(lines) == 10, lines
            assert (fields["cursor"], fields["cursor_visible"]) == ("1,0", "yes"), fields

            # Interactive attach takes the local size, forwards input and later resizes.
            attached = Attached(job, env, 12, 50)
            try:
                attached.expect(rb"ready 10 40")
                attached.write(b"hello\r")
                attached.expect(rb"got:\x1b\[7mhello\x1b\[0m size:12 50")
                attached.resize(20, 60)
                time.sleep(0.2)
                attached.write(b"again\r")
                attached.expect(rb"size:20 60")
                attached.write(b"\x1d")
                assert attached.wait() == 0
                assert b"detached" in attached.output, attached.output
            finally:
                attached.close()
            fields, lines = snapshot(job, env)
            assert (fields["rows"], fields["cols"], fields["state"]) == ("20", "60", "running"), fields
            # The job's terminal echoes each line before the script answers it.
            assert lines[1:5] == ["hello", "got:hello size:12 50", "again", "got:again size:20 60"], lines
            assert fields["cursor"] == "5,0", fields

            # A client that vanishes while attached leaves the job running.
            attached = Attached(job, env, 20, 60)
            try:
                attached.expect(rb"got:again")
                attached.process.send_signal(signal.SIGKILL)
                attached.process.wait(timeout=3)
            finally:
                attached.close()

            # An idle, warm client must not wait for session expiry after a normal restart.
            server.terminate()
            server.wait(timeout=5)
            again = stack.enter_context(background("serve", endpoint(port), server_secret,
                                                   base / "clients", root, "run", env=env))
            assert b"listening" in again.stderr.readline()
            assert cli("ping", env=env, timeout=4).stdout == b"pong\n"
            assert snapshot(job, env)[0]["state"] == "running"

        # Restart the server and the client daemon while the job keeps its terminal.
        with ExitStack() as stack:
            env, _ = start_daemons(stack, *daemons, "second")
            fields, lines = snapshot(job, env)
            assert fields["state"] == "running" and lines[4] == "got:again size:20 60", (fields, lines)
            attached = Attached(job, env, 20, 60)
            try:
                attached.expect(rb"got:again size:20 60")
                attached.write(b"quit\r")
                assert attached.wait() == 3, attached.output
            finally:
                attached.close()
            fields, lines = wait_snapshot(job, env, lambda f, l: f["state"] == "exited")
            assert fields["code"] == "3" and lines[6] == "got:quit size:20 60", (fields, lines)
            # Plain and offset attaches replay the raw terminal output of the finished job.
            replay = cli("attach", job, env=env, check=False)
            assert replay.returncode == 3 and b"\x1b[7mquit" in replay.stdout, replay
            tail = cli("attach", job, str(len(replay.stdout) - 9), "0", env=env, check=False)
            assert (tail.returncode, tail.stdout) == (3, replay.stdout[-9:]), tail
            killed = cli("start", "--tty", "--", "/bin/sleep", "30", env=env).stdout.decode().strip()
            wait_snapshot(killed, env, lambda f, l: f["state"] == "running")
            cli("kill", killed, env=env)
            fields, _ = wait_snapshot(killed, env, lambda f, l: f["state"] == "exited")
            assert fields["code"] == "130", fields
    print("PTY jobs: send, wait, events, attach, resize, detach, restart and snapshot passed", flush=True)


if __name__ == "__main__":
    main()
