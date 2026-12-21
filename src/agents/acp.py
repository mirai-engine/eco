"""ACP v1 over stdio. The project, approval UI and provider selection stay local."""
from __future__ import annotations

import queue
import sys
import threading
import time
import uuid
from pathlib import Path

from common import Error, MAX_PROMPT, eco_info, read, send, target
from workspace import validate


def reply(rid, result):
    send({"jsonrpc": "2.0", "id": rid, "result": result})


def failed(rid, message, code=-32603):
    send({"jsonrpc": "2.0", "id": rid, "error": {"code": code, "message": message}})


def text_prompt(blocks):
    values = []
    for part in blocks:
        if part["type"] == "text":
            values.append(part["text"])
        elif part["type"] == "resource_link":
            values.append(part["uri"])
        elif part["type"] == "resource" and "text" in part["resource"]:
            values.append(part["resource"]["text"])
        else:
            raise Error("Only text prompts and text resources are supported")
    text = "\n".join(values)
    if not text.strip() or len(text.encode()) > MAX_PROMPT:
        raise Error("Prompt must contain text and fit in 512 KiB")
    return text


class Session:
    def __init__(self, owner, params):
        self.owner = owner
        self.cwd = Path(params["cwd"])
        self.id = uuid.uuid4().hex
        self.cancel = threading.Event()
        self.pending = self.turn = None
        self.model = "default"
        self.keys = target(owner.host)
        self.connect()

    def connect(self):
        owner = self.owner
        self.channel = owner.connect(owner.host, "acp", provider=owner.provider, share=owner.share)
        try:
            if self.keys != self.channel.keys:
                raise Error("Device identities changed. Start a new session")
            hello = self.channel.receive()
            if hello.get("type") != "ready":
                raise Error("Expected a session from Eco")
            self.models = hello["models"]
        except BaseException:
            self.channel.close()
            raise

    def check_project(self):
        # T3 also opens disposable sessions in a probe directory for model discovery.
        # No prompt may leave this process unless the actual thread root is the share.
        if target(self.owner.host) != self.keys:
            raise Error("Agent computer changed, reconnect")
        peer = self.keys[1]
        policy = [line.split("\t") for line in eco_info("access", "list", peer)]
        # Full access already covers every shared folder. The tools still get only this one.
        if (["peer", peer, "trusted"] not in policy and
                not any(row[:3] == ["grant", peer, self.owner.share]
                        and (int(row[4]) == 0 or int(row[4]) > time.time()) for row in policy)):
            raise Error("Give that computer access to " + self.owner.share + " in Eco first")
        for line in eco_info("share", "list"):
            row = line.split("\t")
            if (row[:2] == ["share", self.owner.share] and self.cwd.is_absolute()
                    and self.cwd.is_dir() and self.cwd.samefile(row[2])):
                return
        raise Error("Open the exact folder shared as " + self.owner.share + " before sending a prompt")

    def options(self):
        return [{"configId": "model", "category": "model", "type": "select", "name": "Model",
                 "currentValue": self.model,
                 "options": [{"value": m["modelId"], "name": m["name"]} for m in self.models]}]

    def update(self, event, **fields):
        send({"jsonrpc": "2.0", "method": "session/update",
              "params": {"sessionId": self.id, "update": {"sessionUpdate": event, **fields}}})

    def approve(self, tool_call):
        request_id = "permit-" + uuid.uuid4().hex
        responses = queue.Queue(maxsize=1)
        self.pending = request_id, responses
        send({"jsonrpc": "2.0", "id": request_id, "method": "session/request_permission",
              "params": {"sessionId": self.id, "toolCall": tool_call,
                         "options": [{"optionId": "allow", "kind": "allow_once", "name": "Allow once"},
                                     {"optionId": "deny", "kind": "reject_once", "name": "Deny"}]}})
        try:
            if self.cancel.is_set():
                return False
            decision = responses.get(timeout=300)
            return decision.get("outcome") == "selected" and decision.get("optionId") == "allow"
        except queue.Empty:
            return False
        finally:
            self.pending = None

    def respond(self, rid, outcome):
        pending = self.pending
        if pending and pending[0] == rid:
            try:
                pending[1].put_nowait(outcome)
            except queue.Full:
                pass

    def tool(self, msg):
        key, ident, args = msg["tool"], msg["id"], msg["args"]
        validate(key, args)
        kind = {"eco_list": "search", "eco_read": "read", "eco_write": "edit",
                "eco_edit": "edit", "eco_run": "execute"}[key]
        what = f"[{args['cwd']}] {args['command']}" if kind == "execute" else args["path"]
        call = {"toolCallId": ident, "title": f"{key} · {what}", "kind": kind,
                "rawInput": args, "status": "pending"}
        if "path" in args:
            call["locations"] = [{"path": str(self.cwd / args["path"])}]
        self.update("tool_call", **call)
        allowed = kind in ("read", "search") or self.approve(call)
        self.check_project()
        if allowed:
            self.update("tool_call_update", toolCallId=ident, status="in_progress")
        self.channel.write({"id": ident, "allow": allowed and not self.cancel.is_set()})
        result = self.channel.receive(180)
        if result.get("type") != "result" or result.get("id") != ident:
            raise Error("Unexpected tool result")
        self.update("tool_call_update", toolCallId=ident,
                    status="completed" if result["ok"] else "failed",
                    content=[{"type": "content", "content": {"type": "text", "text": result["text"]}}])

    def prompt(self, rid, text):
        try:
            if self.channel.done.is_set():
                self.connect()
                if self.model not in [m["modelId"] for m in self.models]:
                    raise Error("Selected model unavailable after reconnect")
                self.update("agent_message_chunk", content={"type": "text", "text":
                            "Eco reconnected with fresh provider context. Earlier actions were not replayed.\n"})
            self.channel.write({"type": "prompt", "text": text, "model": self.model})
            while not self.cancel.is_set():
                msg = self.channel.receive(1800)
                if msg["type"] == "done":
                    break
                if msg["type"] == "text":
                    self.update("agent_message_chunk", content={"type": "text", "text": msg["text"]})
                elif msg["type"] == "tool":
                    self.tool(msg)
                else:
                    raise Error("Unexpected response during prompt")
            reason = "cancelled" if self.cancel.is_set() else "end_turn"
        except (Error, OSError, ValueError, TypeError, KeyError, AttributeError) as exc:
            if not self.cancel.is_set():
                self.channel.close()
                self.turn = None
                failed(rid, str(exc) if isinstance(exc, Error) else "Agent connection failed")
                return
            reason = "cancelled"
        self.turn = None
        reply(rid, {"stopReason": reason})

    def close(self):
        self.cancel.set()
        if pending := self.pending:
            self.respond(pending[0], {})
        self.channel.close()


class ACP:
    def __init__(self, host, share, provider, connect):
        self.host, self.share, self.provider, self.connect = host, share, provider, connect
        self.sessions = {}

    def handle(self, msg):
        method, params, rid = msg.get("method"), msg.get("params", {}), msg.get("id")
        if method is None:
            for session in self.sessions.values():
                session.respond(rid, (msg.get("result") or {}).get("outcome") or {})
            return
        if method == "initialize":
            reply(rid, {"protocolVersion": 1, "agentInfo": {"name": "eco-" + self.provider,
                        "version": "1"}, "agentCapabilities": {"promptCapabilities": {"embeddedContext": True},
                        "sessionCapabilities": {"close": {}}}, "authMethods": []})
            return
        if method == "session/new":
            if len(self.sessions) >= 8:
                raise Error("Close an Eco session before starting another")
            # Never forward client-supplied MCP executables or environment variables.
            s = Session(self, params)
            self.sessions[s.id] = s
            reply(rid, {"sessionId": s.id, "models": {"currentModelId": s.model,
                        "availableModels": s.models}, "configOptions": s.options()})
            return
        if "id" not in msg and method != "session/cancel":
            return
        s = self.sessions.get(params.get("sessionId"))
        if not s:
            if "id" in msg:
                failed(rid, "Unknown method or session", -32601)
            return
        if method in ("session/cancel", "session/close"):
            if s.turn or method == "session/close":
                s.close()
            if method == "session/close":
                self.sessions.pop(s.id, None)
            if "id" in msg:
                reply(rid, {})
        elif s.turn:
            raise Error("A prompt is already running in this session")
        elif method in ("session/set_model", "session/set_config_option"):
            if method == "session/set_config_option" and params["configId"] != "model":
                raise Error("Only model selection is supported")
            model = params["modelId"] if method == "session/set_model" else params["value"]
            if model not in [m["modelId"] for m in s.models]:
                raise Error("Unknown model")
            s.model = model
            reply(rid, {} if method == "session/set_model" else {"configOptions": s.options()})
        elif method == "session/prompt":
            s.check_project()
            text = text_prompt(params["prompt"])
            s.cancel.clear()
            s.turn = threading.Thread(target=s.prompt, args=(rid, text), daemon=True)
            s.turn.start()
        else:
            failed(rid, "Unsupported method", -32601)

    def serve(self):
        try:
            while True:
                msg = read(sys.stdin.buffer)
                try:
                    self.handle(msg)
                except (Error, KeyError, TypeError, ValueError, OSError, AttributeError) as exc:
                    if "id" in msg:
                        failed(msg["id"], str(exc) if isinstance(exc, Error) else "Invalid request", -32602)
        finally:
            for session in self.sessions.values():
                session.close()
