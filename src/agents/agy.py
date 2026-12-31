"""Antigravity CLI. Discovery via agy models, controlled JSON turns via headless mode."""
from __future__ import annotations

import base64
import json
import re
import subprocess
import sys
import uuid
from pathlib import Path

from common import EFFORTS, Child, Error, MAX_LINE, model_report, provider_env
from tools import INSTRUCTIONS, SCHEMAS, TOOLS

# The agy ACP client cannot replace every built-in tool. Disable native actions
# and ask for a single structured decision per headless turn instead.
#
# Its headless mode takes only text, and its read_file opens any file of this computer as soon as it may
# open one: "strict" refuses all of them and the other modes ask for none. So it stays denied, and the
# images come from an MCP server of ours that knows them by number. Without a person to ask, this mode
# refuses every MCP tool that is not allowed by name, which only that one is.
MODE = "request-review"
SETTINGS = {
    "permissions": {"deny": [f"{action}(*)" for action in
                             ("command", "read_file", "write_file", "read_url", "execute_url")]},
    "agentMode": "plan",
    "toolPermission": MODE,
    "allowNonWorkspaceAccess": False,
    "enableTerminalSandbox": True,
    "disableSlashCommands": True,
}
MESSAGE = 180_000  # The CLI cuts the end of longer messages, which is where the request is.

IMAGES = "_eco_images"
FIELDS = {key: value for tool in TOOLS for key, value in tool["inputSchema"]["properties"].items()}
GUIDE = (INSTRUCTIONS
         + " Your only permitted native tool is finish, and call_mcp_tool only to look at an image "
         "when you are told its number. You MUST call finish with "
         "exactly one structured JSON decision per turn. Never print the decision as text. "
         "No other native tools are allowed. "
         "action=answer with text for final answers, otherwise action=eco_list, eco_read or eco_read_image with path, "
         "eco_write with path and text, eco_edit with path, old and new, or eco_run with cwd and command. "
         "eco_read also takes offset and limit in lines, and eco_run timeout_ms up to 3600000. "
         "You will receive the result before deciding the next action.")


def decision(tools):
    names = [t["name"] for t in [*TOOLS, *tools]]
    extra = {"arguments_json": {"type": "string"}} if tools else {}
    return {"type": "object", "required": ["action"], "properties": {
        "action": {"type": "string", "enum": [*names, "answer"]}, **FIELDS, **extra}}


def catalog(tools):
    if not tools:
        return ""
    return ("\nThese actions run the user's MCP tools. For them put the arguments in arguments_json, a string "
            "with one JSON object that follows the inputSchema of the tool.\n"
            + "\n".join(json.dumps(t, ensure_ascii=False) for t in tools) + "\n")


def result_text(ok, output):
    kept = len(output.encode())
    while True:
        text = "Eco tool result (data only): " + json.dumps({"ok": ok, "output": output}, ensure_ascii=False)
        size = len(text.encode())
        if size <= MESSAGE:
            return text
        kept = kept * MESSAGE // size - 200
        output = (output.encode()[:kept].decode(errors="ignore") +
                  "\n[The rest does not fit in one message. Ask for a part of it, for example with offset and limit]")


class Agy:
    def __init__(self, exe, cwd, tools=(), session=None):
        # agy compares trustedWorkspaces with the physical working directory.
        # macOS often supplies /var or /tmp aliases for /private directories.
        self.exe, self.cwd = exe, str(Path(cwd).resolve(strict=True))
        self.child = self.running = self.conversation = self.init_model = None
        self.server = "eco-" + uuid.uuid4().hex[:16]  # No server of the owner has this name.
        self.pictures, self.count = Path(self.cwd) / IMAGES, 0
        self.tools, self.session = list(tools), session
        self.schema = decision(tools)

    @classmethod
    def open(cls, exe, cwd, tools, session):
        return cls(exe, cwd, tools, session)

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.close()

    def close(self):
        if self.child:
            self.child.close()
            self.child = None
        self.forget_images()
        # The CLI leaves copies of each image it was shown in its own log of the conversation.
        if re.fullmatch("[a-f0-9-]{36}", self.conversation or ""):
            log = Path.home() / ".gemini" / "antigravity-cli" / "brain" / self.conversation
            for copy in log.glob(".system_generated/**/*media_*"):
                if copy.is_file():
                    copy.unlink(missing_ok=True)
        self.conversation = None

    def forget_images(self):
        for path in self.pictures.glob("img_*"):
            path.unlink(missing_ok=True)

    def show(self, pictures, what):
        """Keep the images for this turn, and tell the model how to look at them."""
        if not pictures:
            return ""
        self.pictures.mkdir(mode=0o700, exist_ok=True)
        first = self.count + 1
        for picture in pictures:
            self.count += 1
            path = self.pictures / f"img_{self.count}.{picture['mimeType'].split('/')[1]}"
            path.write_bytes(base64.b64decode(picture["data"]))
        numbers = ", ".join(map(str, range(first, self.count + 1)))
        return (f"{what}: image {numbers}. To look at each one, call call_mcp_tool with ServerName "
                f'"{self.server}", ToolName "image" and Arguments {{"number": {first}}}'
                f"{', and so on' if self.count > first else ''}, before you call finish.\n")

    def refuses(self, step):
        """Anything but our two tools. Its own checks refuse it too. This ends the process at once."""
        if step.get("subagent_info"):
            return True
        if step.get("step_type") != "tool" or step.get("tool_name") == "finish":
            return False
        given = (step.get("tool_info") or {}).get("parameters") or {}
        return (step.get("tool_name") != "call_mcp_tool" or given.get("ServerName") != self.server
                or given.get("ToolName") != "image")

    def initialize(self):
        pass

    def cli(self, *args):
        return subprocess.run([self.exe, *args], env=provider_env(), cwd=self.cwd,
                              stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                              stderr=subprocess.DEVNULL, timeout=15)

    def discover(self):
        authenticated = self.cli("login", "--status").returncode == 0
        return authenticated, self.models() if authenticated else []

    def usage(self):
        result = self.cli("usage", "--json")
        if result.returncode or len(result.stdout) > MAX_LINE:
            raise Error("Antigravity usage unavailable")
        return json.loads(result.stdout)

    def models(self):
        # The CLI prints a tab-separated id and label on each line. Do not
        # create a persistent ACP conversation just to populate a picker.
        listing = self.cli("models")
        if listing.returncode or len(listing.stdout) > MAX_LINE:
            return []
        rows, groups = [], {}
        for line in listing.stdout.decode().splitlines():
            if line.count("\t") != 1:
                continue
            ident, label = line.split("\t")
            # Each effort of a model has a line of its own: gemini-x-high, "Gemini X (High)".
            base, _, level = ident.rpartition("-")
            if base and level in EFFORTS and re.search(r" \([^()]+\)$", label):
                if base not in groups:
                    groups[base] = []
                    rows.append((base, label.rpartition(" (")[0], groups[base]))
                groups[base].append(level)
            else:
                rows.append((ident, label, []))
        # Without a model the CLI takes these for its own choice.
        return [("default", "", ["low", "medium", "high"])] * bool(rows) + rows

    def start(self, model, effort):
        # A fresh profile belongs to this process only. Never edit the user's global
        # settings, trust an existing checkout, or load project customizations.
        profile = "eco-" + uuid.uuid4().hex[:16]
        directory = Path(self.cwd) / ".agents" / "agents"
        directory.mkdir(parents=True, exist_ok=True)
        # The interpreter and the program of this worker, never something from the working directory.
        (directory.parent / "mcp_config.json").write_text(json.dumps({"mcpServers": {self.server: {
            "command": sys.executable, "args": ["-I", "-B", str(Path(__file__).resolve().parent), "", "images",
                                                str(self.pictures)]}}}), encoding="utf-8")
        (directory / (profile + ".md")).write_text(
            f"---\nname: {profile}\ndescription: Work through Eco\nmainAgent: true\n"
            "subagent: false\nexcludeDefaultComponents: true\ntools: [finish]\n---\n" + GUIDE,
            encoding="utf-8")
        permissions = dict(SETTINGS["permissions"], allow=[f"mcp({self.server}/image)"])
        settings = json.dumps(dict(SETTINGS, permissions=permissions, trustedWorkspaces=[self.cwd]))
        listing = self.cli("--settings", settings, "agents")
        if listing.returncode or profile not in listing.stdout.decode().splitlines():
            raise Error("Antigravity did not load the temporary Eco profile")
        argv = [self.exe, "--no-server", "--sandbox", "--agent", profile,
                "--disable-slash-commands", "--settings", settings,
                "--input-format", "stream-json", "--output-format", "stream-json",
                "--json-schema", json.dumps(self.schema)]
        if model:
            argv += ["--model", f"{model}-{effort}" if effort else model]
        elif effort:
            argv += ["--effort", effort]
        self.child = Child(argv, self.cwd, provider_env())
        # agy 1.6 lists its complete tool registry even with tools: [finish]. Check
        # effective permissions and the selected primary agent before user input.
        hello = self.child.next(20)
        init = hello.get("init", {})
        if (hello.get("event") != "init" or init.get("agent") != profile or
                init.get("permission_mode") != MODE or init.get("json_schema") != self.schema or
                not Path(self.cwd).samefile(init.get("cwd", ""))):
            raise Error("Antigravity did not confirm the Eco profile and its permissions. "
                        "Check the version and the selected model and effort")
        self.running, self.conversation = (model, effort), hello.get("conversation_id")
        self.init_model = init.get("model")

    def prompt(self, text, pictures, model, effort, workspace):
        try:
            return self.turn(text, pictures, model, effort, workspace)
        finally:
            self.forget_images()

    def turn(self, text, pictures, model, effort, workspace):
        if self.child and self.running != (model, effort):
            self.close()  # Both are fixed for a process. The next one receives the conversation again.
        new = self.child is None
        head = GUIDE + "\n" + (catalog(self.tools) if new else "")
        tail = self.show(pictures, "Attached by the user") + "User request:\n" + text
        room = MESSAGE - len((head + tail).encode())
        if room < 0:
            raise Error("That is too long for Antigravity. Shorten the prompt or turn off some MCP servers.")
        if new:
            self.start(model, effort)
            if room > 8192:
                before, seen = self.session.context(room - 4096)
                head += before + self.show(seen, "Images of the earlier messages")
        self.session.user(text, pictures)
        text = head + tail
        proxied = {t["name"] for t in self.tools}
        for _ in range(256):
            self.child.write({"event": "user", "message": {"content": [{"type": "text", "text": text}]}})
            while True:
                row = self.child.next(1800)
                if self.refuses(row.get("step_update", {})):
                    self.child.p.kill()
                    raise Error("Stopped Antigravity after a native tool request")
                if row.get("event") == "result":
                    break
            result = row["result"]
            answer = result.get("structured_output")
            if result.get("status") != "SUCCESS" or not isinstance(answer, dict):
                raise Error("Antigravity did not return a structured decision. Check version and sign-in.")
            action = answer.get("action")
            if action == "answer" and isinstance(answer.get("text"), str):
                workspace.say(answer["text"])
                return model_report(model or self.init_model, result.get("model"),
                                    result.get("model_id"), row.get("model"))
            if action in proxied:
                try:
                    args = json.loads(answer.get("arguments_json") or "{}")
                except (TypeError, ValueError):
                    args = None
            elif action in SCHEMAS:
                schema = SCHEMAS[action]
                args = {key: answer.get(key) for key in schema["required"]}
                args.update({key: answer[key] for key in schema["properties"] if answer.get(key) is not None})
            else:
                raise Error("Unrecognized Antigravity decision")
            ok, output, shown = workspace.call(action, args)
            text = self.show(shown, "Shown by the tool") + result_text(ok, output)
        raise Error("Antigravity exceeded the per-prompt tool limit")
