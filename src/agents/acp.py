"""ACP v1 over stdio. The project, approval UI and provider selection stay local."""
from __future__ import annotations

import queue
import signal
import sys
import threading
import uuid
from pathlib import Path

from common import EFFORTS, STALL, Beat, Error, MAX_PROMPT, eco_info, images, read, send, target
from local import Local
from mcp_client import Servers
from tools import KINDS, validate

APPROVAL = 1800


def reply(rid, result):
    send({"jsonrpc": "2.0", "id": rid, "result": result})


def failed(rid, message, code=-32603):
    send({"jsonrpc": "2.0", "id": rid, "error": {"code": code, "message": message}})


def prompt_content(blocks):
    """Text and images, within what the agent computer accepts."""
    values, pictures = [], []
    for part in blocks:
        resource = part["resource"] if part["type"] == "resource" else {}
        if part["type"] == "text":
            values.append(part["text"])
        elif part["type"] == "resource_link":
            values.append(part["uri"])
        elif "text" in resource:
            values.append(resource["text"])
        elif part["type"] == "image":
            pictures.append({"data": part.get("data"), "mimeType": part.get("mimeType")})
        else:
            raise Error("Only text, images and text resources are supported")
    text = "\n".join(values)
    if len(text.encode()) > MAX_PROMPT:
        raise Error("The text of a prompt must fit in 512 KiB")
    if not text.strip() and not pictures:
        raise Error("A prompt must contain text or an image")
    return [{"type": "text", "text": text}] + [{"type": "image", **p} for p in images(pictures)]


class Session:
    def __init__(self, owner, params, load=None):
        self.owner = owner
        self.cwd = Path(params["cwd"])
        self.cancel = threading.Event()
        self.pending = self.turn = self.channel = None
        self.model = self.effort = "default"
        self.keys = target(owner.host)
        # Without a shared folder the tools run here, in the folder of this session.
        if owner.share:
            self.local = None
        elif self.cwd.is_absolute() and self.cwd.is_dir():
            self.local = Local(self.cwd)
        else:
            raise Error("Open an existing project folder")
        # Their commands and tokens stay in this process.
        self.mcp = Servers(params.get("mcpServers") or [], self.cwd)
        self.remote = load
        try:
            self.history = self.connect(load is not None)
            if load is not None and self.remote != load:
                raise Error("That conversation is not stored on the other computer any more")
        except BaseException:
            self.close()
            raise
        self.id = self.remote

    def connect(self, history=False):
        """Open the agent, with the conversation it had when the other computer still keeps it."""
        owner = self.owner
        extra = {"resume": self.remote, "history": history} if self.remote else {}
        self.channel = owner.connect(owner.host, "acp", provider=owner.provider, share=owner.share,
                                     tools=self.mcp.tools, **extra)
        try:
            if self.keys != self.channel.keys:
                raise Error("Device identities changed. Start a new session")
            hello = self.receive()
            if hello.get("type") != "ready":
                raise Error("Expected a session from Eco")
            self.models, self.remote = hello["models"], hello["session"]
            return hello.get("history", [])
        except BaseException:
            self.channel.close()
            raise

    def reconnect(self):
        self.channel.close()
        before = self.remote
        self.connect()
        if self.model not in [m["modelId"] for m in self.models] or self.effort not in ("default", *self.efforts()):
            raise Error("Selected model unavailable after reconnect")
        if self.remote != before:
            self.update("agent_message_chunk", content={"type": "text", "text":
                        "Eco reconnected with fresh provider context. Earlier actions were not replayed.\n"})

    def receive(self):
        """The next message that is not just a sign of life."""
        while True:
            msg = self.channel.receive(STALL)
            if msg.get("type") not in ("progress", "tool_progress"):
                return msg

    def check_project(self):
        # T3 also opens disposable sessions in a probe directory for model discovery.
        # No prompt may leave this process unless its folder is one the user meant.
        if target(self.owner.host) != self.keys:
            raise Error("Agent computer changed, reconnect")
        if self.local:
            if not self.cwd.is_dir() or self.cwd.resolve() != self.local.root:
                raise Error("The project folder changed. Start a new session")
            return
        peer = self.keys[1]
        policy = [line.split("\t") for line in eco_info("access", "list", peer)]
        # Full access already covers every shared folder. The tools still get only this one.
        if not any(row[:3] in (["peer", peer, "full"], ["grant", peer, self.owner.share]) for row in policy):
            raise Error("Give that computer access to " + self.owner.share + " in Eco first")
        for line in eco_info("share", "list"):
            row = line.split("\t")
            if (row[:2] == ["share", self.owner.share] and self.cwd.is_absolute()
                    and self.cwd.is_dir() and self.cwd.samefile(row[2])):
                return
        raise Error("Open the exact folder shared as " + self.owner.share + " before sending a prompt")

    def efforts(self):
        """Those of the selected model. An older Eco on the other computer names none."""
        return next((m.get("efforts") or [] for m in self.models if m["modelId"] == self.model), [])

    def available_models(self):
        """ACP ModelInfo rows, advertising each model's effort levels in _meta."""
        rows = []
        for m in self.models:
            levels = m.get("efforts") or []
            row = {"modelId": m["modelId"], "name": m["name"]}
            if levels:
                row["_meta"] = {
                    "reasoningEfforts": [{"value": "default", "label": "CLI default"}]
                    + [{"value": e, "label": EFFORTS.get(e, e)} for e in levels],
                    "reasoningEffort": "default",
                }
            else:
                row["_meta"] = {"supportsReasoningEffort": False}
            row["_meta"]["model_confirmed"] = False
            rows.append(row)
        return rows

    def options(self):
        # ACP v1 names it id. Older versions of T3 Code read configId.
        rows = [{"id": "model", "configId": "model", "category": "model", "type": "select", "name": "Model",
                 "currentValue": self.model,
                 "options": [{"value": m["modelId"], "name": m["name"]} for m in self.models]}]
        if levels := self.efforts():
            rows.append({"id": "effort", "configId": "effort", "category": "thought_level", "type": "select",
                         "name": "Effort", "currentValue": self.effort,
                         "options": [{"value": "default", "name": "CLI default"}] +
                                    [{"value": e, "name": EFFORTS.get(e, e)} for e in levels]})
        return rows

    def choose_model(self, value):
        effort = None
        if value not in [m["modelId"] for m in self.models]:
            # Antigravity has a model for each effort, and a choice saved before names one of those.
            value, effort = next(((m["modelId"], e) for m in self.models for e in m.get("efforts") or []
                                  if value == m["modelId"] + "-" + e), (None, None))
            if value is None:
                raise Error("Unknown model")
        self.model = value
        if effort or self.effort not in self.efforts():
            self.effort = effort or "default"

    def choose_effort(self, value):
        if value not in ("default", *self.efforts()):
            raise Error("The selected model does not take that effort")
        self.effort = value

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
            decision = responses.get(timeout=APPROVAL)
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
        proxied = key in self.mcp.routes
        if proxied:
            if not isinstance(args, dict):
                raise Error("Invalid tool arguments")
            kind = "other"
            title = " · ".join((self.mcp.routes[key][0].label, self.mcp.routes[key][1]))
        else:
            validate(key, args)
            kind = KINDS[key]
            title = f"{key} · " + (f"[{args['cwd']}] {args['command']}" if kind == "execute" else args["path"])
        call = {"toolCallId": ident, "title": title, "kind": kind, "rawInput": args, "status": "pending"}
        if "path" in args and not proxied:
            call["locations"] = [{"path": str(self.cwd / args["path"])}]
        self.update("tool_call", **call)
        remote = not self.local and not proxied
        with Beat(self.channel.write, {"type": "tool_progress", "id": ident}):
            allowed = (kind in ("read", "search") or self.approve(call)) and not self.cancel.is_set()
            self.check_project()
            if allowed:
                self.update("tool_call_update", toolCallId=ident, status="in_progress")
            if remote:
                self.channel.write({"type": "allow", "id": ident, "allow": allowed})
            else:
                ok, text, pictures = self.execute(key, args, proxied) if allowed else (
                    False, "Operation denied by client", [])
                if self.cancel.is_set():
                    raise Error("Canceled")
                self.channel.write({"type": "result", "id": ident, "ok": ok, "text": text, "images": pictures})
        if remote:
            result = self.receive()
            if result.get("type") != "result" or result.get("id") != ident:
                raise Error("Unexpected tool result")
            ok, text, pictures = result["ok"], result["text"], images(result["images"])
        self.update("tool_call_update", toolCallId=ident, status="completed" if ok else "failed",
                    content=[{"type": "content", "content": block} for block in (
                        {"type": "text", "text": text}, *({"type": "image", **p} for p in pictures))])

    def execute(self, key, args, proxied):
        if proxied:
            return self.mcp.call(key, args, self.cancel)
        try:
            return (True, *self.local.execute(key, args))
        except Error as exc:
            return False, str(exc), []
        except UnicodeError:
            return False, "The file is not UTF-8 text", []
        except (OSError, ValueError):
            return False, "Failed to execute Eco tool", []

    def prompt(self, rid, content):
        report = {"model": self.model, "model_confirmed": False}
        try:
            if not self.channel.alive():
                self.reconnect()
            message = {"type": "prompt", "content": content, "model": self.model, "effort": self.effort}
            if self.cancel.is_set():
                raise Error("Canceled")
            try:
                self.channel.write(message)
            except Error:
                # The connection was gone, so the agent did not get it.
                self.reconnect()
                self.channel.write(message)
            while not self.cancel.is_set():
                msg = self.receive()
                if msg["type"] == "done":
                    if isinstance(msg.get("model"), str) and msg["model"]:
                        report = {"model": msg["model"], "model_confirmed": msg.get("model_confirmed") is True}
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
        if self.cancel.is_set():
            # stop() closed the channel it knew. A reconnection in progress opened another one.
            self.channel.close()
        self.turn = None
        reply(rid, {"stopReason": reason, "_meta": report})

    def stop(self):
        """End the turn, with the command that it is running here and the agent on the other side."""
        self.cancel.set()
        if self.local:
            self.local.stop()
        if pending := self.pending:
            self.respond(pending[0], {})
        if self.channel:
            self.channel.close()

    def close(self):
        self.stop()
        if turn := self.turn:
            turn.join(5)
        self.mcp.close()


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
                        "version": "1"}, "agentCapabilities": {"loadSession": True,
                        "promptCapabilities": {"embeddedContext": True, "image": True},
                        "mcpCapabilities": {"http": True, "sse": False},
                        "sessionCapabilities": {"close": {}}}, "authMethods": []})
            return
        if method in ("session/new", "session/load"):
            load = params["sessionId"] if method == "session/load" else None
            if old := self.sessions.pop(load, None):
                old.close()
            if len(self.sessions) >= 8:
                raise Error("Close an Eco session before starting another")
            s = Session(self, params, load)
            self.sessions[s.id] = s
            for row in s.history:
                s.update(row["role"] + "_message_chunk", content={"type": "text", "text": row["text"]})
            reply(rid, {**({} if load else {"sessionId": s.id}),
                        "models": {"currentModelId": s.model, "availableModels": s.available_models()},
                        "configOptions": s.options()})
            return
        if "id" not in msg and method != "session/cancel":
            return
        s = self.sessions.get(params.get("sessionId"))
        if not s:
            if "id" in msg:
                failed(rid, "Unknown method or session", -32601)
            return
        if method in ("session/cancel", "session/close"):
            if method == "session/close":
                self.sessions.pop(s.id).close()
            elif s.turn:
                s.stop()
            if "id" in msg:
                reply(rid, {})
        elif s.turn:
            raise Error("A prompt is already running in this session")
        elif method in ("session/set_model", "session/set_config_option"):
            if method == "session/set_model":
                s.choose_model(params["modelId"])
            elif params["configId"] in ("model", "effort"):
                (s.choose_model if params["configId"] == "model" else s.choose_effort)(params["value"])
            else:
                raise Error("Only the model and its effort can be selected")
            reply(rid, {} if method == "session/set_model" else {"configOptions": s.options()})
        elif method == "session/prompt":
            s.check_project()
            content = prompt_content(params["prompt"])
            s.cancel.clear()
            if s.local:
                s.local.resume()
            s.turn = threading.Thread(target=s.prompt, args=(rid, content), daemon=True)
            s.turn.start()
        else:
            failed(rid, "Unsupported method", -32601)

    def serve(self):
        # End the running command and the MCP servers too when T3 stops this process.
        signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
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
