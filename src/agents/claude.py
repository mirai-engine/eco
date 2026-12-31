"""Claude Code stream-json with exactly one in-process SDK MCP server."""
from __future__ import annotations

import json
import subprocess
import uuid

from common import Child, Error, model_report, provider_env
from sessions import transcripts
from tools import INSTRUCTIONS, TOOLS

# A tool runs on the other computer for as long as it needs. Its caller says when it ends.
WAIT = str(65 * 60 * 1000)


def label(model, models):
    """The name with its version. Without nonessential traffic the CLI says "Opus" and leaves
    "Opus 5.6" to the start of the description."""
    if model["value"] == "default":
        same = [m for m in models if m.get("value") not in (None, "default") and m.get("resolvedModel")
                and m["resolvedModel"] == model.get("resolvedModel")]
        return f"Default ({label(same[0], models)})" if same else model.get("displayName") or "default"
    name = model.get("displayName") or model["value"]
    detail = (model.get("description") or "").partition(" · ")[0].strip()
    return detail if detail.startswith(name + " ") else name


class Claude(Child):
    def __init__(self, exe, cwd, tools=(), keep=("--no-session-persistence",)):
        env = provider_env()
        env.update(DISABLE_AUTOUPDATER="1", CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC="1",
                   ENABLE_TOOL_SEARCH="false", MCP_TOOL_TIMEOUT=WAIT,
                   CLAUDE_CODE_MCP_TOOL_IDLE_TIMEOUT=WAIT, CLAUDE_CODE_SDK_MCP_TOOL_IDLE_TIMEOUT=WAIT)
        super().__init__([exe, "-p", "--restricted", "--tools", "", "--strict-mcp-config",
                          "--disable-slash-commands", *keep,
                          "--permission-mode", "dontAsk", "--allowedTools", "mcp__eco__*",
                          "--system-prompt", INSTRUCTIONS, "--verbose", "--input-format",
                          "stream-json", "--output-format", "stream-json"], cwd, env)
        self.exe, self.cwd, self.seq = exe, cwd, 0
        # Without the hint the CLI saves a long result to a file that the model cannot open.
        self.tools = [dict(t, _meta={"anthropic/maxResultSizeChars": 500000}) for t in [*TOOLS, *tools]]
        self.info = {}
        self.model = self.effort = None
        self.session, self.before = None, ("", [])

    @classmethod
    def open(cls, exe, _cwd, tools, session):
        """Continue the saved conversation, or tell a new one what was said."""
        cwd = str(session.work())
        for keep in (("--resume", session.native), None):
            if keep and not transcripts(session.native):
                continue
            if keep is None:
                session.native = str(uuid.uuid4())
                keep = "--session-id", session.native
            proc = cls(exe, cwd, tools, keep)
            try:
                proc.initialize()
            except BaseException as exc:
                proc.close()
                if keep[0] == "--resume" and isinstance(exc, Error):
                    continue
                raise
            proc.session = session
            if keep[0] == "--resume":
                proc.model = ""  # Set it again, the conversation remembers another one.
            else:
                proc.before = session.context()
            return proc

    def mcp(self, msg, workspace):
        reply = {"jsonrpc": "2.0", "id": msg.get("id")}
        method, params = msg.get("method"), msg.get("params", {})
        if "id" not in msg:
            return {}
        if method == "initialize":
            reply["result"] = {"protocolVersion": params["protocolVersion"],
                               "capabilities": {"tools": {}}, "serverInfo": {"name": "eco", "version": "1"}}
        elif method == "tools/list":
            reply["result"] = {"tools": self.tools}
        elif method == "tools/call" and workspace:
            ok, text, pictures = workspace.call(params.get("name"), params.get("arguments"))
            reply["result"] = {"isError": not ok, "content": [
                {"type": "text", "text": text}, *({"type": "image", **p} for p in pictures)]}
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
        rows = [(m["value"], label(m, models), m.get("supportedEffortLevels") or [])
                for m in models if m.get("value")]
        if rows and not any(k == "default" for k, _, _ in rows):
            rows.append(("default", "", rows[0][2]))
        return rows

    def discover(self):
        result = subprocess.run([self.exe, "auth", "status", "--json"], env=provider_env(),
                                cwd=self.cwd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                stderr=subprocess.DEVNULL, timeout=10)
        signed_in = result.returncode == 0 and json.loads(result.stdout).get("loggedIn") is True
        return signed_in, self.models() if signed_in else []

    def usage(self):
        return self.control("get_usage")

    def prompt(self, text, pictures, model, effort, workspace):
        if model != self.model:
            self.control("set_model", model=model or "default")
            self.model = model
        if effort != self.effort:
            # Only for this process. Nothing means what the CLI does by itself.
            self.control("apply_flag_settings", settings={"effortLevel": effort})
            self.effort = effort
        # Literal user content, never an argv fragment, file path or slash command.
        self.session.user(text, pictures)
        before, self.before = self.before, ("", [])
        self.write({"type": "user", "message": {"role": "user", "content": [
            {"type": "text", "text": t} for t in (before[0], text) if t.strip()] + [
            {"type": "image", "source": {"type": "base64", "media_type": p["mimeType"], "data": p["data"]}}
            for p in before[1] + pictures]}})
        emitted = False
        assistant_model = init_model = None
        while True:
            row = self.next(1800)
            kind = row.get("type")
            if kind == "control_request":
                self.handle(row, workspace)
            elif kind == "system" and row.get("subtype") == "init":
                init_model = row.get("model")
                if row.get("session_id") not in (None, self.session.native):
                    self.session.native = row["session_id"]
                    self.session.save()
            elif kind == "assistant":
                assistant_model = row["message"].get("model") or assistant_model
                for block in row["message"]["content"]:
                    if block.get("type") == "text":
                        workspace.say(block["text"])
                        emitted = True
            elif kind == "result":
                if row.get("is_error") or row.get("subtype") != "success":
                    raise Error("Claude turn failed. Check the account and model.")
                if not emitted and row.get("result"):
                    workspace.say(row["result"])
                usage = row.get("modelUsage") or row.get("model_usage")
                single = next(iter(usage)) if isinstance(usage, dict) and len(usage) == 1 else None
                return model_report(model or init_model, assistant_model, row.get("model"), single)
