"""Antigravity CLI. Discovery via agy models, controlled JSON turns via headless mode."""
from __future__ import annotations

import json
import subprocess
import uuid
from pathlib import Path

from common import Child, Error, MAX_LINE, provider_env
from tools import INSTRUCTIONS, SCHEMAS, TOOLS

# The agy ACP client cannot replace every built-in tool. Disable native actions
# and ask for a single structured decision per headless turn instead.
SETTINGS = {
    "permissions": {"deny": [f"{action}(*)" for action in
                             ("command", "read_file", "write_file", "read_url", "execute_url", "mcp")]},
    "agentMode": "plan",
    "toolPermission": "strict",
    "allowNonWorkspaceAccess": False,
    "enableTerminalSandbox": True,
    "disableSlashCommands": True,
}
MESSAGE = 180_000  # The CLI cuts the end of longer messages, which is where the request is.

# Its headless mode takes only text. An image would need a tool that reads files of this
# computer, so this agent works without images.
OWN = [t for t in TOOLS if t["name"] != "eco_read_image"]
FIELDS = {key: value for tool in OWN for key, value in tool["inputSchema"]["properties"].items()}
GUIDE = (INSTRUCTIONS.replace("eco_read_image to look at an image, ", "")
         + " Your only permitted native tool is finish. You MUST call finish with "
         "exactly one structured JSON decision per turn. Never print the decision as text. "
         "No other native tools are allowed. "
         "action=answer with text for final answers, otherwise action=eco_list or eco_read with path, "
         "eco_write with path and text, eco_edit with path, old and new, or eco_run with cwd and command. "
         "eco_read also takes offset and limit in lines, and eco_run timeout_ms up to 3600000. "
         "You will receive the result before deciding the next action.")


def decision(tools):
    names = [t["name"] for t in [*OWN, *tools]]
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
        self.child = self.model = None
        self.tools, self.session = list(tools), session
        self.schema = decision(tools)

    @classmethod
    def open(cls, exe, cwd, tools, session):
        return cls(exe, cwd, tools, session)

    def __enter__(self):
        return self

    def __exit__(self, *_):
        if self.child:
            self.child.close()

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
        return [tuple(line.split("\t", 1)) for line in listing.stdout.decode().splitlines()
                if line.count("\t") == 1]

    def start(self, model):
        # A fresh profile belongs to this process only. Never edit the user's global
        # settings, trust an existing checkout, or load project customizations.
        profile = "eco-" + uuid.uuid4().hex[:16]
        directory = Path(self.cwd) / ".agents" / "agents"
        directory.mkdir(parents=True)
        (directory / (profile + ".md")).write_text(
            f"---\nname: {profile}\ndescription: Work through Eco\nmainAgent: true\n"
            "subagent: false\nexcludeDefaultComponents: true\ntools: [finish]\n---\n" + GUIDE,
            encoding="utf-8")
        settings = json.dumps(dict(SETTINGS, trustedWorkspaces=[self.cwd]))
        listing = self.cli("--settings", settings, "agents")
        if listing.returncode or profile not in listing.stdout.decode().splitlines():
            raise Error("Antigravity did not load the temporary Eco profile")
        argv = [self.exe, "--no-server", "--sandbox", "--agent", profile,
                "--disable-slash-commands", "--settings", settings,
                "--input-format", "stream-json", "--output-format", "stream-json",
                "--json-schema", json.dumps(self.schema)]
        if model:
            argv += ["--model", model]
        self.child = Child(argv, self.cwd, provider_env())
        # agy 1.6 lists its complete tool registry even with tools: [finish]. Check
        # effective permissions and the selected primary agent before user input.
        hello = self.child.next(20)
        init = hello.get("init", {})
        if (hello.get("event") != "init" or init.get("agent") != profile or
                init.get("permission_mode") != "strict" or init.get("json_schema") != self.schema or
                not Path(self.cwd).samefile(init.get("cwd", ""))):
            raise Error("Antigravity did not confirm the Eco profile and strict permissions")
        self.model = model

    def prompt(self, text, pictures, model, workspace):
        if pictures:
            raise Error("Antigravity cannot receive images through Eco. Use Codex or Claude for them.")
        new = self.child is None
        head, tail = GUIDE + "\n" + (catalog(self.tools) if new else ""), "User request:\n" + text
        room = MESSAGE - len((head + tail).encode())
        if room < 0:
            raise Error("That is too long for Antigravity. Shorten the prompt or turn off some MCP servers.")
        if new:
            self.start(model)
            if room > 8192:
                head += self.session.context(room - 4096)[0]
        if model != self.model:
            raise Error("Start a new Antigravity session to switch models")
        self.session.user(text, [])
        text = head + tail
        proxied = {t["name"] for t in self.tools}
        for _ in range(256):
            self.child.write({"event": "user", "message": {"content": [{"type": "text", "text": text}]}})
            while True:
                row = self.child.next(1800)
                step = row.get("step_update", {})
                if (step.get("step_type") == "tool" and step.get("tool_name") != "finish"
                        or step.get("subagent_info")):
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
                return
            if action in proxied:
                try:
                    args = json.loads(answer.get("arguments_json") or "{}")
                except (TypeError, ValueError):
                    args = None
            elif action in {t["name"] for t in OWN}:
                schema = SCHEMAS[action]
                args = {key: answer.get(key) for key in schema["required"]}
                args.update({key: answer[key] for key in schema["properties"] if answer.get(key) is not None})
            else:
                raise Error("Unrecognized Antigravity decision")
            ok, output, _ = workspace.call(action, args)
            text = result_text(ok, output)
        raise Error("Antigravity exceeded the per-prompt tool limit")
