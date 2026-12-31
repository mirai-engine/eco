"""Fixed agent worker on the computer that owns the CLI logins."""
from __future__ import annotations

import os
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from agy import Agy
from claude import Claude
from codex import Codex
from common import (EFFORTS, Beat, Error, Inbox, MAX_PROMPT, PROTOCOL, PROVIDERS, images, provider_env, read, send,
                    target)
from limits import windows
from sessions import Session
from tools import proxied
from workspace import Shared, Workspace

DRIVERS = {"codex": Codex, "claude": Claude, "agy": Agy}
PROBE_ERRORS = (Error, EOFError, KeyError, TypeError, ValueError, AttributeError, OSError, subprocess.TimeoutExpired)


def binary(provider):
    if provider not in PROVIDERS:
        raise Error("Unsupported provider")
    # No executable or path is ever accepted from the remote request.
    override = os.environ.get("ECO_AGENT_" + provider.upper())
    exe = provider + (".exe" if os.name == "nt" else "")
    candidates = [Path(override)] if override else (Path(p) / exe for p in os.get_exec_path(provider_env()))
    for path in candidates:
        if (path.is_absolute() and path.is_file() and os.access(path, os.X_OK)
                and (os.name != "nt" or path.suffix.lower() == ".exe")):
            return str(path)
    return None


def model_list(items):
    """What the CLI offers: rows of an id, a name and the efforts that the model takes."""
    result, efforts = {"default": "CLI default"}, {}
    for key, value, levels in items:
        if (isinstance(key, str) and key.strip() and len(key) <= 160 and key.isprintable() and
                not key.startswith("-") and isinstance(value, str) and value.strip() and value.isprintable()):
            result[key] = value.strip()[:160]
            efforts[key] = [e for e in EFFORTS if e in levels]
        elif key == "default":
            efforts[key] = [e for e in EFFORTS if e in levels]
    return [{"modelId": k, "name": v, "model_confirmed": False, "efforts": efforts.get(k, [])} for k, v in result.items()]


def inspect_agent(provider, usage):
    exe = binary(provider)
    status = {"id": provider, "installed": bool(exe), "authenticated": None,
              "models": [], "windows": []}
    if not exe:
        return status
    try:
        with tempfile.TemporaryDirectory(prefix="eco-probe-") as cwd, DRIVERS[provider](exe, cwd) as proc:
            proc.initialize()
            if usage:
                status["windows"] = windows(provider, proc.usage())
            else:
                status["authenticated"], models = proc.discover()
                status["models"] = model_list(models)
    except PROBE_ERRORS:
        status["unavailable"] = True
    return status


def prompt_content(msg):
    """The text and the images of a prompt."""
    text, pictures = [], []
    for block in msg["content"]:
        if block["type"] == "text" and isinstance(block["text"], str):
            text.append(block["text"])
        elif block["type"] == "image":
            pictures.append(block)
        else:
            raise Error("Invalid prompt")
    text = "\n".join(text)
    if len(text.encode()) > MAX_PROMPT or not (text.strip() or pictures):
        raise Error("Invalid prompt")
    return text, images(pictures)


def run_session(req, host, identity, peer, allowed):
    provider, share = req.get("provider"), req.get("share", "")
    if provider not in allowed:
        raise Error("This agent is not enabled for your device")
    exe = binary(provider)
    if not exe:
        raise Error("Agent executable not found on that computer")
    shared = Shared(host, identity, peer, share) if share else None
    tools = proxied(req.get("tools", []))
    inbox = Inbox(sys.stdin.buffer)
    with Session(peer, provider, share, req.get("resume")) as session, \
            tempfile.TemporaryDirectory(prefix="eco-agent-") as cwd:
        with Beat(send, {"type": "progress"}):
            proc = DRIVERS[provider].open(exe, cwd, tools, session)
        with proc:
            models = model_list(proc.models())
            workspace = Workspace(inbox, tools, session, shared)
            ready = {"type": "ready", "models": models, "session": session.id, "resumed": session.resumed}
            if session.resumed and req.get("history") is True:
                ready["history"] = session.history()
            send(ready)
            while True:
                try:
                    msg = inbox.next(None)
                except Error:
                    return  # The caller left.
                if msg.get("type") == "tool_progress":
                    continue
                model, effort = msg.get("model"), msg.get("effort", "default")
                levels = next((m["efforts"] for m in models if m["modelId"] == model), None)
                if msg.get("type") != "prompt" or levels is None:
                    raise Error("Invalid prompt or unavailable model")
                if effort not in ("default", *levels):
                    raise Error("That model does not take this effort")
                text, pictures = prompt_content(msg)
                with Beat(send, {"type": "progress"}):
                    try:
                        report = proc.prompt(text, pictures, None if model == "default" else model,
                                             None if effort == "default" else effort, workspace)
                    finally:
                        workspace.flush()
                send({"type": "done", **report})


def returns(host, identity, peer):
    try:
        return target(host) == (identity, peer)
    except Error:
        return False


def serve(host, identity, peer, providers, share, usage):
    req = read(sys.stdin.buffer)
    if req.get("version") != PROTOCOL:
        raise Error("Install the same version of Eco on both computers")
    if req.get("peer") != identity or req.get("identity") != peer:
        raise Error("Device identities changed. Pair the computers again")
    allowed = providers.split(",")
    op = req.get("op")
    if op == "usage" and usage != "usage":
        raise Error("Subscription statistics are not shared by this computer")
    if op == "acp" and share != "*" and req.get("share") != share:
        raise Error("Agent access was granted for a different folder. Use --share " + share)
    # Only the tools of a shared folder come back through a connection of this computer.
    if op == "acp" and req.get("share") and not returns(host, identity, peer):
        raise Error("Pair both ways to use --share, or leave it out")
    if op in ("agents", "usage"):
        with ThreadPoolExecutor(max_workers=3) as pool:
            records = list(pool.map(lambda p: inspect_agent(p, op == "usage"), allowed))
        send({"type": op, "agents": records, "share": share, "usage": usage == "usage"})
    elif op == "acp":
        try:
            run_session(req, host, identity, peer, allowed)
        except (Error, EOFError):
            raise
        except PROBE_ERRORS:
            raise Error("Agent protocol failed. Check the CLI version and login on the agent computer.") from None
    else:
        raise Error("Unknown agent operation")
