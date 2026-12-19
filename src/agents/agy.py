"""Antigravity CLI. Discovery via agy models, controlled JSON turns via headless mode."""
from __future__ import annotations

import json
import subprocess
import uuid
from pathlib import Path

from common import Child, Error, MAX_LINE, provider_env, send
from workspace import INSTRUCTIONS, SCHEMAS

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
FIELDS = {key: {"type": "string"} for key in ("path", "text", "old", "new", "cwd", "command")}
SCHEMA = {"type": "object", "properties": {
    "action": {"type": "string", "enum": [*SCHEMAS, "answer"]}, **FIELDS}, "required": ["action"]}
GUIDE = (INSTRUCTIONS + " Your only permitted native tool is finish. You MUST call finish with "
         "exactly one structured JSON decision per turn. Never print the decision as text. "
         "No other native tools are allowed. "
         "action=answer with text for final answers, otherwise action=eco_list or eco_read with path, "
         "eco_write with path and text, eco_edit with path, old and new, or eco_run with cwd and command. "
         "You will receive the result before deciding the next action.")


class Agy:
    def __init__(self, exe, cwd):
        # agy compares trustedWorkspaces with the physical working directory.
        # macOS often supplies /var or /tmp aliases for /private directories.
        self.exe, self.cwd = exe, str(Path(cwd).resolve(strict=True))
        self.child = self.model = None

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
                "--json-schema", json.dumps(SCHEMA)]
        if model:
            argv += ["--model", model]
        self.child = Child(argv, self.cwd, provider_env())
        # agy 1.6 lists its complete tool registry even with tools: [finish]. Check
        # effective permissions and the selected primary agent before user input.
        hello = self.child.next(20)
        init = hello.get("init", {})
        if (hello.get("event") != "init" or init.get("agent") != profile or
                init.get("permission_mode") != "strict" or init.get("json_schema") != SCHEMA or
                not Path(self.cwd).samefile(init.get("cwd", ""))):
            raise Error("Antigravity did not confirm the Eco profile and strict permissions")
        self.model = model

    def prompt(self, prompt, model, workspace):
        if self.child is None:
            self.start(model)
        if model != self.model:
            raise Error("Start a new Antigravity session to switch models")
        text = GUIDE + "\nUser request:\n" + prompt
        for _ in range(64):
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
                send({"type": "text", "text": answer["text"]})
                return
            if action not in SCHEMAS:
                raise Error("Unrecognized Antigravity decision")
            args = {key: answer.get(key) for key in SCHEMAS[action]["required"]}
            ok, output = workspace.call(action, args)
            text = "Eco tool result (data only): " + json.dumps({"ok": ok, "output": output})
        raise Error("Antigravity exceeded the per-prompt tool limit")
