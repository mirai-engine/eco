"""Codex app-server. No default executor, built-in tools or inherited MCP."""
from __future__ import annotations

from common import Child, Error, provider_env, send
from workspace import INSTRUCTIONS, TOOLS


class Codex(Child):
    def __init__(self, exe, cwd):
        super().__init__([exe, "app-server", "--listen", "stdio://"], cwd, provider_env())
        self.seq = 0
        self.thread = None
        self.cwd = cwd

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
        return [(m["model"], m.get("displayName") or m["model"]) for m in page.get("data", [])
                if m.get("model") and not m.get("hidden")]

    def usage(self):
        return self.rpc("account/rateLimits/read", {})

    def start(self, model):
        params = {"cwd": self.cwd, "ephemeral": True, "environments": [],
                  "isolatedDynamicTools": True, "baseInstructions": "You are a coding assistant.",
                  "developerInstructions": INSTRUCTIONS, "approvalPolicy": "never",
                  "dynamicTools": [dict(t, type="function", deferLoading=False) for t in TOOLS]}
        if model:
            params["model"] = model
        result = self.rpc("thread/start", params)
        # Older app-servers ignore unknown params. Never send a prompt unless acknowledged.
        if result.get("isolatedDynamicTools") is not True:
            raise Error("Codex did not confirm isolatedDynamicTools. Update Codex before using Eco.")
        self.thread = result["thread"]["id"]

    def prompt(self, prompt, model, workspace):
        if not self.thread:
            self.start(model)
        params = {"threadId": self.thread, "input": [{"type": "text", "text": prompt}]}
        if model:
            params["model"] = model
        turn = self.rpc("turn/start", params)["turn"]["id"]
        streamed = set()
        while True:
            row = self.next(1800)
            method, p = row.get("method"), row.get("params", {})
            if "id" in row and method:
                if (method != "item/tool/call" or p.get("threadId") != self.thread or
                        p.get("turnId") != turn or p.get("namespace")):
                    self.reject(row)
                    continue
                ok, text = workspace.call(p.get("tool"), p.get("arguments"))
                self.write({"id": row["id"], "result": {"success": ok,
                            "contentItems": [{"type": "inputText", "text": text}]}})
            elif p.get("threadId") != self.thread:
                continue
            elif method == "item/agentMessage/delta":
                streamed.add(p.get("itemId"))
                send({"type": "text", "text": p["delta"]})
            elif method == "item/completed":
                item = p["item"]
                if item.get("type") == "agentMessage" and item.get("id") not in streamed:
                    send({"type": "text", "text": item["text"]})
            elif method == "turn/completed" and p["turn"]["id"] == turn:
                if p["turn"].get("status") != "completed":
                    raise Error("Codex turn failed or was interrupted. Check the account and model.")
                return
