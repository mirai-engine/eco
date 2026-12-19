"""Claude Code stream-json with exactly one in-process SDK MCP server."""
from __future__ import annotations

import json
import subprocess

from common import Child, Error, provider_env, send
from workspace import INSTRUCTIONS, TOOLS


class Claude(Child):
    def __init__(self, exe, cwd):
        env = provider_env()
        env.update(DISABLE_AUTOUPDATER="1", CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC="1")
        super().__init__([exe, "-p", "--restricted", "--tools", "", "--strict-mcp-config",
                          "--disable-slash-commands", "--no-session-persistence",
                          "--permission-mode", "dontAsk", "--allowedTools", "mcp__eco__*",
                          "--system-prompt", INSTRUCTIONS, "--verbose", "--input-format",
                          "stream-json", "--output-format", "stream-json"], cwd, env)
        self.exe, self.cwd, self.seq = exe, cwd, 0
        self.info = {}
        self.model = None

    def mcp(self, msg, workspace):
        reply = {"jsonrpc": "2.0", "id": msg.get("id")}
        method, params = msg.get("method"), msg.get("params", {})
        if "id" not in msg:
            return {}
        if method == "initialize":
            reply["result"] = {"protocolVersion": params["protocolVersion"],
                               "capabilities": {"tools": {}}, "serverInfo": {"name": "eco", "version": "1"}}
        elif method == "tools/list":
            reply["result"] = {"tools": TOOLS}
        elif method == "tools/call" and workspace:
            ok, text = workspace.call(params.get("name"), params.get("arguments"))
            reply["result"] = {"isError": not ok, "content": [{"type": "text", "text": text}]}
        elif method == "ping":
            reply["result"] = {}
        else:
            reply["error"] = {"code": -32601, "message": "Unsupported Eco method"}
        return reply

    def handle(self, msg, workspace=None):
        req = msg["request"]
        res = {"request_id": msg["request_id"]}
        if req.get("subtype") == "mcp_message" and req.get("server_name") == "eco":
            result = self.mcp(req["message"], workspace)
            res.update(subtype="success", response={"mcp_response": result} if result else {})
        elif req.get("subtype") == "can_use_tool":
            res.update(subtype="success", response={"behavior": "deny", "message": "Use Eco only"})
        else:
            res.update(subtype="error", error="Unsupported control request")
        self.write({"type": "control_response", "response": res})

    def control(self, action, **kwargs):
        self.seq += 1
        self.write({"type": "control_request", "request_id": str(self.seq),
                    "request": {"subtype": action, **kwargs}})
        while True:
            row = self.next(20)
            if row.get("type") == "control_request":
                self.handle(row)
            elif row.get("type") == "control_response":
                res = row["response"]
                if res.get("request_id") == str(self.seq):
                    if res.get("subtype") != "success":
                        raise Error("Claude rejected " + action)
                    return res.get("response", {})

    def initialize(self):
        self.info = self.control("initialize", sdkMcpServers=["eco"])

    def models(self):
        models = self.info.get("models", [])
        return [(m["value"], m.get("displayName") or m["value"]) for m in models if m.get("value")]

    def discover(self):
        result = subprocess.run([self.exe, "auth", "status", "--json"], env=provider_env(),
                                cwd=self.cwd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                stderr=subprocess.DEVNULL, timeout=10)
        signed_in = result.returncode == 0 and json.loads(result.stdout).get("loggedIn") is True
        return signed_in, self.models() if signed_in else []

    def usage(self):
        return self.control("get_usage")

    def prompt(self, prompt, model, workspace):
        if model != self.model:
            self.control("set_model", model=model or "default")
            self.model = model
        # Literal user content, never an argv fragment, file path or slash command.
        self.write({"type": "user", "message": {"role": "user", "content": prompt}})
        emitted = False
        while True:
            row = self.next(1800)
            kind = row.get("type")
            if kind == "control_request":
                self.handle(row, workspace)
            elif kind == "assistant":
                for block in row["message"]["content"]:
                    if block.get("type") == "text":
                        send({"type": "text", "text": block["text"]})
                        emitted = True
            elif kind == "result":
                if row.get("is_error") or row.get("subtype") != "success":
                    raise Error("Claude turn failed. Check the account and model.")
                if not emitted and row.get("result"):
                    send({"type": "text", "text": row["result"]})
                return
