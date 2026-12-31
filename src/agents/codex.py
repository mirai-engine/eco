"""Codex app-server. No default executor, built-in tools or inherited MCP.

A thread with only our tools is always ephemeral, and thread/resume gives a saved one the
shell of this computer back. So a conversation continues in a new isolated thread that
receives its earlier messages."""
from __future__ import annotations

from common import Child, Error, model_report, provider_env
from tools import INSTRUCTIONS, LIMIT, TOOLS


def url(picture):
    return f"data:{picture['mimeType']};base64,{picture['data']}"


class Codex(Child):
    def __init__(self, exe, cwd, tools=()):
        super().__init__([exe, "app-server", "--listen", "stdio://"], cwd, provider_env())
        self.seq = 0
        self.thread = self.thread_model = None
        self.cwd = cwd
        self.tools = [*TOOLS, *tools]
        self.session = self.effort = None
        self.usual = {}  # The effort of each model when nobody chooses one.

    @classmethod
    def open(cls, exe, cwd, tools, session):
        proc = cls(exe, cwd, tools)
        try:
            proc.initialize()
        except BaseException:
            proc.close()
            raise
        proc.session = session
        return proc

    def initialize(self):
        self.rpc("initialize", {"clientInfo": {"name": "eco", "title": "Eco", "version": "1"},
                                "capabilities": {"experimentalApi": True}})
        self.write({"method": "initialized"})

    def rpc(self, method, params):
        self.seq += 1
        self.write({"id": self.seq, "method": method, "params": params})
        while True:
            row = self.next(20)
            if "method" in row:
                if "id" in row:
                    self.reject(row)
                continue
            if row.get("id") == self.seq:
                if "error" in row:
                    raise Error(f"Codex refused {method}. Check sign-in, version and isolation support.")
                return row["result"]

    def reject(self, row):
        self.write({"id": row["id"], "error": {"code": -32601, "message": "Unsupported in Eco"}})

    def discover(self):
        account = self.rpc("account/read", {"refreshToken": False})
        logged_in = bool(account.get("account")) or account.get("requiresOpenaiAuth") is False
        return logged_in, self.models() if logged_in else []

    def models(self):
        page = self.rpc("model/list", {"limit": 100})
        rows = []
        for m in page.get("data", []):
            if not m.get("model") or m.get("hidden"):
                continue
            levels = [e.get("reasoningEffort") for e in m.get("supportedReasoningEfforts") or []]
            rows.append((m["model"], m.get("displayName") or m["model"], levels))
            self.usual[m["model"]] = m.get("defaultReasoningEffort")
            if m.get("isDefault"):
                rows.append(("default", "", levels))
                self.usual[None] = m.get("defaultReasoningEffort")
        return rows

    def usage(self):
        return self.rpc("account/rateLimits/read", {})

    def start(self, model):
        params = {"cwd": self.cwd, "ephemeral": True, "environments": [],
                  "isolatedDynamicTools": True, "baseInstructions": "You are a coding assistant.",
                  "developerInstructions": INSTRUCTIONS, "approvalPolicy": "never",
                  # Codex cuts the middle out of longer results. This fits a page of eco_read.
                  "config": {"tool_output_token_limit": LIMIT // 4 + 1000},
                  "dynamicTools": [dict(t, type="function", deferLoading=False) for t in self.tools]}
        if model:
            params["model"] = model
        result = self.rpc("thread/start", params)
        # Older app-servers ignore unknown params. Never send a prompt unless acknowledged.
        if result.get("isolatedDynamicTools") is not True:
            raise Error("Codex did not confirm isolatedDynamicTools. Update Codex before using Eco.")
        thread = result["thread"]["id"]
        text, pictures = self.session.context()
        if text:
            self.rpc("thread/inject_items", {"threadId": thread, "items": [
                {"type": "message", "role": "user", "content": [{"type": "input_text", "text": text}] + [
                    {"type": "input_image", "image_url": url(p)} for p in pictures]}]})
        self.thread = thread
        self.thread_model = result.get("model")

    def prompt(self, text, pictures, model, effort, workspace):
        if not self.thread:
            self.start(model)
        self.session.user(text, pictures)
        params = {"threadId": self.thread, "input": [{"type": "text", "text": text}] * bool(text.strip()) + [
            {"type": "image", "url": url(p)} for p in pictures]}
        if model:
            params["model"] = model
        # A turn passes its effort on to the next ones, so going back to the usual one takes its name.
        if chosen := effort or (self.usual.get(model) if self.effort else None):
            params["effort"] = chosen
        self.effort = effort
        started = self.rpc("turn/start", params)["turn"]
        turn = started["id"]
        # Starting and rerouting describe the plan. Only a response confirms execution.
        selected = model or started.get("model") or self.thread_model
        actual = None
        streamed = set()
        while True:
            row = self.next(1800)
            method, p = row.get("method"), row.get("params", {})
            if "id" in row and method:
                if (method != "item/tool/call" or p.get("threadId") != self.thread or
                        p.get("turnId") != turn or p.get("namespace")):
                    self.reject(row)
                    continue
                ok, result, shown = workspace.call(p.get("tool"), p.get("arguments"))
                self.write({"id": row["id"], "result": {"success": ok, "contentItems": [
                    {"type": "inputText", "text": result}, *({"type": "inputImage", "imageUrl": url(i)}
                                                           for i in shown)]}})
            elif p.get("threadId") != self.thread:
                continue
            elif method == "model/rerouted" and p.get("turnId") == turn:
                selected = p.get("toModel") or selected
            elif method == "item/agentMessage/delta":
                streamed.add(p.get("itemId"))
                workspace.say(p["delta"])
            elif method == "item/completed":
                item = p["item"]
                if item.get("type") == "agentMessage" and p.get("turnId", turn) == turn:
                    if p.get("turnId") == turn:
                        actual = item.get("model") or actual
                    if item.get("id") not in streamed:
                        workspace.say(item["text"])
            elif method == "turn/completed" and p["turn"]["id"] == turn:
                if p["turn"].get("status") != "completed":
                    raise Error("Codex turn failed or was interrupted. Check the account and model.")
                return model_report(selected, p["turn"].get("model"), p.get("model"), actual)
