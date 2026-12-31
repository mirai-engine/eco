#!/usr/bin/env python3
"""Live loopback checks for policy, scoped execution, local control and client selection."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
import os
from pathlib import Path
import re
import shlex
import socket
import subprocess
import sys
import tempfile
from threading import Event, Thread
import time

from smoke import BINARY, background, cli, read_message, send_message


def wait_for(probe, timeout=4):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        value = probe()
        if value:
            return value
        time.sleep(0.02)
    raise AssertionError(f"timeout waiting for {probe}")


def output(env, *args):
    return cli(*args, env=env).stdout.decode()


def rejected(env, *args):
    result = cli(*args, env=env, check=False)
    assert result.returncode and not result.stdout, (args, result)
    return result.stderr


def selection(env, *flags):
    return dict(row.split("\t") for row in output(env, *flags, "whoami").splitlines())


def pair(server, client, address, alias, key, preset, stale=None):
    with subprocess.Popen([BINARY, "pair", address, alias], env=client, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, text=True) as process:
        try:
            pending = wait_for(lambda: next((line for line in
                output(server, "control", "pending").splitlines() if line.startswith("pending\t")), None))
            _, code, peer, label, remote, ticket = pending.split("\t")
            assert re.fullmatch(r"[0-9]{4}-[0-9]{4}", code) and peer == key and label == alias
            assert remote.startswith("127.0.0.1:") and code in process.stdout.readline()
            wrong = ("1" if code[0] == "0" else "0") + code[1:]
            rejected(server, "control", "approve", wrong, "full")
            rejected(server, "control", "deny", wrong)
            rejected(server, "control", "approve", code, "invalid")
            assert re.fullmatch(r"[0-9a-f]{32}", ticket)
            if stale:
                rejected(server, "control", "approve", f"{code}@{stale}", "full")
                rejected(server, "control", "deny", f"{code}@{stale}")
            assert pending in output(server, "control", "status")
            if preset:
                action = f"{code}@{ticket}" if stale else code.replace("-", "")
                assert output(server, "control", "approve", action, preset) == "ok\n"
            else:
                assert output(server, "control", "deny", code) == "ok\n"
            stdout, stderr = process.communicate(timeout=5)
            assert (process.returncode == 0) == bool(preset), (stdout, stderr)
            assert output(server, "control", "pending") == "none\n"
            rejected(server, "control", "approve", code, "full")
            return ticket
        finally:
            if process.poll() is None:
                process.kill()


class Marker:
    """Eco Control saying that it can show who uses the screen."""
    def __init__(self, env):
        self.env, self.on, self.stop = env, Event(), Event()
        self.thread = Thread(target=self.run)

    def run(self):
        while not self.stop.is_set():
            if self.on.is_set():
                assert output(self.env, "control", "marker") == "ok\n"
            self.stop.wait(0.5)

    def __enter__(self):
        self.on.set()
        assert output(self.env, "control", "marker") == "ok\n"
        self.thread.start()
        return self

    def __exit__(self, *_):
        self.stop.set()
        self.thread.join()


FAILURE, READY = 38, 39
CONTROL, RELEASE = bytes([2, 14]), bytes([2, 17])


def call(env, flags, op, body=b""):
    """What the server answers to an operation, past the checks of the command line."""
    with socket.socket(socket.AF_UNIX) as ipc:
        ipc.settimeout(6)
        ipc.connect(selection(env, *flags)["socket"])
        send_message(ipc, op, body)
        return read_message(ipc)


# Stat, List, Read, Write, Hash and Watch, then what runs or forwards, and the agents.
FILES = [(op, b"which") for op in range(2, 8)]
SPEC = (1000).to_bytes(4, "little") + bytes([0, 24, 0, 80, 0]) + b".\0/usr/bin/true\0"
COMMANDS = [(8, SPEC), (9, SPEC), (10, b"127.0.0.1:9"), (11, b"127.0.0.1:9"), (12, bytes(16) + SPEC),
            (13, bytes(32)), (14, b""), (15, bytes(16)), (29, bytes(16)), (44, bytes(16) + b"x"), (45, bytes(16)),
            (27, bytes([8]) + (20000).to_bytes(4, "little")), (46, b"")]
INPUT = [("move", "1", "1"), ("click", "1", "1"), ("mouse-down",), ("scroll", "0", "1"), ("drag", "1", "1", "2", "2"),
         ("key", "a"), ("type", "a"), ("type", "a"*3000),
         ("clipboard", "get"), ("clipboard", "set", "sample"), ("clipboard", "set", "z"*20000)]


def nothing_but_screen(env, flags):
    for op, body in FILES + COMMANDS:
        answer = call(env, flags, op, body)
        assert answer[0] == FAILURE and re.search(rb"disabled|not granted", answer), (op, answer)


def no_input(env, flags, reason):
    for args in INPUT:
        assert reason in rejected(env, *flags, "desktop", *args), args[:2]
    answer = call(env, flags, 31, CONTROL)
    assert answer[0] == FAILURE and reason in answer, answer


def sandbox(env, gpu):
    nodes = sorted(Path("/dev/dri").glob("renderD*"))
    probe = """
import os, socket, sys
assert os.environ.get('HOME') == '.' and 'ECO_KEY' not in os.environ
for path in ['/home', '../beta', 'outside']:
    try: os.listdir(path)
    except PermissionError: pass
    else: raise AssertionError(path)
try: socket.socket()
except PermissionError: pass
else: raise AssertionError('network socket')
try: os.listdir('/dev/dri')
except PermissionError: assert sys.argv[1] == 'False'
except FileNotFoundError: assert not sys.argv[2:]
else: assert sys.argv[1] == 'True'
for path in sys.argv[2:]:
    try: fd = os.open(path, os.O_RDWR)
    except PermissionError: assert sys.argv[1] == 'False'
    else:
        os.close(fd)
        assert sys.argv[1] == 'True'
print('confined')
"""
    accessible = [str(p) for p in nodes if os.access(p, os.R_OK | os.W_OK)]
    assert output(env, "--share", "alpha", "run", "--", "/usr/bin/python3", "-B", "-c",
                  probe, str(gpu), *accessible) == "confined\n"
    print(f"Landlock g={gpu}: /home, sibling share and sockets denied, tested {accessible}")


def background_output(env, *args):
    return ProcessContext(subprocess.Popen([BINARY, *args], env=env, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL))


class ProcessContext:
    def __init__(self, process):
        self.process = process

    def __enter__(self):
        return self.process

    def __exit__(self, *_):
        if self.process.poll() is None:
            self.process.kill()
        self.process.wait()
        self.process.stdout.close()


def two_way():
    from desktop_test import DesktopHelper, Queue, ThreadingUnixStreamServer, read_images
    from extended_test import endpoint, port_for

    with tempfile.TemporaryDirectory(prefix="eco-two-") as tmp, ExitStack() as stack:
        base = Path(tmp)
        helper = stack.enter_context(ThreadingUnixStreamServer(str(base/"helper"),DesktopHelper))
        helper.requests, helper.mode, helper.frames = Queue(), "", 0
        helper.clipboard = b"remote clipboard"
        helper.png = b"\x89PNG\r\n\x1a\nfixture"
        thread = Thread(target=helper.serve_forever)
        thread.start()
        stack.callback(thread.join)
        stack.callback(helper.shutdown)

        def start(name):
            home = base/name
            home.mkdir(mode=0o700)
            root = home/"work"
            root.mkdir()
            (root/"which").write_text(name)
            env = {k:v for k,v in os.environ.items() if not k.startswith("ECO_")}
            env.update(ECO_HOME=str(home),HOSTNAME=name,ECO_CONTROL_SOCKET=str(home/"control"),
                       ECO_DESKTOP_SOCKET=helper.server_address)
            pub = output(env,"keygen",home/"server.key").strip()
            output(env,"share","add","work",root)
            port = port_for()
            server = stack.enter_context(background("serve",endpoint(port),home/"server.key",
                                                     home/"clients",root,"run",env=env))
            assert b"listening" in server.stderr.readline()
            return env, port, pub

        left, lp, lk = start("studio")
        right, rp, rk = start("mac")
        pair_proc = stack.enter_context(background("pair",endpoint(rp),"mac","--both",str(lp),env=left))
        def pending(env):
            row = wait_for(lambda: next((x for x in output(env,"control","pending").splitlines()
                                         if x.startswith(("pending\t","request\t"))),None))
            return row.split("\t")
        _, code, key, label, _, ticket = pending(right)
        assert key == lk and label == f"both:{lp}:studio"
        output(right,"control","approve",code+"@"+ticket,"both")
        assert pair_proc.wait(4) == 0, pair_proc.stderr.read()

        def connect(env, host, address, pin, share=""):
            flags = ["--host",host] + (["--share",share] if share else [])
            t = selection(env,*flags)
            assert t["addr"] == address and t["peer"] == pin
            process = stack.enter_context(background("client",t["socket"],address,Path(env["ECO_HOME"])/"server.key",pin,
                                                     env=dict(env,ECO_SHARE=share)))
            wait_for(lambda: Path(t["socket"]).exists() or process.poll() is not None)
            assert process.poll() is None
            return flags
        mac = connect(left,"mac",endpoint(rp),rk)
        studio = connect(right,"studio",endpoint(lp),lk)
        work = connect(right,"studio",endpoint(lp),lk,"work")
        rejected(left,*mac,"read","which")
        rejected(right,*studio,"read","which")
        rejected(left,*mac,"desktop","info")
        assert helper.requests.empty()

        def ask(client,host,owner,target,choice):
            proc = stack.enter_context(background(*host,"request",target,env=client))
            row = pending(owner)
            assert row[4] == target
            if choice == "deny":
                output(owner,"control","reject-share",row[1])
                assert proc.wait(4) != 0
            else:
                output(owner,"control","allow-share",row[1],choice)
                assert proc.wait(4) == 0, proc.stderr.read()
        def rows(owner, kind):
            return [row.split("\t")[1:] for row in output(owner,"control","status").splitlines() if row.startswith(kind+"\t")]
        ask(right,studio,left,"work","once")
        assert output(right,*work,"read","which") == "studio"
        rejected(right,*work,"desktop","info")
        ask(left,mac,right,"--pc","deny")
        rejected(left,*mac,"read","which")

        # A newer request takes the place of the one before.
        first = stack.enter_context(background(*mac,"request","--pc",env=left))
        pending(right)
        second = stack.enter_context(background(*mac,"request","--watch",env=left))
        assert first.wait(4) != 0 and b"newer request" in first.stderr.read()
        row = pending(right)
        assert row[4] == "--watch"
        output(right,"control","reject-share",row[1])
        assert second.wait(4) != 0

        gone, no_right, no_control = b"Eco is not open on that computer", b"permission to watch", b"permission to control"
        no_input(left,mac,no_right)
        nothing_but_screen(left,mac)
        ask(left,mac,right,"--watch","once")
        # Nobody says that the marker can be shown.
        for args in (("info",),("capture","--format","png"),("stream","6")):
            assert gone in rejected(left,*mac,"desktop",*args)
        assert helper.requests.empty()
        marker = stack.enter_context(Marker(right))
        assert output(left,*mac,"desktop","info")
        assert cli(*mac,"desktop","capture","--format","png",env=left).stdout == helper.png
        assert helper.requests.qsize() == 2
        no_input(left,mac,no_control)
        nothing_but_screen(left,mac)
        assert helper.requests.qsize() == 2
        # A single picture also shows, for a moment.
        assert rows(right,"screen")[0][2:] == ["watch","once"]
        wait_for(lambda: rows(right,"screen") == [])
        assert "--watch\tv\n" == output(left,*mac,"permissions")

        def stream():
            video = stack.enter_context(background_output(left,*mac,"desktop","stream","6"))
            return video
        def ended(video):
            video.stdout.read() # what waits in the pipe
            return video.wait(4) != 0
        def close(video):
            video.terminate()
            video.wait(4)
            wait_for(lambda: rows(right,"screen") == [])
        # Once is not over by a try without a frame, nor when the viewer starts again soon.
        helper.mode = "stale"
        assert b"rebuild it" in rejected(left,*mac,"desktop","stream","6")
        helper.mode = ""
        time.sleep(5.5)
        for _ in range(2):
            video = stream()
            assert read_images(video.stdout,1)
            label = output(right,"trust","list",Path(right["ECO_HOME"])/"clients")
            assert rows(right,"screen") == [[lk,rows(right,"screen")[0][1],"watch","once"]]
            assert rows(right,"screen")[0][1] and rows(right,"screen")[0][1] in label
            close(video)
        assert output(left,*mac,"desktop","info")
        wait_for(lambda: rows(right,"once") == [],8)
        assert no_right in rejected(left,*mac,"desktop","info")

        # The owner raises and lowers what goes on. Once stays once.
        def controller():
            ipc = stack.enter_context(socket.socket(socket.AF_UNIX))
            ipc.settimeout(4)
            ipc.connect(selection(left,*mac)["socket"])
            send_message(ipc,31,CONTROL)
            assert read_message(ipc)[0] == READY
            return ipc
        def screen(value):
            assert output(right,"control","screen",lk,value) == "ok\n"
        ask(left,mac,right,"--watch","once")
        video = stream()
        assert read_images(video.stdout,1)
        screen("control")
        ipc = controller()
        wait_for(lambda: rows(right,"screen")[0][2:] == ["control","once"])
        assert "guest\tnone" in output(right,"access","list",lk)
        assert output(left,*mac,"desktop","clipboard","get") == "remote clipboard"
        nothing_but_screen(left,mac)
        screen("watch")
        answer = read_message(ipc)
        assert answer[0] == FAILURE and no_control in answer
        assert rows(right,"screen")[0][2:] == ["watch","once"] and len(read_images(video.stdout,12)) == 12
        no_input(left,mac,no_control)
        screen("none")
        assert ended(video)
        assert no_right in rejected(left,*mac,"desktop","info") and rows(right,"screen") == []
        # A viewer that takes the place of one that was seen, and shows nothing itself, leaves once used.
        ask(left,mac,right,"--watch","once")
        video = stream()
        assert read_images(video.stdout,1)
        helper.mode = "stale"
        rejected(left,*mac,"desktop","stream","6")
        helper.mode = ""
        assert ended(video)
        wait_for(lambda: rows(right,"once") == [],8)

        # Always.
        ask(left,mac,right,"--watch","always")
        assert "guest\twatch" in output(right,"access","list",lk)
        no_input(left,mac,no_control)
        nothing_but_screen(left,mac)
        ask(left,mac,right,"--control","always")
        assert "guest\tcontrol" in output(right,"access","list",lk)
        output(left,*mac,"desktop","key","a")
        output(left,*mac,"desktop","type","a"*3000)
        nothing_but_screen(left,mac)
        assert "--control\tvc\n" == output(left,*mac,"permissions")
        video, ipc = stream(), controller()
        assert read_images(video.stdout,1)
        wait_for(lambda: rows(right,"screen")[0][2:] == ["control","always"])
        # The marker cannot be shown any more: everything ends, and nothing starts.
        marker.on.clear()
        answer = read_message(ipc)
        assert answer[0] == FAILURE and gone in answer
        assert ended(video)
        for args in (("info",),("capture","--format","png"),("stream","6")):
            assert gone in rejected(left,*mac,"desktop",*args)
        no_input(left,mac,gone)
        screen("none")

        # Full access needs no marker, and what the device has besides comes back without it.
        output(right,"access","screen",lk,"watch")
        output(right,"access","grant",lk,"work","r")
        before = output(right,"access","list",lk)
        output(right,"control","reload")
        ask(left,mac,right,"--pc","always")
        assert "full\twatch" in output(right,"access","list",lk)
        assert output(left,*mac,"read","which") == "mac"
        assert output(left,*mac,"desktop","clipboard","get") == "remote clipboard"
        output(left,*mac,"desktop","key","a")
        for target in ("--pc","--watch","--control"):
            assert "Approved" in output(left,*mac,"request",target)
        assert output(right,"control","pending") == "none\n"
        output(right,"access","set",lk,"guest")
        assert output(right,"access","list",lk) == before

        # Less than control ends full access with everything it runs. Reconnecting does not bring it back.
        marker.on.set()
        output(right,"control","marker")
        output(right,"access","set",lk,"full")
        output(right,"control","reload")
        wait_for(lambda: cli(*mac,"read","which",env=left,check=False).returncode == 0)
        video, ipc = stream(), controller()
        shell = stack.enter_context(background(*mac,"run","--","/bin/sleep","30",env=left))
        assert read_images(video.stdout,1)
        screen("watch")
        assert shell.wait(4) != 0 and read_message(ipc)[0] == FAILURE
        assert len(read_images(video.stdout,12)) == 12
        no_input(left,mac,no_control)
        nothing_but_screen(left,mac)
        assert output(right,"access","list",lk) == before
        close(video)
        output(right,"access","set",lk,"full")
        output(right,"control","reload")
        wait_for(lambda: cli(*mac,"read","which",env=left,check=False).returncode == 0)
        video, ipc = stream(), controller()
        assert read_images(video.stdout,1)
        screen("none")
        assert ended(video) and read_message(ipc)[0] == FAILURE
        assert "guest\tnone" in output(right,"access","list",lk)
        peer = selection(left,*mac)["peer"]
        for _ in range(2):
            nothing_but_screen(left,mac)
            no_input(left,mac,no_right)
            assert no_right in rejected(left,*mac,"desktop","info")
            # A connection of its own, as a device that starts again.
            again = dict(left,ECO_SOCKET=str(base/"again"))
            proc = stack.enter_context(background("client",again["ECO_SOCKET"],endpoint(rp),
                                                  Path(left["ECO_HOME"])/"server.key",peer,env=again))
            wait_for(lambda: Path(again["ECO_SOCKET"]).exists() or proc.poll() is not None)
            again.update(ECO_ADDR=endpoint(rp),ECO_KEY=str(Path(left["ECO_HOME"])/"server.key"),ECO_PEER=peer)
            for args in (("read","which"),("run","--","/usr/bin/true"),("desktop","info"),("desktop","key","a")):
                rejected(again,*args)
            proc.terminate()
            proc.wait(4)
        assert output(left,"--host","mac","--share","work","permissions")
        rejected(right,*studio,"read","which")
    print("Two-way pairing, independent folders, screen permissions, marker and full access checks passed")


def shares():
    with tempfile.TemporaryDirectory(prefix="m1-", dir=BINARY.parent) as tmp, ExitStack() as stack:
        base = Path(tmp).resolve()
        clean = {k: v for k, v in os.environ.items() if not k.startswith("ECO_")}
        control = str(base / "ctl")
        owner = dict(clean, ECO_HOME=str(base / "owner"), ECO_CONTROL_SOCKET=control)
        server_key = output(owner, "keygen", base / "server").strip()
        clients = base / "clients"
        root, alpha, beta = [base / name for name in ("root", "alpha", "beta")]
        for directory in (root, alpha, beta):
            directory.mkdir()
            (directory / "which").write_text(directory.name)
        (alpha / "outside").symlink_to(beta)
        guest = dict(clean, ECO_HOME=str(base / "g"), ECO_KEY=str(base / "guest"))
        trusted = dict(clean, ECO_HOME=str(base / "t"), ECO_KEY=str(base / "trusted"))
        guest_key = output(guest, "keygen", guest["ECO_KEY"]).strip()
        trusted_key = output(trusted, "keygen", trusted["ECO_KEY"]).strip()
        for share in (alpha, beta):
            output(owner, "share", "add", share.name, share)
        assert len(output(owner, "share", "list").splitlines()) == 2
        rejected(owner, "share", "add", "../bad", beta)
        rejected(owner, "share", "add", "alpha", beta)
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as reserve:
            reserve.bind(("127.0.0.1", 0))
            address = "127.0.0.1:" + str(reserve.getsockname()[1])
        server = stack.enter_context(background("serve", address, base / "server", clients, root,
                                                "run", env=owner))
        assert b"listening" in server.stderr.readline()
        assert os.stat(control).st_mode & 0o077 == 0
        assert output(owner, "control", "status").startswith("running\tRun")
        duplicate = cli("serve", "127.0.0.1:39243", base / "server", clients, root, "read",
                        env=owner, check=False, timeout=3)
        assert duplicate.returncode == 99 and b"server.lock" in duplicate.stderr, duplicate
        other = dict(owner, ECO_HOME=str(base / "other-owner"))
        collision = cli("serve", address, base / "server", clients, root, "read",
                        env=other, check=False, timeout=3)
        assert collision.returncode == 98 and b"cannot listen" in collision.stderr, collision
        assert output(owner, "control", "status").startswith("running\tRun")
        assert output(owner, "control", "sessions") == "none\n"
        for invalid in [b"\0\0", b"\xff\xff", b"\1\0\1"]:
            with socket.socket(socket.AF_UNIX) as ipc:
                ipc.settimeout(3)
                ipc.connect(control)
                ipc.sendall(invalid)
                assert ipc.recv(2) == b""
        denied = pair(owner, guest, address, "lab", guest_key, None)
        assert not output(owner, "trust", "list", clients)
        pair(owner, guest, address, "lab", guest_key, "guest", denied)
        pair(owner, trusted, address, "admin", trusted_key, "full")
        assert "full" in output(owner, "access", "list", trusted_key)
        assert "guest" in output(owner, "access", "list", guest_key)
        assert "lab\t" in output(guest, "host", "list")
        output(guest, "host", "add", "other", address, guest["ECO_KEY"], "beta")
        output(guest, "use", "--default", "lab/alpha")
        current = selection(guest)
        assert current["share"] == "alpha" and current["identity"] == guest_key
        assert current["peer"] == server_key
        assert selection(guest, "--host", "other")["share"] == "beta"
        assert selection(guest, "--host", "other", "--share", "alpha")["share"] == "alpha"
        assert output(guest, "status") == output(guest, "whoami")
        exports = shlex.split(output(guest, "use", "lab/beta"))
        assert exports[0] == "export"
        selected = dict(guest, **dict(field.split("=", 1) for field in exports[1:]))
        assert selection(selected)["share"] == "beta"
        shell = subprocess.run(["/bin/sh", "-ec", """
            eval "$("$1" use lab/beta)"
            test "$ECO_SHARE" = beta
            eval "$("$1" use --clear)"
            test -z "${ECO_HOST-}${ECO_SHARE-}${ECO_ADDR-}${ECO_KEY-}${ECO_SOCKET-}"
            "$1" whoami
        """, "sh", BINARY], env=guest, check=True, capture_output=True, timeout=5)
        assert b"share\talpha\n" in shell.stdout
        output(guest, "use", "--default", "--clear")
        assert not selection(guest)["host"]
        rejected(guest, "use", "missing")
        rejected(guest, "use", "lab/..")
        output(guest, "use", "--default", "lab")
        output(trusted, "use", "--default", "admin")

        # Own each foreground daemon so even failed tests leave no detached clients.
        def daemon(env, *flags):
            target = selection(env, *flags)
            path = Path(target["socket"])
            process = stack.enter_context(background("client", path, address, env["ECO_KEY"],
                                                      server_key, env=dict(env, ECO_SHARE=target["share"])))
            wait_for(lambda: path.exists() or process.poll() is not None)
            assert process.poll() is None, process.stderr.read()
            return path

        daemon(trusted)
        daemon(guest)
        daemon(guest, "--pc")
        assert output(trusted, "read", "which") == "root"
        assert len(output(trusted, "shares").splitlines()) == 2
        assert output(guest, "shares") == ""
        rejected(guest, "read", "which")
        rejected(guest, "request", "../bad")
        daemon(trusted, "--share", "alpha")
        assert "Approved" in output(trusted,"request","alpha")
        assert "Approved" in output(trusted,"request","--pc")
        a, b = ("--share", "alpha"), ("--share", "beta")
        assert daemon(guest, *a) != daemon(guest, *b)
        daemon(guest,"--share","unknown")
        rejected(owner, "share", "preset", "alpha", "rr")
        rejected(owner, "share", "preset", "alpha", "rc")
        def ask(name):
            process = stack.enter_context(background("request", name, env=guest))
            row = wait_for(lambda: next((r for r in output(owner, "control", "pending").splitlines()
                                         if r.startswith("request\t")), None))
            fields = row.split("\t")
            assert fields[2:5] == [guest_key, "lab", name]
            return process, fields
        pending, fields = ask("unknown")
        rejected(owner, "control", "allow-share", fields[1])
        output(owner, "control", "reject-share", fields[1])
        assert pending.wait(4) != 0 and output(guest, "shares") == ""
        pending, fields = ask("alpha")
        assert fields[5:] == ["r", str(alpha)]
        output(owner, "share", "preset", "alpha", "rw")
        rejected(owner, "control", "allow-share", fields[1])
        rejected(owner, "control", "allow-share", fields[1], "always")
        ticket = output(owner, "control", "pending").split("\t")[1]
        assert ticket != fields[1]
        assert output(owner, "control", "allow-share", ticket, "always") == "ok\n"
        assert pending.wait(4) == 0
        rejected(owner, "control", "allow-share", ticket)
        assert output(guest, "shares") == "alpha\trw\n"
        output(owner, "access", "revoke", guest_key, "alpha")
        def settled(name):
            wait_for(lambda: not any(row.startswith(f"session\t{guest_key}\t{name}\t") and
                                     row.split("\t")[3] for row in output(owner,"control","sessions").splitlines()))

        for duration in ("once", "always"):
            settled("alpha")
            pending, fields = ask("alpha")
            assert fields[5] == "rw"
            rejected(owner, "control", "allow-share", fields[1], "12h")
            rejected(owner, "control", "allow-share", fields[1], "0")
            assert output(owner, "control", "allow-share", fields[1], duration) == "ok\n"
            assert pending.wait(4) == 0
            assert output(guest,*a,"read","which") == "alpha"
            rejected(owner, "control", "allow-share", fields[1], "always")
            if duration == "once":
                assert output(guest,"shares") == ""
                assert f"once\t{guest_key}\talpha" in output(owner,"control","status")
                output(owner,"control","end-once",guest_key,"beta")
                assert output(guest,*a,"read","which") == "alpha"
                output(owner,"control","end-once",guest_key,"alpha")
                settled("alpha")
                rejected(guest,*a,"read","which")
            else:
                assert output(guest,"shares") == "alpha\trw\n"
                output(owner, "access", "revoke", guest_key, "alpha")
            assert output(guest, "shares") == ""
        settled("alpha")
        pending, fields = ask("--pc")
        rejected(owner,"control","allow-share",fields[1])
        output(owner,"control","allow-share",fields[1],"once")
        assert pending.wait(4) == 0 and output(guest,"read","which") == "root"
        rejected(guest,"start","--","/usr/bin/true")
        output(owner,"control","end-once",guest_key)
        settled("")
        rejected(guest,"read","which")
        pending, fields = ask("beta")
        pending.terminate()
        pending.wait(4)
        wait_for(lambda: output(owner, "control", "pending") == "none\n")
        rejected(owner, "control", "allow-share", fields[1])
        output(owner, "access", "grant", guest_key, "alpha", "rwxg")
        rows = output(guest, "shares")
        assert rows == "alpha\trwxg\n", rows
        rejected(owner, "access", "grant", guest_key, "alpha", "rwxg", "120")
        rejected(guest, "--share", "beta", "ping-early", address, guest["ECO_KEY"], server_key)
        output(owner, "access", "grant", guest_key, "beta", "r")
        assert output(owner, "control", "reload") == "ok\n"
        assert output(guest, "shares").endswith("beta\tr\n")
        wait_for(lambda: not any(row.startswith(f"session\t{guest_key}\tbeta\t\t") for row in
                                output(owner,"control","sessions").splitlines()))
        daemon(guest, "--host", "other")
        assert output(guest, "--host", "other", "read", "which") == "beta"
        assert output(selected, "read", "which") == "beta"
        # A discovery-only connection can select a saved grant for one file operation.
        auto = ("--pc",)
        assert output(guest, *auto, "read", beta / "which") == "beta"
        # Exercise a real system alias. Only the test owner and the full-access peer
        # can see this temporary share. Linux commonly has /bin -> usr/bin.
        alias = None
        if sys.platform == "darwin":
            alias = Path(stack.enter_context(tempfile.TemporaryDirectory(dir="/tmp")))
        elif Path("/bin").is_symlink() and Path("/bin").resolve() == Path("/usr/bin"):
            alias = Path("/bin")
        if alias:
            output(owner, "share", "add", "system-test", alias.resolve())
            try:
                assert output(trusted, "stat", alias).startswith("directory\t")
                if sys.platform == "darwin":
                    output(trusted, "put", beta / "which", alias / "new")
                    assert output(trusted, "read", alias / "new") == "beta"
                    (alias / "link").symlink_to(beta)
                    error = rejected(trusted, "read", alias / "link" / "which")
                    assert b"symlink" in error and os.fsencode(alias.resolve()) not in error, error
                else:
                    assert output(trusted, "stat", alias / "true").startswith("file\t")
                error = rejected(guest, *a, "stat", alias)
                assert b"escapes" in error and os.fsencode(alias.resolve()) not in error, error
            finally:
                output(owner, "share", "remove", "system-test")
        assert output(guest, *a, "read", str(alpha) + "//./which") == "alpha"
        assert output(guest, *auto, "stat", alpha / "which").startswith("file\t5\t")
        assert '"which"' in output(guest, *auto, "ls", alpha)
        output(guest, *auto, "put", beta / "which", alpha / "uploaded")
        output(guest, *auto, "get", alpha / "uploaded", base / "downloaded")
        assert (base / "downloaded").read_text() == "beta"
        rejected(guest, *auto, "read", "which")
        assert b"writes are disabled" in rejected(guest, *auto, "put", alpha / "which", beta / "which")
        assert (beta / "which").read_text() == "beta"
        (alpha / "leaf").symlink_to(root / "which")
        (alpha / "back").symlink_to(alpha)
        for path in (root / "which", base / "alpha-other" / "which", alpha / ".." / "root" / "which",
                     alpha / "outside" / "which", alpha / "back" / "which", alpha / "leaf"):
            for args in (("stat", path), ("get", path, base / "downloaded"), ("put", beta / "which", path)):
                error = rejected(guest, *auto, *args)
                assert b"--share alpha stat file.txt" in error and str(base).encode() not in error, error
        assert (alpha / "leaf").is_symlink() and (root / "which").read_text() == "root"
        assert output(guest, *auto, "read", alpha / "which") == "alpha"
        with ThreadPoolExecutor(max_workers=2) as pool:
            def read(flags):
                for _ in range(10):
                    assert output(guest, *flags, "read", "which") == flags[1]
            list(pool.map(read, [a, b]))
        with socket.socket(socket.AF_UNIX) as ipc:
            ipc.settimeout(3)
            ipc.connect(control)
            ipc.sendall(b"\x07")
            assert output(guest, *b, "read", "which") == "beta"
            ipc.sendall(b"\x00\x17status")
            sessions = read_message(ipc).decode()
            for name in ("alpha", "beta"):
                assert f"session\t{guest_key}\t{name}\t" in sessions, sessions
        for path in ("../beta/which", "outside/which", str(beta / "which")):
            rejected(guest, *a, "read", path)
        rejected(guest, *b, "run", "--", "/usr/bin/true")
        rejected(guest, *b, "put", alpha / "which", "which")
        assert output(guest, *a, "run", "--sh", "--", "cat which") == "alpha"
        rejected(guest, *a, "run", "--", "/bin/cat", str(beta / "which"))
        job = output(guest, *a, "start", "--sh", "--", "cat which").strip()
        assert output(guest, *a, "attach", job) == "alpha"
        rejected(guest, *b, "attach", job)
        assert b"desktop" in rejected(guest, *a, "desktop", "info")
        cli(*a, "put", beta / "which", "copy", env=guest)
        assert (alpha / "copy").read_text() == "beta"
        if sys.platform == "linux":
            sandbox(guest, True)
        # Downgrading a grant must also stop an upload on the unscoped connection.
        digest = bytes.fromhex(output(guest, *a, "hash", "which"))
        with socket.socket(socket.AF_UNIX) as ipc:
            ipc.settimeout(4)
            ipc.connect(selection(guest, *auto)["socket"])
            send_message(ipc, 5, os.fsencode(alpha / "stale"))
            assert read_message(ipc)[0] == READY
            send_message(ipc, 16, b"alpha")
            output(owner, "access", "grant", guest_key, "alpha", "rx")
            send_message(ipc, 17, digest)
            assert read_message(ipc)[0] == FAILURE
        assert not (alpha / "stale").exists()
        output(owner, "control", "reload")
        if sys.platform == "linux":
            sandbox(guest, False)
        assert output(guest, *a, "run", "--sh", "--", "cat which") == "alpha"
        rejected(guest, *a, "run", "--sh", "--", "echo nope > locked")
        assert not (alpha / "locked").exists()
        output(owner, "access", "grant", guest_key, "alpha", "rwxg")
        output(owner, "control", "reload")
        start = time.monotonic()
        work = stack.enter_context(background(*a, "run", "--sh", "--", "touch started; sleep 8; touch late", env=guest))
        wait_for((alpha / "started").exists)
        output(owner, "access", "revoke", guest_key, "alpha")
        assert work.wait(4) != 0 and time.monotonic() - start < 6
        assert not (alpha / "late").exists()
        assert output(guest, "shares") == "beta\tr\n"
        error = rejected(guest, *auto, "stat", alpha / "which")
        assert b"--share beta" in error and b"alpha" not in error, error
        assert output(guest, *b, "read", "which") == "beta"
        output(owner, "access", "revoke", guest_key, "beta")
        output(owner, "control", "reload")
        assert not output(guest, "shares")
        assert f"{guest_key}\tbeta\t" not in output(owner, "control", "sessions")
        output(owner, "access", "grant", guest_key, "alpha", "r")
        for role in ("full", "guest"):
            output(owner, "access", "set", guest_key, role)
            assert f"grant\t{guest_key}\talpha\tr\n" in output(owner, "access", "list", guest_key)
        output(owner, "share", "remove", "alpha")
        assert "alpha" not in output(owner, "share", "list")
        output(guest, "host", "remove", "other")
        rejected(guest, "--host", "other", "status")
        policy = base / "owner" / "policy.conf"
        policy.write_text("invalid\n")
        rejected(owner, "control", "reload")
        assert output(owner, "control", "sessions") == "none\n"
        policy.unlink()
        rejected(owner, "control", "reload")
    print("shares, control, selection, concurrent scopes and revocation passed")


if __name__ == "__main__":
    with ThreadPoolExecutor() as both:
        for part in [both.submit(two_way), both.submit(shares)]:
            part.result()
