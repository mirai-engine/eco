"""Conversations of one device, kept on the agent computer so that they can continue later.

They live in ECO_HOME/agent-sessions/PEER/SESSION, where PEER is the verified key of the
device. Revoking its access deletes them."""
from __future__ import annotations

import json
import os
import re
import shutil
import time
import uuid
from pathlib import Path

from common import Error, home

KEEP, DAYS = 100, 30
REPLAY = 300_000  # Bytes of the conversation given to a provider that starts again.
RESULT, ARGUMENTS = 16 * 1024, 4 * 1024


def clip(text, limit):
    raw = text.encode(errors="replace")
    return text if len(raw) <= limit else raw[:limit].decode(errors="ignore") + " [truncated]"


def folder(peer):
    if not re.fullmatch("[a-f0-9]{64}", peer):
        raise Error("Invalid device key")
    return home() / "agent-sessions" / peer


def transcripts(native):
    """Where Claude Code keeps a conversation. Its UUID is ours, so nothing else can match."""
    if not isinstance(native, str) or not re.fullmatch("[a-f0-9-]{36}", native):
        return []
    base = Path(os.environ.get("CLAUDE_CONFIG_DIR") or Path.home() / ".claude") / "projects"
    return list(base.glob("*/" + native + ".jsonl"))


def lock(path, seconds):
    """Hold a session until this process ends, even when it is killed."""
    file = open(path, "a+b")
    deadline = time.monotonic() + seconds
    while True:
        try:
            if os.name == "nt":
                import msvcrt
                file.seek(0)
                msvcrt.locking(file.fileno(), msvcrt.LK_NBLCK, 1)
            else:
                import fcntl
                fcntl.flock(file, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return file
        except OSError:
            if time.monotonic() > deadline:
                file.close()
                return None
            time.sleep(.05)


def meta(path):
    try:
        data = json.loads((path / "session.json").read_text())
        return data if isinstance(data, dict) else {}
    except (OSError, ValueError):
        return {}


def delete(path, wait=0):
    """Delete a conversation and what Claude Code wrote about it, unless it is in use."""
    try:
        held = lock(path / "lock", wait)
    except OSError:
        held = None
    if held is None and path.is_dir() and not wait:
        return
    for file in transcripts(meta(path).get("native")):
        shutil.rmtree(file.with_suffix(""), ignore_errors=True)
        file.unlink(missing_ok=True)
        try:
            file.parent.rmdir()
        except OSError:
            pass  # Another conversation is there.
    if held:
        held.close()
    shutil.rmtree(path, ignore_errors=True)


def forget(peer):
    """The owner ended the access of this device. Wait for its workers to stop first."""
    base = folder(peer)
    if base.is_dir():
        for path in base.iterdir():
            delete(path, 3)
        shutil.rmtree(base, ignore_errors=True)


def sweep(base):
    now, rows = time.time(), []
    for path in base.iterdir() if base.is_dir() else []:
        try:
            rows.append(((path / "session.json").stat().st_mtime, path))
        except OSError:
            # Opened to list the models and never used.
            try:
                if now - path.stat().st_mtime > 3600:
                    delete(path)
            except OSError:
                pass
    for i, (changed, path) in enumerate(sorted(rows, reverse=True)):
        if i >= KEEP or now - changed > DAYS * 86400:
            delete(path)


class Session:
    def __init__(self, peer, provider, share, wanted=None):
        base = folder(peer)
        sweep(base)
        self.provider, self.share = provider, share
        self.entries, self.native, self.resumed, self.held = [], None, False, None
        if wanted is not None:
            if not isinstance(wanted, str) or not re.fullmatch("[a-f0-9]{32}", wanted):
                raise Error("Invalid session")
            info = meta(base / wanted)
            if info.get("provider") == provider and info.get("share") == share:
                self.id, self.path, self.native = wanted, base / wanted, info.get("native")
                self.hold()
                self.resumed = True
                self.read()
                return
        self.id = uuid.uuid4().hex
        self.path = base / self.id

    def hold(self):
        self.held = lock(self.path / "lock", 10)
        if self.held is None:
            raise Error("That conversation is open in another window")

    def create(self):
        if not self.path.is_dir():
            for path in (self.path.parent.parent, self.path.parent, self.path):
                path.mkdir(mode=0o700, exist_ok=True)
            self.hold()

    def work(self):
        """Claude Code finds a conversation by its working directory, so that one stays."""
        self.create()
        path = self.path / "work"
        path.mkdir(exist_ok=True)
        return path

    def read(self):
        try:
            with open(self.path / "history.jsonl", encoding="utf-8") as file:
                for line in file:
                    try:
                        self.entries.append(json.loads(line))
                    except ValueError:
                        pass  # The computer stopped while writing the last line.
        except OSError:
            pass

    def save(self):
        self.create()
        data = {"provider": self.provider, "share": self.share, "native": self.native}
        temporary = self.path / "session.json.new"
        temporary.write_text(json.dumps(data))
        os.replace(temporary, self.path / "session.json")

    def add(self, entry):
        self.create()
        self.entries.append(entry)
        with open(self.path / "history.jsonl", "a", encoding="utf-8") as file:
            file.write(json.dumps(entry) + "\n")

    def user(self, text, images):
        self.save()
        self.add({"user": text, "images": images})

    def agent(self, text):
        self.add({"assistant": text})

    def tool(self, name, args, result):
        ok, text, images = result
        if images:
            text += f"\n[{len(images)} images shown]"
        self.add({"tool": name, "arguments": clip(json.dumps(args, ensure_ascii=False), ARGUMENTS),
                  "ok": ok, "result": clip(text, RESULT)})

    def context(self, limit=REPLAY):
        """The conversation for a provider thread that starts again. The latest messages come first
        when not all of them fit."""
        rows, size, images = [], 0, []
        for entry in reversed(self.entries):
            row = json.dumps({k: v for k, v in entry.items() if k != "images"}, ensure_ascii=False)
            size += len(row.encode(errors="replace"))
            if size > limit and rows:
                rows.append('{"note": "Earlier messages omitted"}')
                break
            rows.append(clip(row, limit))
            if len(images) < 4:
                images = (entry.get("images") or [])[:4] + images
        if not rows:
            return "", []
        return ("This conversation started earlier and continues now. These are its messages so far, one JSON "
                "object per line. The tools in it already ran. Do not run them again unless it is needed.\n"
                + "\n".join(reversed(rows)) + "\nEnd of the earlier messages.\n"), images[-4:]

    def history(self):
        """What the user and the agent said, for the client that opens the conversation again."""
        rows, size = [], 0
        for entry in reversed(self.entries):
            role = "user" if "user" in entry else "agent"
            text = entry.get("user", entry.get("assistant"))
            if text:
                size += len(text)
                if size > 1024 * 1024:
                    break
                rows.append({"role": role, "text": text})
        return rows[::-1]

    def __enter__(self):
        return self

    def __exit__(self, *_):
        if self.held:
            self.held.close()
        if not (self.path / "session.json").exists() and self.path.is_dir():
            shutil.rmtree(self.path, ignore_errors=True)
