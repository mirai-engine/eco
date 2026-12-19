#!/usr/bin/env python3
"""Optional CLI compatibility checks with private temporary homes and loopback model APIs."""
from contextlib import ExitStack
import gzip
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import shutil
import tempfile
import threading

from agents_test import Pair, Tests
from agy import Agy

STEPS = [
    ("eco_read", {"path": "seed"}),
    ("eco_write", {"path": "test", "text": "answer"}),
    ("eco_run", {"cwd": ".", "command": "cat test > done"}),
]
TOOLS = {"eco_read", "eco_list", "eco_write", "eco_edit", "eco_run"}


class Model(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def respond(self, data, mime="application/json"):
        self.send_response(200)
        self.send_header("Content-Type", mime)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def events(self, *events):
        body = "".join(f"event: {e['type']}\ndata: {json.dumps(e)}\n\n" for e in events)
        self.respond(body.encode(), "text/event-stream")

    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        if self.headers.get("Content-Encoding") == "gzip":
            body = gzip.decompress(body)
        payload = json.loads(body)
        tools = {tool.get("name") for tool in payload.get("tools", [])}
        if self.path.startswith("/v1/responses"):
            self.server.tools["codex"] = tools
            self.codex(payload)
        elif self.path.startswith("/v1/messages"):
            if "mcp__eco__eco_read" in tools:
                self.server.tools["claude"] = tools - {"DeferredToolPlaceholder"}
            self.claude(payload, tools)
        else:
            self.send_error(404)

    def codex(self, payload):
        count = sum(row["type"] == "function_call_output" for row in payload["input"])
        if count < len(STEPS):
            tool, args = STEPS[count]
            item = dict(type="function_call", name=tool, call_id=f"call_{count}", arguments=json.dumps(args))
        else:
            item = dict(type="message", role="assistant", id="msg_1",
                        content=[dict(type="output_text", text="done")])
        response = dict(id=f"resp_{count}", object="response", status="completed", output=[item])
        self.events(dict(type="response.created", response={"id": response["id"]}),
                    dict(type="response.output_item.done", item=item, output_index=0),
                    dict(type="response.completed", response=response))

    def claude(self, payload, tools):
        count = sum(isinstance(b, dict) and b.get("type") == "tool_result"
                    for row in payload.get("messages", []) for b in row["content"])
        message = dict(id=f"msg_{count}", type="message", role="assistant", content=[],
                       model=payload.get("model"), stop_reason=None, stop_sequence=None,
                       usage=dict(input_tokens=5, output_tokens=1))
        if not payload.get("stream"):
            message.update(content=[dict(type="text", text="done")], stop_reason="end_turn")
            self.respond(json.dumps(message).encode())
            return
        if "mcp__eco__eco_read" in tools and count < len(STEPS):
            tool, args = STEPS[count]
            block = dict(type="tool_use", name="mcp__eco__" + tool, id=f"toolu_{count}", input={})
            delta = dict(type="input_json_delta", partial_json=json.dumps(args))
            reason = "tool_use"
        else:
            block = dict(type="text", text="")
            delta = dict(type="text_delta", text="done")
            reason = "end_turn"
        self.events(dict(type="message_start", message=message),
                    dict(type="content_block_start", index=0, content_block=block),
                    dict(type="content_block_delta", index=0, delta=delta),
                    dict(type="content_block_stop", index=0),
                    dict(type="message_delta", delta=dict(stop_reason=reason, stop_sequence=None),
                         usage=dict(output_tokens=4)),
                    dict(type="message_stop"))


def main():
    with ExitStack() as stack:
        server = stack.enter_context(ThreadingHTTPServer(("127.0.0.1", 0), Model))
        server.tools = {}
        threading.Thread(target=server.serve_forever, daemon=True).start()
        stack.callback(server.shutdown)
        url = f"http://127.0.0.1:{server.server_port}"
        directory = Path(stack.enter_context(tempfile.TemporaryDirectory(dir="/tmp"))).resolve()
        (directory / "config.toml").write_text(f"""model = "gpt-5.4"
model_provider = "mock"
[features]
plugins = false
recommended_plugins = false
[model_providers.mock]
name = "mock"
base_url = "{url}/v1"
wire_api = "responses"
requires_openai_auth = false
request_max_retries = 0
stream_max_retries = 0
""")
        executables = {name: shutil.which(name) for name in ("codex", "claude", "agy")}
        assert all(executables.values()), "Install the three native CLIs before running this optional test"
        env = dict(CODEX_HOME=str(directory), CLAUDE_CONFIG_DIR=str(directory),
                   ANTHROPIC_API_KEY="offline-test-key", ANTHROPIC_BASE_URL=url,
                   DISABLE_TELEMETRY="1", DISABLE_ERROR_REPORTING="1", DISABLE_AUTOUPDATER="1",
                   HTTP_PROXY="http://127.0.0.1:1", HTTPS_PROXY="http://127.0.0.1:1",
                   NO_PROXY="127.0.0.1,localhost")
        pair = Pair(stack, {**env, **{"ECO_AGENT_" + k.upper(): v for k, v in executables.items()}})
        pair.allow("codex", "claude")
        for provider in ("codex", "claude"):
            case = Tests()
            case.pair = pair
            try:
                channel = case.session(provider)
                calls, approvals = case.prompt(channel, "go")
                assert (calls, approvals) == (["read", "edit", "execute"], ["edit", "execute"])
                assert (pair.project / "done").read_text() == "answer"
                (pair.project / "done").unlink()
                (pair.project / "test").unlink()
                prefix = "mcp__eco__" if provider == "claude" else ""
                assert server.tools[provider] == {prefix + t for t in TOOLS}, server.tools
                print(provider, "read, write and execution through Eco passed")
            finally:
                case.doCleanups()

        # agy has no equivalent local model endpoint. Verify startup only, with
        # a temporary configuration and no prompt, real key or account.
        from unittest.mock import patch
        folder = directory / ".gemini/antigravity-cli"
        folder.mkdir(parents=True)
        settings = folder / "settings.json"
        settings.write_text(json.dumps({"modelProvider": "gemini"}))
        with patch.dict("os.environ", dict(env, HOME=str(directory), TMPDIR=str(directory),
                                           PATH="/usr/bin:/bin", GEMINI_API_KEY="test-only"), clear=True), \
                tempfile.TemporaryDirectory(dir=directory) as cwd, Agy(executables["agy"], cwd) as agy:
            agy.start(None)
        assert json.loads(settings.read_text()) == {"modelProvider": "gemini"}
        print("agy startup, strict mode, profile and output schema passed")


if __name__ == "__main__":
    main()
