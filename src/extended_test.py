#!/usr/bin/env python3
"""Integration coverage for permissions, migration, tunnels and durable jobs."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
import fcntl
import os
from pathlib import Path
import pty
import selectors
import select
import socket
import struct
import sys
import subprocess
import tempfile
import termios
import threading
import time

from smoke import BINARY, background, cli, read_exact, read_message, send_message


def endpoint(port):
    return f"127.0.0.1:{port}"


def port_for(type_=socket.SOCK_DGRAM):
    with socket.socket(socket.AF_INET, type_) as listener:
        listener.bind(("127.0.0.1", 0))
        return listener.getsockname()[1]


def wait_ready(path, process):
    deadline = time.monotonic() + 4
    while not path.exists() and time.monotonic() < deadline and process.poll() is None:
        time.sleep(0.01)
    assert path.exists(), process.poll()


def set_size(terminal, rows, cols):
    fcntl.ioctl(terminal, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))


def test_terminal(env):
    assert cli("run", "--", "/bin/cat", data=b"auto\0piped\n", env=env).stdout == b"auto\0piped\n"
    assert cli("run", "--no-stdin", "--", "/bin/cat", data=b"ignored\n", env=env).stdout == b""
    assert cli("run", "--stdin", "--", "/bin/cat", data=b"raw\0bytes\n", env=env).stdout == b"raw\0bytes\n"
    larger = os.urandom(2*1024*1024)
    echo = cli("run", "--stdin", "--", "/bin/cat", data=larger, env=env)
    assert echo.stdout == larger

    with subprocess.Popen([BINARY, "watch", "watch.txt"], env=env, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE) as watch:
        try:
            first = watch.stdout.readline()
            assert first.startswith(b"file\t1\t"), first
            Path(env["TEST_ROOT"], "watch.txt").write_bytes(b"updated")
            assert watch.stdout.readline().startswith(b"file\t7\t")
        finally:
            watch.terminate()
            try:
                assert watch.wait(timeout=3) == 130
            finally:
                if watch.poll() is None:
                    watch.kill()

    master, slave = pty.openpty()
    try:
        set_size(slave, 27, 93)
        command = [BINARY, "tty", "--sh", "--", "stty size; read line; stty size; printf 'seen:%s' \"$line\""]
        with subprocess.Popen(command, env=env, stdin=slave, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE) as terminal:
            try:
                assert terminal.stdout.readline() == b"27 93\r\n"
                set_size(slave, 49, 107)
                time.sleep(0.15)
                os.write(master, b"resized\n")
                out, err = terminal.communicate(timeout=4)
                assert terminal.returncode == 0 and b"49 107\r\n" in out and b"seen:resized" in out, (out, err)
            finally:
                if terminal.poll() is None:
                    terminal.terminate()
                    terminal.wait(timeout=3)
    finally:
        os.close(master)
        os.close(slave)
    print("PTY, resize, stdin, and watch passed", flush=True)


def test_run_output(env):
    message = ('first line "in quotes"\r\nsecond line\n' * 300) + "end"
    output = cli("run", "--", "/usr/bin/printf", "%s", message, env=env).stdout
    assert output == message.encode()
    too_large = cli("run", "--", "/usr/bin/printf", "%s", "x" * (128 * 1024 - 1),
                    env=env, check=False)
    assert too_large.returncode and b"command arguments and working directory exceed" in too_large.stderr

    command = [BINARY, "run", "--", "/usr/bin/head", "-c", str(256 * 1024), "/dev/zero"]
    with subprocess.Popen(command, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as process:
        time.sleep(1.5)
        output, errors = process.communicate(timeout=8)
    assert process.returncode == 0 and output == bytes(256 * 1024), (len(output), errors)

    inherited = "printf early; (sleep 0.35; printf late) &"
    result = cli("run", "--timeout-ms", "3000", "--", "/bin/sh", "-c", inherited, env=env)
    assert result.stdout == b"earlylate"
    print("long command arguments and complete process output passed", flush=True)


def test_tunnels(env):
    with socket.socket() as target:
        target.bind(("127.0.0.1", 0))
        target.listen()
        target.settimeout(5)

        def tcp_reply():
            conn, _ = target.accept()
            with conn:
                conn.settimeout(5)
                data = bytearray()
                while block := conn.recv(65536):
                    data += block
                conn.sendall(bytes(data[::-1]))

        worker = threading.Thread(target=tcp_reply, daemon=True)
        worker.start()
        local_port = port_for(socket.SOCK_STREAM)
        with background("forward", endpoint(local_port), endpoint(target.getsockname()[1]), env=env) as tunnel:
            assert b"forwarding" in tunnel.stderr.readline()
            with socket.create_connection(("127.0.0.1", local_port), timeout=5) as local:
                payload = os.urandom(30_000)
                local.sendall(payload)
                local.shutdown(socket.SHUT_WR)
                assert read_exact(local, len(payload)) == payload[::-1]
                assert local.recv(1) == b""
        worker.join(5)
        assert not worker.is_alive()

    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as target:
        target.bind(("127.0.0.1", 0))
        target.settimeout(5)

        def udp_reply():
            data, sender = target.recvfrom(4096)
            target.sendto(data[::-1], sender)

        worker = threading.Thread(target=udp_reply, daemon=True)
        worker.start()
        local_port = port_for()
        with background("forward-udp", endpoint(local_port), endpoint(target.getsockname()[1]), env=env) as tunnel:
            assert b"forwarding" in tunnel.stderr.readline()
            with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as local:
                local.settimeout(5)
                local.sendto(b"udp query", ("127.0.0.1", local_port))
                assert local.recv(4096) == b"yreuq pdu"
        worker.join(5)
        assert not worker.is_alive()
    print("TCP half-close and UDP tunnel passed", flush=True)


def test_http_tunnel(env):
    """Concurrent keep-alive request/response connections, as an HTTP JSON-RPC client makes."""
    body = os.urandom(300_000)
    with socket.socket() as target:
        target.bind(("127.0.0.1", 0))
        target.listen(32)
        target.settimeout(10)
        closed = []

        def serve(conn):
            with conn:
                conn.settimeout(10)
                pending = b""
                while True:
                    while b"\r\n\r\n" not in pending:
                        block = conn.recv(65536)
                        if not block:
                            closed.append(True)  # The client's close reached the target.
                            return
                        pending += block
                    request, pending = pending.split(b"\r\n\r\n", 1)
                    conn.sendall(b"%d\r\n" % len(request) + request + body)

        def accept_all(count):
            for _ in range(count):
                conn, _ = target.accept()
                threading.Thread(target=serve, args=(conn,), daemon=True).start()

        clients, rounds = 8, 2
        acceptor = threading.Thread(target=accept_all, args=(clients * rounds,), daemon=True)
        acceptor.start()

        def session(index, port):
            with socket.create_connection(("127.0.0.1", port), timeout=10) as local:
                for request in range(3):
                    query = b"POST /rpc %d %d" % (index, request)
                    local.sendall(query + b"\r\n\r\n")
                    header = b""
                    while not header.endswith(b"\r\n"):
                        header += read_exact(local, 1)
                    echoed = read_exact(local, int(header))
                    assert echoed == query and read_exact(local, len(body)) == body

        local_port = port_for(socket.SOCK_STREAM)
        with background("forward", endpoint(local_port), endpoint(target.getsockname()[1]), env=env) as tunnel:
            assert b"forwarding" in tunnel.stderr.readline()
            for round_ in range(rounds):  # A second round reconnects after every relay closed.
                with ThreadPoolExecutor(max_workers=clients) as pool:
                    list(pool.map(session, range(clients), [local_port] * clients))
            acceptor.join(10)
            deadline = time.monotonic() + 5
            while len(closed) < clients * rounds and time.monotonic() < deadline:
                time.sleep(0.02)
            assert len(closed) == clients * rounds, len(closed)
            assert tunnel.poll() is None
    print("concurrent keep-alive TCP tunnel passed", flush=True)


class Fault_Proxy:
    def __init__(self, port, forward_response=None):
        self.target = ("127.0.0.1", port)
        self.front, self.back = self.make_socket(), self.make_socket()
        self.port = self.front.getsockname()[1]
        self.stop = threading.Event()
        self.rebind = threading.Event()
        self.changed = threading.Event()
        self.client = None
        self.forward_response = forward_response
        self.count = 0
        self.rebind_after = None
        self.dropped = self.duplicated = self.reordered = self.tampered = 0
        self.thread = threading.Thread(target=self.run, daemon=True)

    @staticmethod
    def make_socket():
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        sock.bind(("127.0.0.1", 0))
        return sock

    def __enter__(self):
        self.thread.start()
        return self

    def __exit__(self, *_):
        self.stop.set()
        self.thread.join(2)
        self.front.close()
        self.back.close()

    def run(self):
        deferred = None
        with selectors.DefaultSelector() as poll:
            poll.register(self.front, selectors.EVENT_READ)
            poll.register(self.back, selectors.EVENT_READ)
            while not self.stop.is_set():
                if self.rebind.is_set() or (self.rebind_after is not None and self.count >= self.rebind_after):
                    self.rebind_after = None
                    poll.unregister(self.back)
                    old = self.back
                    self.back = self.make_socket()
                    old.close()
                    poll.register(self.back, selectors.EVENT_READ)
                    deferred = None
                    self.rebind.clear()
                    self.changed.set()
                for key, _ in poll.select(0.003):
                    source = key.fileobj
                    packet, sender = source.recvfrom(1300)
                    if source is self.front:
                        self.client = sender
                        out, address = self.back, self.target
                    elif self.client and (self.forward_response is None or self.forward_response(packet)):
                        out, address = self.front, self.client
                    else:
                        continue
                    if packet[8:9] == b"\x04":  # Data, after the ConnID
                        self.count += 1
                        if self.count % 29 == 0:
                            self.dropped += 1
                            continue
                        if self.count % 37 == 0 and deferred is None:
                            deferred = out, address, packet, time.monotonic() + 0.004
                            self.reordered += 1
                            continue
                        if self.count % 47 == 0:
                            out.sendto(packet[:-1] + bytes([packet[-1] ^ 1]), address)
                            self.tampered += 1
                        if self.count % 59 == 0:
                            out.sendto(packet, address)
                            self.duplicated += 1
                    out.sendto(packet, address)
                if deferred and time.monotonic() >= deferred[3]:
                    out, address, packet, _ = deferred
                    out.sendto(packet, address)
                    deferred = None


def test_faults(base, server_port, client_secret, server_key, env):
    local = base / "faults"
    env = {**env, "ECO_SOCKET": str(local)}
    original, cloned = base / "fault-source", base / "fault-result"
    payload = os.urandom(512 * 1024)
    original.write_bytes(payload)
    with Fault_Proxy(server_port) as proxy:
        with background("client", local, endpoint(proxy.port), client_secret, server_key, env=env) as client:
            wait_ready(local, client)
            cli("ping", env=env)
            proxy.rebind.set()
            assert proxy.changed.wait(2)
            cli("put", original, "migration-test", env=env, timeout=16)
            proxy.changed.clear()
            proxy.rebind_after = proxy.count + 40
            cli("get", "migration-test", cloned, env=env, timeout=16)
            assert proxy.changed.is_set()
            assert cloned.read_bytes() == payload
            assert proxy.dropped and proxy.duplicated and proxy.reordered and proxy.tampered
            # Lose the return path just after the read request is acknowledged. Drain the
            # client's last acknowledgments before rebinding so only a new probe can recover.
            paused = threading.Event()
            replies = 0

            def interrupt_download(packet):
                nonlocal replies
                if packet[8] != 4:
                    return True
                replies += 1
                if replies > 4:
                    paused.set()
                    return False
                return True

            with ThreadPoolExecutor(max_workers=1) as pool:
                proxy.forward_response = interrupt_download
                download = pool.submit(cli, "get", "migration-test", cloned, env=env, timeout=6)
                assert paused.wait(2)
                time.sleep(0.2)
                proxy.changed.clear()
                proxy.rebind.set()
                assert proxy.changed.wait(2)
                proxy.forward_response = None
                download.result(timeout=5)
            assert cloned.read_bytes() == payload
            command = "printf once >> side-effects"
            cli("run", "--", "/bin/sh", "-c", command, env=env, timeout=16)
            assert cli("read", "side-effects", env=env).stdout == b"once"
    print("UDP loss, duplicates, reorder, tampering and source-port migration passed", flush=True)


def test_capabilities(base, root, server_secret, server_key, client_secret, client_key, env):
    port = port_for()
    key_path = base / "issuer"
    issuer = cli("issuer-keygen", key_path).stdout.decode().strip()
    (root / "scope").mkdir()
    (root / "scope" / "inside").write_bytes(b"allowed")
    (root / "scope" / "link").symlink_to(root / "outside")
    (root / "outside").write_bytes(b"disallowed")
    capability = cli("grant", key_path, server_key, client_key, "r", "60", "scope").stdout.decode().strip()
    assert cli("grant", key_path, server_key, client_key, "t", "60", "scope", check=False).returncode
    with background("serve", endpoint(port), server_secret, base / "clients", root, "run", issuer) as server:
        assert b"listening" in server.stderr.readline()
        wrong = capability[:-1] + ("a" if capability[-1] != "a" else "b")
        assert cli("ping-early", endpoint(port), client_secret, server_key,
                   env={**env, "ECO_CAPABILITY": wrong}, check=False).returncode
        local = base / "cap"
        env = {**env, "ECO_CAPABILITY": capability, "ECO_SOCKET": str(local)}
        with background("client", local, endpoint(port), client_secret, server_key, env=env) as client:
            wait_ready(local, client)
            assert cli("read", "inside", env=env).stdout == b"allowed"
            assert cli("read", root / "scope/inside", env=env).stdout == b"allowed"
            assert cli("write", root / "scope/inside", env=env, data=b"denied", check=False).returncode
            for path in ("../outside", "outside", "link", root / "outside", root / "scope/link"):
                assert cli("read", path, env=env, check=False).returncode
            assert cli("write", "inside", env=env, data=b"denied", check=False).returncode
            assert cli("run", "--", "/usr/bin/true", env=env, check=False).returncode
    print("signed scoped grant, wrong signature and symlink escape denial passed", flush=True)


    env = {**env, "ECO_TEST_SECRET": "sandbox-fixture-secret"}
    scope_grant = cli("grant", key_path, server_key, client_key, "rx", "60", "scope").stdout.decode().strip()
    with background("serve", endpoint(port), server_secret, base / "clients", root, "run", issuer, env=env) as server:
        assert b"listening" in server.stderr.readline()
        if sys.platform == "linux" and env.get("ECO_IO_URING") == "1":
            assert select.select([server.stderr], [], [], 2)[0], "io_uring not reported by server"
            assert b"io_uring ready" in server.stderr.readline()
        local = base / "restricted"
        scoped = {**env, "ECO_SOCKET": str(local), "ECO_CAPABILITY": scope_grant}
        with background("client", local, endpoint(port), client_secret, server_key, env=scoped) as client:
            wait_ready(local, client)
            operation = cli("run", "--", "/bin/sh", "-c", "printf built > generated; cat generated", env=scoped, check=False)
            if sys.platform not in ("linux", "darwin"):
                assert operation.returncode != 0 and b"cannot enforce" in operation.stderr, operation
            else:
                assert (operation.returncode, operation.stdout) == (0, b"built"), operation
                denied = cli("run", "--", "/bin/sh", "-c", "cat ../outside; printf no >> ../outside",
                             env=scoped, check=False)
                assert denied.returncode != 0 and denied.stdout == b""
                assert (root / "outside").read_bytes() == b"disallowed"
                if sys.platform == "linux":
                    denied = cli("run", "--", "/usr/bin/python3", "-c",
                                 "import socket; socket.socket()", env=scoped, check=False)
                    assert denied.returncode != 0 and b"PermissionError" in denied.stderr, denied
                denied = cli("run", "--", "/bin/sh", "-c", 'test -z "$ECO_TEST_SECRET"', env=scoped, check=False)
                assert denied.returncode == 0
                job_id = cli("start", "--", "/bin/sh", "-c", "cat generated; cat ../outside",
                             env=scoped).stdout.decode().strip()
                job = cli("attach", job_id, env=scoped, check=False)
                assert job.returncode != 0 and job.stdout == b"built"
                error = (b"Operation not permitted" if sys.platform == "darwin"
                         else b"Permission denied")
                assert error in job.stderr
    print("scoped process enforcement passed", flush=True)



def test_job_failure_status(base, env):
    # A provider of ordinary errors cannot trigger a retry by choosing the old diagnostic.
    for i, message in enumerate((b"connection lost: denied", b"the other computer ended this request")):
        path = base / f"failure-{i}"
        with socket.socket(socket.AF_UNIX) as listener, ThreadPoolExecutor(max_workers=1) as pool:
            listener.bind(str(path))
            listener.listen()
            listener.settimeout(5)
            result = pool.submit(cli, "jobs", env=dict(env, ECO_SOCKET=str(path)), check=False, timeout=5)
            with listener.accept()[0] as app:
                app.settimeout(5)
                assert read_message(app) == bytes([14])
                send_message(app, 38, message)
            done = result.result(timeout=6)
            assert done.returncode and message in done.stderr, done
            assert not select.select([listener], [], [], 0)[0]


def interrupted_job(base, env, *args):
    """Cut the first reply in local IPC. Replay the next request against the real daemon."""
    path = base / ("flaky-" + args[0])
    with socket.socket(socket.AF_UNIX) as listener, ThreadPoolExecutor(max_workers=1) as pool:
        listener.bind(str(path))
        listener.listen()
        listener.settimeout(6)
        result = pool.submit(cli, *args, env=dict(env, ECO_SOCKET=str(path)), check=False)
        for attempt in range(2):
            with listener.accept()[0] as app, socket.socket(socket.AF_UNIX) as daemon:
                daemon.settimeout(6)
                app.settimeout(6)
                daemon.connect(env["ECO_SOCKET"])
                request = read_message(app)
                send_message(daemon, request[0], request[1:])
                while True:
                    response = read_message(daemon)
                    if not attempt and args[0] != "attach":
                        if args[0] == "wait":
                            # Local interruption status, independent of its diagnostic text.
                            send_message(app, 0, b"session interrupted")
                        break  # lose the start acknowledgement or wait result
                    send_message(app, response[0], response[1:])
                    if not attempt or response[0] in (37, 38):
                        break
        return result.result(timeout=5)


def test_jobs(stack, base, root, port, server_secret, client_secret, server_key, client_key, env):
    test_job_failure_status(base, env)
    # All launchers submit the same ID before any of them waits for a reply.
    concurrent = "beef" * 8
    def submit(_):
        return cli("start", "--id", concurrent, "--sh", "--", "echo one >> concurrent", env=env).stdout
    with ThreadPoolExecutor(max_workers=6) as pool:
        assert list(pool.map(submit, range(6))) == [(concurrent + "\n").encode()] * 6
    cli("wait", concurrent, env=env)
    assert (root / "concurrent").read_text() == "one\n"
    command = "echo once >> executions; printf one; sleep 2; printf two; printf err >&2; exit 7\n#" + "x" * 4096
    argv = ("--sh", "--", command)
    job = "0123456789abcdef" * 2
    result = interrupted_job(base, env, "start", "--sh", "--id", job, "--", command)
    assert result.returncode == 0 and result.stdout == (job + "\n").encode(), result
    assert cli("start", "--id", job, *argv, env=env).stdout.decode().strip() == job
    assert cli("start", "--id", job, "--id", job, *argv, env=env, check=False).returncode
    with background("wait", job, env=env) as waiter:
        wait_ready(root / "executions", waiter)
    assert f"{job}\trunning" in cli("jobs", "--status", env=env).stdout.decode().splitlines()
    assert cli("start", "--id", job, "--", "/bin/echo", "different", env=env, check=False).returncode
    assert job in cli("jobs", env=env).stdout.decode()
    stack.close()  # stop both daemons while the worker is still running
    with ExitStack() as new_stack:
        server = new_stack.enter_context(background("serve", endpoint(port), server_secret, base / "clients", root, "run", env=env))
        assert b"listening" in server.stderr.readline()
        new_client = base / "second"
        client = new_stack.enter_context(background("client", new_client, endpoint(port), client_secret, server_key))
        wait_ready(new_client, client)
        env = {**env, "ECO_SOCKET": str(new_client)}
        assert cli("start", "--id", job, *argv, env=env).stdout.decode().strip() == job
        waited = interrupted_job(base, env, "wait", job)
        assert (waited.returncode, waited.stdout, waited.stderr) == (7, b"", b""), waited
        result = interrupted_job(base, env, "attach", job)
        assert (result.returncode, result.stdout, result.stderr) == (7, b"onetwo", b"err"), result
        assert f"{job}\tcompleted\t7" in cli("jobs", "--status", env=env).stdout.decode().splitlines()
        assert cli("start", "--id", job, *argv, env=env).stdout.decode().strip() == job
        assert (root / "executions").read_text() == "once\n"
        result = cli("attach", job, "3", "0", env=env, check=False)
        assert (result.returncode, result.stdout, result.stderr) == (7, b"two", b"err"), result
        # Simulate the on-disk records left by a worker that died before publishing status.
        namespace = base / "jobs" / client_key
        orphan = namespace / ("a" * 32)
        orphan.mkdir(mode=0o700)
        (orphan / "request").write_bytes((namespace / job / "request").read_bytes())
        assert f"{orphan.name}\tpending" in cli("jobs", "--status", env=env).stdout.decode()
        (orphan / "claimed").touch()
        assert cli("start", "--id", orphan.name, *argv, env=env).stdout.decode().strip() == orphan.name
        assert f"{orphan.name}\tunknown" in cli("jobs", "--status", env=env).stdout.decode()
        for op in ("wait", "attach"):
            unknown = cli(op, orphan.name, env=env, check=False)
            assert unknown.returncode == 125 and b"result is unknown" in unknown.stderr, unknown
        assert (root / "executions").read_text() == "once\n"
        running = cli("start", "--", "/bin/sleep", "20", env=env).stdout.decode().strip()
        cli("kill", running, env=env)
        assert cli("attach", running, env=env, check=False).returncode == 130

    default_home = base / "default-home"
    default_env = {k: v for k, v in env.items() if k != "ECO_JOBS"}
    default_env["ECO_HOME"] = str(default_home)
    default_port, default_local = port_for(), base / "s-default"
    default_env["ECO_SOCKET"] = str(default_local)
    with ExitStack() as default_stack:
        s = default_stack.enter_context(background("serve", endpoint(default_port), server_secret, base / "clients", root, "run", env=default_env))
        assert b"listening" in s.stderr.readline()
        c = default_stack.enter_context(background("client", default_local, endpoint(default_port), client_secret, server_key))
        wait_ready(default_local, c)
        default_job = cli("start", "--", "/bin/echo", "default-jobs", env=default_env).stdout.decode().strip()
        assert len(default_job) == 32 and cli("attach", default_job, env=default_env).stdout.strip() == b"default-jobs"
        assert (default_home / "jobs").is_dir()
    print("detached job survived daemon restart, offsets and cancel passed", flush=True)


def main():
    with tempfile.TemporaryDirectory(prefix="eco-", dir="/tmp") as directory:
        base = Path(directory)
        root, jobs = base / "root", base / "jobs"
        root.mkdir()
        jobs.mkdir(mode=0o700)
        (root / "watch.txt").write_bytes(b"x")
        server_secret, client_secret = base / "server", base / "client"
        server_key = cli("keygen", server_secret).stdout.decode().strip()
        client_key = cli("keygen", client_secret).stdout.decode().strip()
        cli("trust", "add", base / "clients", client_key, "test")
        port, local = port_for(), base / "s"
        env = {**os.environ, "ECO_SOCKET": str(local), "ECO_JOBS": str(jobs), "TEST_ROOT": str(root)}
        with ExitStack() as stack:
            server = stack.enter_context(background("serve", endpoint(port), server_secret, base / "clients", root, "run", env=env))
            assert b"listening" in server.stderr.readline()
            client = stack.enter_context(background("client", local, endpoint(port), client_secret, server_key))
            wait_ready(local, client)
            test_terminal(env)
            test_run_output(env)
            test_tunnels(env)
            test_http_tunnel(env)
            test_faults(base, port, client_secret, server_key, env)
            test_capabilities(base, root, server_secret, server_key, client_secret, client_key, env)
            test_jobs(stack, base, root, port, server_secret, client_secret, server_key, client_key, env)


if __name__ == "__main__":
    main()
