"""Bounded JSON lines shared by the agent client, worker and provider CLIs."""
from __future__ import annotations

import json
import os
import queue
import re
import subprocess
import sys
import threading
from pathlib import Path

PROVIDERS = ("codex", "claude", "agy")
MAX_LINE = 4 * 1024 * 1024
MAX_PROMPT = 512 * 1024
ECO = sys.argv[1] if len(sys.argv) > 1 else ""
PROTOCOL = 1


class Error(Exception):
    """A safe diagnostic for the peer. Never include raw provider output or secrets."""


def name(value):
    if (not isinstance(value, str) or not re.fullmatch(r"[A-Za-z0-9_.-]{1,64}", value)
            or ".." in value or value == "." or value.startswith("--")):
        raise Error("Expected a named Eco folder or host")
    return value


def encode(data):
    try:
        raw = json.dumps(data, separators=(",", ":"), allow_nan=False, ensure_ascii=False).encode() + b"\n"
    except (TypeError, ValueError, RecursionError):
        raise Error("Invalid JSON value") from None
    if len(raw) > MAX_LINE:
        raise Error("Message too large")
    return raw


def read(stream):
    raw = stream.readline(MAX_LINE + 1)
    if not raw:
        raise EOFError
    if len(raw) > MAX_LINE or not raw.endswith(b"\n"):
        raise Error("Overlong or incomplete message")
    try:
        msg = json.loads(raw)
        if isinstance(msg, dict):
            return msg
    except (ValueError, RecursionError):
        pass
    raise Error("Malformed JSON message")


_write_lock = threading.Lock()


def send(data):
    with _write_lock:
        sys.stdout.buffer.write(encode(data))
        sys.stdout.buffer.flush()


def eco_env(keys=None):
    env = os.environ.copy()
    # Never let the caller's shell selection or one-off pin override the paired host.
    for key in ("ECO_PEER", "ECO_KEY", "ECO_HOST", "ECO_SHARE", "ECO_SOCKET", "ECO_ADDR",
                "ECO_CAPABILITY", "ECO_AGENT_EXPECT"):
        env.pop(key, None)
    if keys:
        env["ECO_AGENT_EXPECT"] = ":".join(keys)
    return env


def provider_env():
    env = {k: v for k, v in os.environ.items() if not k.startswith("ECO_")}
    # GUI launchers often have a system-only PATH. Include common native CLI
    # locations, also for launchers that run /usr/bin/env node.
    paths = [p for p in os.get_exec_path() if os.path.isabs(p)]
    paths.append(str(Path.home() / ".local" / "bin"))
    if os.name == "posix":
        paths.extend(("/opt/homebrew/bin", "/usr/local/bin"))
    env["PATH"] = os.pathsep.join(dict.fromkeys(paths))
    return env


def eco_info(*args):
    try:
        out = subprocess.run([ECO, *args], env=eco_env(), stdin=subprocess.DEVNULL,
                             stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=8)
        if not out.returncode:
            return out.stdout.decode().splitlines()
    except (OSError, UnicodeError, subprocess.TimeoutExpired):
        pass
    raise Error("Cannot read local Eco configuration")


def target(host, share=""):
    flags = ["--share", name(share)] if share else ["--pc"]
    values = dict(line.split("\t", 1) for line in eco_info("--host", name(host), *flags, "whoami"))
    if (values.get("host") != host or values.get("share") != share or
            any(not re.fullmatch("[a-f0-9]{64}", values.get(k, "")) for k in ("peer", "identity"))):
        raise Error("Pair both computers with their server identities first")
    return values["identity"], values["peer"]


def stop(p):
    if p.poll() is None:
        p.terminate()
        try:
            p.wait(2)
        except subprocess.TimeoutExpired:
            p.kill()
            p.wait()


class Child:
    """Read one JSON line at a time, with deadlines even on Windows pipes."""

    def __init__(self, argv, cwd=None, env=None):
        self.inbox = queue.Queue(maxsize=32)
        self.closing = threading.Lock()
        self.done = threading.Event()
        try:
            self.p = subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                      stderr=subprocess.DEVNULL, cwd=cwd, env=env)
        except OSError:
            raise Error("Cannot start " + Path(argv[0]).name) from None
        self.reader = threading.Thread(target=self._drain, daemon=True)
        self.reader.start()

    def _drain(self):
        while not self.done.is_set():
            try:
                msg = read(self.p.stdout)
            except (EOFError, Error, OSError, ValueError):
                msg = None
            while not self.done.is_set():
                try:
                    self.inbox.put(msg, timeout=.2)
                    break
                except queue.Full:
                    pass
            if msg is None:
                return

    def write(self, data):
        try:
            self.p.stdin.write(encode(data))
            self.p.stdin.flush()
        except (OSError, ValueError):
            raise Error("Connection closed") from None

    def next(self, timeout=60):
        try:
            msg = self.inbox.get(timeout=timeout)
        except queue.Empty:
            raise Error("No response before timeout") from None
        if msg is None:
            raise Error("Process closed the channel or sent an invalid response")
        return msg

    def close(self):
        with self.closing:
            if self.done.is_set():
                return
            self.done.set()
            # Wake a concurrent next() even when no further line is coming.
            try:
                self.inbox.put_nowait(None)
            except queue.Full:
                pass
            try:
                self.p.stdin.close()
                self.p.wait(.75)
            except (OSError, subprocess.TimeoutExpired):
                stop(self.p)
            self.reader.join(timeout=1)
            self.p.stdout.close()

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.close()
