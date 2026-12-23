"""Tool calls of a session. By default the caller runs them in its own folder and sends the
result. With --share they go from here through the reverse *named* Eco grant instead."""
from __future__ import annotations

import base64
import subprocess
import threading
import uuid

from common import (ECO, MAX_IMAGE, STALL, Beat, Error, eco_env, image_type, images, name, send, stop)
from tools import LIMIT, RUN_DEFAULT, Output, page, replace_once, validate


def invoke(argv, keys, payload=None, seconds=30, limit=LIMIT, command=False):
    """Cap captured output without buffering an unbounded build log in memory."""
    # Only a shell log includes stderr. Never let warnings become part of a file
    # during a read followed by an edit.
    with subprocess.Popen(argv, env=eco_env(keys), stdout=subprocess.PIPE,
                          stdin=subprocess.PIPE if payload is not None else subprocess.DEVNULL,
                          stderr=subprocess.STDOUT if command else subprocess.DEVNULL) as p:
        timer = threading.Timer(seconds, stop, args=(p,))
        timer.daemon = True
        timer.start()
        try:
            if payload is not None:
                try:
                    p.stdin.write(payload)
                    p.stdin.close()
                except BrokenPipeError:
                    pass
            if command:
                # Keep draining to let side effects finish. Never retry a command.
                output = Output()
                while data := p.stdout.read1(65536):
                    output.add(data)
                return p.wait(), output.text()
            data = p.stdout.read(limit + 1)
            if len(data) > limit:
                raise Error("The file exceeds the size limit. Use a smaller one or a scoped command.")
            return p.wait(), data
        finally:
            timer.cancel()
            stop(p)


class Shared:
    """The named folder of the caller, over a second authenticated connection."""

    def __init__(self, host, identity, peer, share):
        self.host, self.share = name(host), name(share)
        self.keys = identity, peer

    def _call(self, *cmd, payload=None, seconds=30, limit=LIMIT):
        argv = [ECO, "--host", self.host, "--share", self.share, *cmd]
        run = cmd[0] == "run"
        code, data = invoke(argv, self.keys, payload, seconds, limit, run)
        if run:
            if code:
                raise Error(f"Exit {code}. Do not assume the operation had no effect.\n{data}")
            return data or "Exit 0"
        if code:
            raise Error(f"Eco {cmd[0]} failed. Check the path, guest grant and reverse route.")
        return data

    def execute(self, tool, args):
        if tool == "eco_run":
            timeout = args.get("timeout_ms", RUN_DEFAULT)
            return self._call("run", "--no-stdin", "--sh", "--cwd", args["cwd"], "--timeout-ms", str(timeout),
                              "--", args["command"], seconds=timeout / 1000 + 20), []
        path = args["path"]
        if tool == "eco_list":
            return self._call("list", path).decode(), []
        if tool == "eco_read_image":
            data = self._call("read", path, limit=MAX_IMAGE)
            mime = image_type(data)
            if not mime:
                raise Error("Not a PNG, JPEG, WebP or GIF image")
            return f"{path}: {mime}, {len(data)} bytes", [
                {"data": base64.b64encode(data).decode(), "mimeType": mime}]
        if tool == "eco_read":
            return page(self._call("read", path, limit=32 * 1024 * 1024), args), []
        text = args["text"] if tool == "eco_write" else replace_once(
            page(self._call("read", path), {}), args["old"], args["new"])
        self._call("write", path, payload=text.encode())
        return "Saved " + path, []


class Workspace:
    def __init__(self, inbox, proxied, session, shared=None):
        self.inbox, self.session, self.shared = inbox, session, shared
        self.names = {t["name"] for t in proxied}
        self.said = ""

    def say(self, text):
        send({"type": "text", "text": text})
        self.said += text

    def flush(self):
        if self.said:
            self.session.agent(self.said)
            self.said = ""

    def answer(self, token, kind):
        """Wait for as long as the caller keeps saying that it is working on this call."""
        while True:
            msg = self.inbox.next(STALL)
            if msg.get("type") == "tool_progress":
                continue
            if msg.get("id") != token or msg.get("type") != kind:
                raise Error("Unexpected answer to a tool call")
            return msg

    def call(self, tool, args):
        """Return whether it worked, its text and its images."""
        self.flush()
        try:
            if tool in self.names:
                if not isinstance(args, dict):
                    raise Error("Invalid tool arguments")
            else:
                validate(tool, args)
        except (Error, TypeError, UnicodeError) as exc:
            return False, str(exc) or "Invalid tool arguments", []
        token = uuid.uuid4().hex
        send({"type": "tool", "id": token, "tool": tool, "args": args})
        if self.shared and tool not in self.names:
            result = self.reverse(token, tool, args)
        else:
            msg = self.answer(token, "result")
            if type(msg.get("ok")) is not bool or not isinstance(msg.get("text"), str):
                raise Error("Invalid tool result")
            result = msg["ok"], msg["text"], images(msg.get("images", []))
        self.session.tool(tool, args, result)
        return result

    def reverse(self, token, tool, args):
        ok, text, pictures = False, "Operation denied by client", []
        if self.answer(token, "allow").get("allow") is True:
            try:
                with Beat(send, {"type": "tool_progress", "id": token}):
                    text, pictures = self.shared.execute(tool, args)
                ok = True
            except Error as exc:
                text = str(exc)
            except (OSError, UnicodeError, ValueError):
                text = "Failed to execute Eco tool or decode UTF-8 output"
        send({"type": "result", "id": token, "ok": ok, "text": text, "images": pictures})
        return ok, text, pictures
