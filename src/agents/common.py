"""Bounded JSON lines shared by the agent client, worker and provider CLIs."""
from __future__ import annotations

import base64
import json
import os
import queue
import re
import subprocess
import sys
import threading
import time
from pathlib import Path

PROVIDERS = ("codex", "claude", "agy")
MAX_LINE = 32 * 1024 * 1024
MAX_PROMPT = 512 * 1024
MAX_IMAGE = 10 * 1024 * 1024  # One image, decoded.
MAX_IMAGES = 16 * 1024 * 1024  # Every image of a prompt or of a tool result, decoded.
MIMES = ("image/png", "image/jpeg", "image/webp", "image/gif")
ECO = sys.argv[1] if len(sys.argv) > 1 else ""
PROTOCOL = 2
# How hard a model thinks, from less to more. Each model says which of these it takes.
EFFORTS = {"none": "None", "minimal": "Minimal", "low": "Low", "medium": "Medium", "high": "High",
           "xhigh": "Extra high", "max": "Max"}


def model_report(selected, *reported):
    """Only provider metadata for this turn can confirm a version, never a menu selection."""
    candidates = [m.strip() for m in reported if isinstance(m, str) and 0 < len(m) <= 160
                  and m.strip() and m.isprintable()]
    for model in candidates:
        if re.search(r"(?:^|[-_. /])(?:v|o)?\d+(?:$|[-_. :/]|[a-z]\b)", model, re.I):
            return {"model": model, "model_confirmed": True}
    if not isinstance(selected, str) or len(selected) > 160 or not selected.isprintable():
        selected = None
    return {"model": next(iter(candidates), selected or "default"), "model_confirmed": False}


def interval(value):
    try:
        return min(max(float(value), .05), 60)
    except ValueError:
        return 15


# Whoever works while the other end waits says so every BEAT seconds. Silence for
# STALL seconds means the connection is dead, however long the work itself takes.
BEAT = interval(os.environ.get("ECO_AGENT_BEAT", "15"))
STALL = 8 * BEAT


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


class Beat:
    """Keep telling the other end that this one is still working."""

    def __init__(self, write, message):
        self.write, self.message = write, message
        self.stop = threading.Event()

    def _run(self):
        while not self.stop.wait(BEAT):
            try:
                self.write(self.message)
            except (Error, OSError, ValueError):
                return

    def __enter__(self):
        threading.Thread(target=self._run, daemon=True).start()
        return self

    def __exit__(self, *_):
        self.stop.set()


def image(data, mime):
    """Check an image received as base64. The type comes from its bytes, not from its label."""
    if mime not in MIMES or not isinstance(data, str) or len(data) > MAX_IMAGE * 4 // 3 + 4:
        raise Error("Use PNG, JPEG, WebP or GIF images of up to 10 MiB")
    try:
        raw = base64.b64decode(data, validate=True)
    except ValueError:
        raw = b""
    found = image_type(raw)
    if not found or len(raw) > MAX_IMAGE:
        raise Error("Use PNG, JPEG, WebP or GIF images of up to 10 MiB")
    return {"data": data, "mimeType": found}, len(raw)


def image_type(raw):
    if raw.startswith(b"\x89PNG\r\n\x1a\n"):
        return "image/png"
    if raw.startswith(b"\xff\xd8\xff"):
        return "image/jpeg"
    if raw[:4] == b"RIFF" and raw[8:12] == b"WEBP":
        return "image/webp"
    if raw[:6] in (b"GIF87a", b"GIF89a"):
        return "image/gif"
    return None


def images(values):
    """Check the images of one message together."""
    if not isinstance(values, list) or len(values) > 32:
        raise Error("Too many images in one message")
    result, total = [], 0
    for value in values:
        checked, size = image(value.get("data"), value.get("mimeType"))
        result.append(checked)
        total += size
    if total > MAX_IMAGES:
        raise Error("The images of one message must fit in 16 MiB")
    return result


def home():
    return Path(os.environ.get("ECO_HOME") or Path.home() / ".eco")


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


class Inbox:
    """Read one JSON line at a time, with deadlines even on Windows pipes."""

    def __init__(self, stream):
        self.stream = stream
        self.inbox = queue.Queue(maxsize=32)
        self.done = threading.Event()
        self.reader = threading.Thread(target=self._drain, daemon=True)
        self.reader.start()

    def _drain(self):
        while not self.done.is_set():
            try:
                msg = read(self.stream)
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

    def next(self, timeout=60, canceled=None):
        """Wait for a message, or without limit with None. Setting canceled ends the wait."""
        end = None if timeout is None else time.monotonic() + timeout
        while True:
            left = None if end is None else max(end - time.monotonic(), 0)
            try:
                msg = self.inbox.get(timeout=left if canceled is None else min(.25, .25 if left is None else left))
                break
            except queue.Empty:
                if canceled is not None and canceled.is_set():
                    raise Error("Canceled") from None
                if left is not None and left <= .25:
                    raise Error("No response before timeout") from None
        if msg is None:
            raise Error("Process closed the channel or sent an invalid response")
        return msg


class Child(Inbox):
    def __init__(self, argv, cwd=None, env=None):
        self.closing = threading.Lock()
        self.writing = threading.Lock()
        try:
            self.p = subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                      stderr=subprocess.DEVNULL, cwd=cwd, env=env)
        except OSError:
            raise Error("Cannot start " + Path(argv[0]).name) from None
        super().__init__(self.p.stdout)

    def write(self, data):
        raw = encode(data)
        try:
            with self.writing:
                self.p.stdin.write(raw)
                self.p.stdin.flush()
        except (OSError, ValueError):
            raise Error("Connection closed") from None

    def alive(self):
        return not self.done.is_set() and self.reader.is_alive()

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
