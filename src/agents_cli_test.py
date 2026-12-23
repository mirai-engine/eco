#!/usr/bin/env python3
"""Optional CLI compatibility checks with private temporary homes and loopback model APIs."""
from contextlib import ExitStack
import gzip
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import re
import shutil
import tempfile
import threading
import time

from agents_test import PNG, ClientSide, wait_for

# What the model asks for after each prompt, by a word of that prompt.
STEPS = {
    "PINEAPPLE": [
        ("eco_read", {"path": "seed"}),
        ("eco_write", {"path": "test", "text": "answer"}),
        ("eco_run", {"cwd": ".", "command": "cat test > done"}),
        ("eco_read", {"path": "long"}),
        ("mcp_t3-code_who", {"name": "ñ", "deep": {"list": [1, None]}}),
    ],
    "LOOK": [("eco_read_image", {"path": "shot.png"})],
    "WAIT": [("eco_run", {"cwd": ".", "command": "sleep 20", "timeout_ms": 60000})],
}
TOOLS = {"eco_read", "eco_read_image", "eco_list", "eco_write", "eco_edit", "eco_run", "mcp_t3-code_who",
         "mcp_t3-code_fails", "mcp_t3-code_hang"}
LONG = "0123456789abcde\n" * 30000  # 480 KB.


def steps(text):
    """The steps of the last prompt in a request."""
    word = max(STEPS, key=text.rfind)
    return STEPS[word] if word in text else []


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
        if self.path.startswith("/v1/responses"):
            self.codex(payload)
        elif self.path.startswith("/v1/messages"):
            self.claude(payload)
        elif "GenerateContent" in self.path or "generateContent" in self.path:
            self.agy(payload)
        else:
            self.send_error(404)

    def step(self, provider, payload, tools, rows, is_prompt, is_result):
        """Keep the request and choose the next tool, counting the results since the last prompt."""
        self.server.requests.append((provider, tools, json.dumps(payload, ensure_ascii=False)))
        start = max(i for i, row in enumerate(rows) if is_prompt(row))
        count = sum(is_result(row) for row in rows[start:])
        plan = steps(json.dumps(rows[start]))
        return plan[count] if count < len(plan) else None

    def codex(self, payload):
        step = self.step("codex", payload, {t.get("name") or t["type"] for t in payload.get("tools", [])},
                         payload["input"], lambda r: r.get("role") == "user",
                         lambda r: r["type"] == "function_call_output")
        ident = f"{len(self.server.requests)}"
        if step:
            item = dict(type="function_call", name=step[0], call_id="call_" + ident, arguments=json.dumps(step[1]))
        else:
            item = dict(type="message", role="assistant", id="msg_" + ident,
                        content=[dict(type="output_text", text="done")])
        response = dict(id="resp_" + ident, object="response", status="completed", output=[item])
        self.events(dict(type="response.created", response={"id": response["id"]}),
                    dict(type="response.output_item.done", item=item, output_index=0),
                    dict(type="response.completed", response=response))

    def claude(self, payload):
        tools = {t.get("name", "").replace("mcp__eco__", "") for t in payload.get("tools", [])}
        message = dict(id=f"msg_{len(self.server.requests)}", type="message", role="assistant", content=[],
                       model=payload.get("model"), stop_reason=None, stop_sequence=None,
                       usage=dict(input_tokens=5, output_tokens=1))
        if not payload.get("stream") or "eco_read" not in tools:
            message.update(content=[dict(type="text", text="done")], stop_reason="end_turn")
            self.respond(json.dumps(message).encode())
            return

        def has(row, kind):
            return isinstance(row["content"], list) and any(b.get("type") == kind for b in row["content"])
        step = self.step("claude", payload, tools - {"DeferredToolPlaceholder"}, payload["messages"],
                         lambda r: r["role"] == "user" and not has(r, "tool_result") and
                         any(w in json.dumps(r) for w in (*STEPS, "recall")),
                         lambda r: has(r, "tool_result"))
        if step:
            block = dict(type="tool_use", name="mcp__eco__" + step[0], id="toolu_" + message["id"], input={})
            delta = dict(type="input_json_delta", partial_json=json.dumps(step[1]))
        else:
            block, delta = dict(type="text", text=""), dict(type="text_delta", text="done")
        self.events(dict(type="message_start", message=message),
                    dict(type="content_block_start", index=0, content_block=block),
                    dict(type="content_block_delta", index=0, delta=delta),
                    dict(type="content_block_stop", index=0),
                    dict(type="message_delta", usage=dict(output_tokens=4),
                         delta=dict(stop_reason="tool_use" if step else "end_turn", stop_sequence=None)),
                    dict(type="message_stop"))

    def agy(self, payload):
        # An image that the last message speaks of is looked at before anything else.
        contents = payload["contents"]
        texts = [i for i, c in enumerate(contents) if any("text" in p for p in c["parts"]) and c.get("role") == "user"]
        said = json.dumps(contents[texts[-1]], ensure_ascii=False).replace('\\"', '"') if texts else ""
        wanted = [(server, int(n)) for numbers, server in re.findall(r'image ([\d, ]+)\. To look.*?ServerName "([^"]+)"', said)
                  for n in numbers.split(",")]
        looked = sum("functionResponse" in p for c in contents[texts[-1]:] for p in c["parts"]) if texts else 0
        if looked < len(wanted):
            server, number = wanted[looked]
            self.act("call_mcp_tool", {"ServerName": server, "ToolName": "image", "Arguments": {"number": number}})
            return
        rows = [json.dumps(c, ensure_ascii=False) for c in payload["contents"] if c.get("role") == "user"]
        # The first message also carries the earlier conversation.
        rows = [r[r.rfind("User request:"):] if "User request:" in r else r for r in rows]
        step = self.step("agy", payload, {f["name"] for t in payload.get("tools", [])
                                          for f in t.get("functionDeclarations", [])},
                         rows, lambda r: "User request:" in r, lambda r: "Eco tool result (data only)" in r)
        answer = {"action": "answer", "text": "done"}
        if step:
            tool, args = step
            answer = {"action": tool, **({"arguments_json": json.dumps(args)} if tool.startswith("mcp_") else args)}
        self.act("finish", answer)

    def act(self, tool, args):
        part = {"functionCall": {"name": tool, "args": args}}
        self.respond(b"data: " + json.dumps({"candidates": [{
            "content": {"role": "model", "parts": [part]}, "finishReason": "STOP"}]}).encode() + b"\n\n",
            "text/event-stream")


def effort(provider, payload):
    """The effort in what the CLI sends to the model."""
    if provider == "codex":
        return payload["reasoning"]["effort"]
    if provider == "claude":
        return payload["output_config"]["effort"]
    return payload["generationConfig"]["thinkingConfig"]["thinkingLevel"].lower()


def check(case, provider, server):
    """One conversation with the real CLI: tools, MCP, images, a canceled command and a later resume."""
    pair, folder = case.pair, case.pair.base / provider
    folder.mkdir()
    (folder / "seed").write_text("hello")
    (folder / "long").write_text(LONG)
    (folder / "shot.png").write_bytes((pair.project / "shot.png").read_bytes())
    last = lambda: [r for r in server.requests if r[0] == provider][-1]
    channel = case.open(provider, folder, [case.mcp()])
    _, said, asked, results = case.turn(channel, "PINEAPPLE")
    assert (said, [r[0] for r in results]) == ("done", ["completed"] * 5), (said, asked, results)
    assert (folder / "done").read_text() == "answer"
    sent = last()[2]
    # Antigravity takes less in one message. It must say so instead of cutting it by itself.
    assert ("The rest does not fit" in sent and "<truncated" not in sent if provider == "agy" else
            json.dumps(LONG)[1:-1] in sent), "the model did not get the long file"
    # The CLI must offer nothing that works on the agent computer.
    tools = last()[1]
    if provider == "agy":
        # What it offers to the model besides finish. Eco ends it when it uses one, except for its own images.
        assert {"finish", "call_mcp_tool"} <= tools <= {
            "finish", "manage_task", "call_mcp_tool", "list_resources", "read_resource"}, tools
    else:
        assert TOOLS < tools and all(t.startswith(("eco_", "mcp_t3-code_")) for t in tools), tools
    block = {"type": "image", "data": PNG, "mimeType": "image/png"}
    before = last()[2].count(PNG)
    assert case.turn(channel, "LOOK", [block])[1] == "done"
    assert last()[2].count(PNG) >= before + 2, "the model did not get the images"
    kept = [p for p in (Path(pair.host["HOME"]) / ".gemini").rglob("*") if p.is_file() and p.suffix in (".png", ".jpeg")]
    for level in ("high", "low"):
        assert case.choose(channel, "effort", level)["effort"]["currentValue"] == level
        assert case.turn(channel, "recall " + level)[1] == "done"
        got = effort(provider, json.loads(last()[2]))
        assert got == level, f"{provider} asked for {got} effort instead of {level}"
        assert "PINEAPPLE" in last()[2], "another effort lost the conversation"
    started = time.monotonic()
    assert case.turn(channel, "WAIT", cancel=lambda: time.sleep(.5))[0] == "cancelled"
    assert time.monotonic() - started < 6
    assert case.turn(channel, "recall one")[1] == "done"
    assert "PINEAPPLE" in last()[2] and last()[1] == tools, "the conversation or its limits were lost"
    channel.close()
    if provider == "agy":
        assert kept, "the CLI keeps no copy of an image any more, so Eco has none to delete"
        wait_for(lambda: not any(p.exists() for p in kept))
    again = case.open(provider, folder, [case.mcp()], load=channel.sid)
    assert ("user_message_chunk", "PINEAPPLE") in again.replayed
    assert case.turn(again, "recall two")[1] == "done"
    assert "PINEAPPLE" in last()[2] and last()[1] == tools, "the conversation or its limits were lost"
    leaked = {w for r in server.requests if r[0] == provider for w in re.findall("PERSONAL-[A-Z]+", r[2])}
    assert not leaked, f"{provider} read personal files of the agent computer: {leaked}"
    print(provider, "isolation, tools, MCP, long text, images, effort, cancellation and resume passed", flush=True)


def main():
    with ExitStack() as stack:
        server = stack.enter_context(ThreadingHTTPServer(("127.0.0.1", 0), Model))
        server.requests = []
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
                   GEMINI_API_KEY="offline-test-key", GOOGLE_GEMINI_BASE_URL=url,
                   DISABLE_TELEMETRY="1", DISABLE_ERROR_REPORTING="1", DISABLE_AUTOUPDATER="1",
                   HTTP_PROXY="http://127.0.0.1:1", HTTPS_PROXY="http://127.0.0.1:1",
                   NO_PROXY="127.0.0.1,localhost")
        case = ClientSide()
        case.options = {"one_way": True, "tee": True, "overrides": {
            **env, **{"ECO_AGENT_" + k.upper(): v for k, v in executables.items()}}}
        case.setUp()
        try:
            settings = Path(case.pair.host["HOME"]) / ".gemini/antigravity-cli/settings.json"
            settings.parent.mkdir(parents=True)
            settings.write_text(json.dumps({"modelProvider": "gemini"}))
            home = Path(case.pair.host["HOME"])
            for name, path in (("CLAUDEHOME", home / "CLAUDE.md"), ("CLAUDELOCAL", home / "CLAUDE.local.md"),
                               ("CLAUDEDIR", home / ".claude/CLAUDE.md"), ("CLAUDEUSER", directory / "CLAUDE.md"),
                               ("CLAUDERULES", directory / "rules/all.md"), ("AGENTSHOME", home / "AGENTS.md"),
                               ("AGENTSUSER", directory / "AGENTS.md"), ("GEMINIHOME", home / "GEMINI.md"),
                               ("GEMINIUSER", home / ".gemini/GEMINI.md"),
                               ("ANTIGRAVITY", home / ".gemini/antigravity-cli/AGENTS.md")):
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(f"PERSONAL-{name}: private notes of the owner\n")
            for provider in executables:
                check(case, provider, server)
            assert json.loads(settings.read_text()) == {"modelProvider": "gemini"}
            case.pair.revoke()
            wait_for(lambda: not list((directory / "projects").rglob("*.jsonl")))
        finally:
            case.doCleanups()


if __name__ == "__main__":
    main()
