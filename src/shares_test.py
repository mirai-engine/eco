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
            rejected(server, "control", "approve", wrong, "trusted")
            rejected(server, "control", "deny", wrong)
            rejected(server, "control", "approve", code, "invalid")
            assert re.fullmatch(r"[0-9a-f]{32}", ticket)
            if stale:
                rejected(server, "control", "approve", f"{code}@{stale}", "trusted")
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
            rejected(server, "control", "approve", code, "trusted")
            return ticket
        finally:
            if process.poll() is None:
                process.kill()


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


def two_way():
    from desktop_test import DesktopHelper, Queue, Thread, ThreadingUnixStreamServer, read_images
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
        ask(right,studio,left,"work","once")
        assert output(right,*work,"read","which") == "studio"
        rejected(right,*work,"desktop","info")
        ask(left,mac,right,"--pc","deny")
        rejected(left,*mac,"read","which")
        ask(left,mac,right,"--view","once")
        assert output(left,*mac,"desktop","info")
        assert cli(*mac,"desktop","capture","--format","png",env=left).stdout == helper.png
        assert helper.requests.qsize() == 2
        for args in (("move","1","1"), ("key","a"), ("type","a"*3000),
                     ("clipboard","get"), ("clipboard","set","sample"), ("clipboard","set","z"*3000)):
            assert b"Full PC" in rejected(left,*mac,"desktop",*args)
        with socket.socket(socket.AF_UNIX) as control:
            control.settimeout(4)
            control.connect(selection(left,*mac)["socket"])
            send_message(control,31,bytes([2,14]))
            assert b"Full PC" in read_message(control)
        assert helper.requests.qsize() == 2
        rejected(left,*mac,"read","which")
        def watch_once():
            with subprocess.Popen([BINARY,*mac,"desktop","stream","6"],env=left,
                                  stdout=subprocess.PIPE) as video:
                try:
                    assert read_images(video.stdout,1)
                finally:
                    video.terminate()
                    video.wait(timeout=4)
            wait_for(lambda: output(right,"control","sessions") == "none\n")
        watch_once()
        rejected(left,*mac,"desktop","info")
        ask(left,mac,right,"--view","always")
        assert output(left,*mac,"desktop","info")
        ask(left,mac,right,"--pc","deny")
        assert b"Full PC" in rejected(left,*mac,"desktop","clipboard","get")
        ask(left,mac,right,"--pc","once")
        assert output(left,*mac,"desktop","clipboard","get") == "remote clipboard"
        watch_once()
        assert b"Full PC" in rejected(left,*mac,"desktop","clipboard","get")
        assert output(left,*mac,"desktop","info")
        rejected(left,*mac,"read","which")
        output(right,"access","view",lk,"revoke")
        wait_for(lambda: output(right,"control","sessions") == "none\n")
        rejected(left,*mac,"desktop","info")
        ask(left,mac,right,"--pc","always")
        assert output(left,*mac,"read","which") == "mac"
        assert output(left,*mac,"desktop","clipboard","get") == "remote clipboard"
        output(left,*mac,"desktop","key","a")
        assert "Approved" in output(left,*mac,"request","--pc")
        assert output(left,*mac,"desktop","info")
        assert "Approved" in output(left,*mac,"request","--view")
        assert output(right,"control","pending") == "none\n"
        rejected(right,*studio,"read","which")
    print("Two-way pairing, independent folders, View only and Full PC checks passed")


def main():
    two_way()
    with tempfile.TemporaryDirectory(prefix="m1-", dir=BINARY.parent) as tmp, ExitStack() as stack:
        base = Path(tmp).resolve()
        clean = {k: v for k, v in os.environ.items() if not k.startswith("ECO_")}
        control = str(base / "ctl")
        owner = dict(clean, ECO_HOME=str(base / "owner"), ECO_CONTROL_SOCKET=control, ECO_BULK_TCP="1")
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
        pair(owner, trusted, address, "admin", trusted_key, "trusted")
        assert "trusted" in output(owner, "access", "list", trusted_key)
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
        rejected(owner, "share", "preset", "alpha", "rr", "3600")
        rejected(owner, "share", "preset", "alpha", "r", "60")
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
        assert fields[5:] == ["r", "3600", str(alpha)]
        rejected(guest, "request", "beta")
        assert output(guest, "shares") == ""
        output(owner, "share", "preset", "alpha", "rw", "21600")
        rejected(owner, "control", "allow-share", fields[1])
        rejected(owner, "control", "allow-share", fields[1], "always")
        ticket = output(owner, "control", "pending").split("\t")[1]
        assert ticket != fields[1]
        assert output(owner, "control", "allow-share", ticket) == "ok\n"
        assert pending.wait(4) == 0
        rejected(owner, "control", "allow-share", ticket)
        assert output(guest, "shares").startswith("alpha\trw\t21")
        output(owner, "access", "revoke", guest_key, "alpha")
        def settled(name):
            wait_for(lambda: not any(row.startswith(f"session\t{guest_key}\t{name}\t") and
                                     row.split("\t")[3] for row in output(owner,"control","sessions").splitlines()))

        for duration in ("once", "always"):
            settled("alpha")
            pending, fields = ask("alpha")
            assert fields[5:7] == ["rw", "21600"]
            rejected(owner, "control", "allow-share", fields[1], "forever")
            rejected(owner, "control", "allow-share", fields[1], "0")
            assert output(owner, "control", "allow-share", fields[1], duration) == "ok\n"
            assert pending.wait(4) == 0
            assert output(guest,*a,"read","which") == "alpha"
            rejected(owner, "control", "allow-share", fields[1], "always")
            if duration == "once":
                assert output(guest,"shares") == ""
                assert f"once\t{guest_key}\talpha" in output(owner,"control","status")
                output(owner,"control","end-once",guest_key)
                settled("alpha")
                rejected(guest,*a,"read","which")
            else:
                assert output(guest,"shares") == "alpha\trw\t0\n"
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
        output(owner, "access", "grant", guest_key, "alpha", "rwxg", "120")
        rows = output(guest, "shares")
        assert re.fullmatch(r"alpha\trwxg\t[1-9][0-9]*\n", rows) and str(base) not in rows, rows
        rejected(guest, "--share", "beta", "ping-early", address, guest["ECO_KEY"], server_key)
        output(owner, "access", "grant", guest_key, "beta", "r")
        assert output(owner, "control", "reload") == "ok\n"
        assert output(guest, "shares").endswith("beta\tr\t0\n")
        wait_for(lambda: not any(row.startswith(f"session\t{guest_key}\tbeta\t\t") for row in
                                output(owner,"control","sessions").splitlines()))
        daemon(guest, "--host", "other")
        assert output(guest, "--host", "other", "read", "which") == "beta"
        assert output(selected, "read", "which") == "beta"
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
        cli(*a, "put", beta / "which", "copy", env=dict(guest, ECO_BULK_TCP="1"))
        assert (alpha / "copy").read_text() == "beta"
        if sys.platform == "linux":
            sandbox(guest, True)
        output(owner, "access", "grant", guest_key, "alpha", "rx")
        output(owner, "control", "reload")
        if sys.platform == "linux":
            sandbox(guest, False)
        assert output(guest, *a, "run", "--sh", "--", "cat which") == "alpha"
        rejected(guest, *a, "run", "--sh", "--", "echo nope > locked")
        assert not (alpha / "locked").exists()
        output(owner, "access", "grant", guest_key, "alpha", "rwxg", "3")
        output(owner, "control", "reload")
        start = time.monotonic()
        rejected(guest, *a, "run", "--sh", "--", "touch started; sleep 8; touch late")
        assert (alpha / "started").exists() and time.monotonic() - start < 6
        assert not (alpha / "late").exists()
        assert output(guest, "shares") == "beta\tr\t0\n"
        assert output(guest, *b, "read", "which") == "beta"
        output(owner, "access", "revoke", guest_key, "beta")
        output(owner, "control", "reload")
        assert not output(guest, "shares")
        assert f"{guest_key}\tbeta\t" not in output(owner, "control", "sessions")
        output(owner, "access", "set", guest_key, "guest")
        assert "grant" not in output(owner, "access", "list", guest_key)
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
    print("shares, control, selection, concurrent scopes and expiry passed")


if __name__ == "__main__":
    main()
