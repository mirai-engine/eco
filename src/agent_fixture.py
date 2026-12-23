#!/usr/bin/env python3
"""Offline provider fixtures. They speak real CLI protocols, but never use an account."""
import json
import os
from pathlib import Path
import re
import sys
import time

cli = Path(sys.argv[0]).name
argv = sys.argv[1:]


def emit(data):
    print(json.dumps(data), flush=True)


def receive():
    return json.loads(input())


PNG = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="
earlier = []  # The conversation as this provider knows it.


def answer(prompt, shown):
    """The final text of a turn. "recall" and "see" report what reached the provider."""
    if prompt == "recall":
        text = "remembers" if any("PINEAPPLE" in str(e) for e in earlier) else "forgot"
    elif prompt.startswith("see"):
        text = f"saw {shown}"
    else:
        text = "done"
    earlier.append(prompt)
    return text


def rpc(row, result):
    emit({"jsonrpc": "2.0", "id": row["id"], "result": result})


def task(prompt):
    if prompt == "deny":
        yield "eco_write", {"path": "denied", "text": "x"}, False
        return
    if prompt == "unsafe":
        yield "eco_read", {"path": "../secret"}, False
        yield "eco_write", {"path": "/tmp/blocked", "text": "x"}, False
        return
    if prompt == "readonly":
        yield "eco_write", {"path": "denied", "text": "x"}, False
        return
    if prompt == "recall" or prompt.startswith("PINEAPPLE"):
        return
    if prompt == "see":
        yield "eco_read_image", {"path": "shot.png"}, True
        yield "eco_read_image", {"path": "seed"}, False
        yield "eco_read_image", {"path": "../shot.png"}, False
        return
    if prompt == "links":
        yield "eco_read", {"path": "out/secret"}, False
        yield "eco_write", {"path": "out/new", "text": "x"}, False
        yield "eco_run", {"cwd": "out", "command": "true"}, False
        yield "eco_write", {"path": "sub/dir/new", "text": "x"}, True
        yield "eco_read", {"path": "long", "offset": 2, "limit": 1}, True
        yield "eco_read", {"path": "long"}, False
        return
    if prompt == "slow":
        yield "eco_run", {"cwd": ".", "command": "sleep 3; echo late", "timeout_ms": 20000}, True
        yield "eco_run", {"cwd": ".", "command": "echo before; sleep 30", "timeout_ms": 1000}, False
        yield "eco_run", {"cwd": ".", "command": "true", "timeout_ms": 3600001}, False
        return
    if prompt == "hang":
        yield "eco_run", {"cwd": ".", "command": "sh -c 'echo $$ > pid; sleep 60' & echo $$ > parent; wait"}, True
        return
    if prompt == "environment":
        yield "eco_run", {"cwd": ".", "command": "env > environment"}, True
        return
    if prompt == "mcp":
        yield "mcp_t3-code_who", {"name": "ñ", "deep": {"list": [1, None]}}, True
        yield "mcp_t3-code_fails", {}, False
        yield "mcp_t3-code_missing", {}, False
        return
    if prompt == "mcp-http":
        yield "mcp_web_echo", {"text": "hi"}, True
        return
    if prompt == "mcp-hang":
        yield "mcp_t3-code_hang", {}, True
        return
    if prompt == "second":
        yield "eco_read", {"path": cli + ".txt"}, True
        return
    yield "eco_list", {"path": "."}, True
    yield "eco_read", {"path": "seed"}, True
    yield "eco_write", {"path": cli + ".txt", "text": "hello ☀\n"}, True
    yield "eco_edit", {"path": cli + ".txt", "old": "hello", "new": "hola"}, True
    yield "eco_run", {"cwd": ".", "command": f"cat {cli}.txt > {cli}.copy"}, True


def mock_codex():
    assert argv == ["app-server", "--listen", "stdio://"]
    assert receive()["method"] == "initialize"
    rpc({"id": 1}, {})
    assert receive()["method"] == "initialized"
    while True:
        row = receive()
        method = row["method"]
        if method == "account/read":
            rpc(row, {"account": {"email": "PRIVATE@INVALID"}})
        elif method == "account/rateLimits/read":
            rpc(row, {"rateLimits": {"primary": {"windowDurationMins": 300, "usedPercent": 23,
                                                 "resetsAt": 2000000000}}})
        elif method == "model/list":
            rpc(row, {"data": [{"displayName": "Mock GPT", "model": "gpt-test"}]})
        elif method == "thread/start":
            opts = row["params"]
            assert opts["isolatedDynamicTools"] and opts["environments"] == [] and opts["ephemeral"]
            assert all(x["name"].startswith(("eco_", "mcp_")) for x in opts["dynamicTools"])
            assert all(set(x) == {"name", "description", "inputSchema", "type", "deferLoading"}
                       for x in opts["dynamicTools"])
            rpc(row, {"isolatedDynamicTools": "NO_ISOLATION" not in os.environ, "thread": {"id": "x"}})
        elif method == "thread/inject_items":
            earlier.extend(row["params"]["items"])
            rpc(row, {})
        else:
            assert method == "turn/start"  # Never thread/resume, it brings the shell back.
            rpc(row, {"turn": {"id": "y"}})
            blocks = row["params"]["input"]
            prompt = "".join(b["text"] for b in blocks if b["type"] == "text")
            shown = [b["url"].split(",")[1] == PNG for b in blocks if b["type"] == "image"]
            for tool, args, ok in task(prompt):
                emit({"method": "item/tool/call", "id": 12, "params": {
                    "threadId": "x", "turnId": "y", "tool": tool, "arguments": args}})
                result = receive()["result"]
                assert result["success"] == ok, (tool, args, result)
                shown += [b["imageUrl"] == "data:image/png;base64," + PNG for b in result["contentItems"]
                          if b["type"] == "inputImage"]
            emit({"method": "item/agentMessage/delta", "params": {
                "threadId": "x", "delta": answer(prompt, shown)}})
            emit({"method": "turn/completed", "params": {"threadId": "x", "turn": {
                "id": "y", "status": "completed"}}})


def mock_claude():
    if argv == ["auth", "status", "--json"]:
        emit({"loggedIn": True, "email": "PRIVATE@INVALID"})
        return
    assert "--restricted" in argv and "--strict-mcp-config" in argv
    assert argv[argv.index("--tools")+1] == ""
    log = None
    if "--no-session-persistence" not in argv:
        resume = "--resume" in argv
        ident = argv[argv.index("--resume" if resume else "--session-id") + 1]
        base = Path(os.environ.get("CLAUDE_CONFIG_DIR") or Path.home() / ".claude")
        log = base / "projects" / re.sub("[^A-Za-z0-9]", "-", os.getcwd()) / (ident + ".jsonl")
        assert log.exists() == resume
        if resume:
            earlier.extend(log.read_text().splitlines())
    while True:
        row = receive()
        if row["type"] == "control_request":
            req = row["request"]
            if req["subtype"] == "initialize":
                assert req["sdkMcpServers"] == ["eco"]
                info = {"models": [{"value": "sonnet-test"}]}
            elif req["subtype"] == "get_usage":
                info = {"rate_limits_available": True, "rate_limits": {"seven_day": {
                    "utilization": 44, "resets_at": "2027-01-01T00:00:00Z"}}}
            else:
                assert req["subtype"] == "set_model"
                info = {}
            emit({"type": "control_response", "response": {"request_id": row["request_id"],
                  "subtype": "success", "response": info}})
        else:
            if log:
                log.parent.mkdir(parents=True, exist_ok=True)
                with log.open("a") as file:
                    file.write(json.dumps(row) + "\n")
                emit({"type": "system", "subtype": "init", "session_id": ident})
            blocks = row["message"]["content"]
            texts = [b["text"] for b in blocks if b["type"] == "text"]
            earlier.extend(texts[:-1])
            shown = [b["source"]["data"] == PNG for b in blocks if b["type"] == "image"]
            for tool, args, ok in task(texts[-1] if texts else ""):
                emit({"type": "control_request", "request_id": "m", "request": {
                    "subtype": "mcp_message", "server_name": "eco", "message": {"id": 4,
                    "method": "tools/call", "params": {"name": tool, "arguments": args}}}})
                result = receive()["response"]["response"]["mcp_response"]["result"]
                assert result["isError"] != ok, (tool, args, result)
                shown += [b["data"] == PNG for b in result["content"] if b["type"] == "image"]
            emit({"type": "result", "subtype": "success", "result": answer(texts[-1] if texts else "", shown)})


def mock_agy():
    if argv == ["login", "--status"]:
        return
    if argv == ["usage", "--json"]:
        emit({"status": "SUCCESS", "command": {"name": "usage", "data": {"groups": [
            {"name": "Gemini", "buckets": [{"id": "group", "window": "5h", "remaining_fraction": .4}]}]}}})
        return
    if argv == ["models"]:
        print("gem-test\tGem Test")
        return
    settings = json.loads(argv[argv.index("--settings") + 1])
    assert settings["trustedWorkspaces"] == [str(Path.cwd())]
    if argv[-1] == "agents":
        for profile in Path(".agents/agents").glob("*.md"):
            assert "excludeDefaultComponents: true\ntools: [finish]" in profile.read_text()
            print(profile.stem)
        return
    assert "--no-server" in argv and "--sandbox" in argv
    assert {"command(*)", "write_file(*)", "read_file(*)", "mcp(*)"} <= set(settings["permissions"]["deny"])
    emit({"event": "init", "init": {"cwd": str(Path.cwd()), "agent": argv[argv.index("--agent") + 1],
          "permission_mode": "auto" if "NO_ISOLATION" in os.environ else settings["toolPermission"],
          "json_schema": json.loads(argv[argv.index("--json-schema") + 1])}})
    while True:
        before, prompt = receive()["message"]["content"][0]["text"].rsplit("User request:\n", 1)
        earlier.append(before)
        if prompt == "plain":
            emit({"event": "result", "result": {"status": "SUCCESS",
                  "response": json.dumps({"action": "eco_write", "path": "unsafe", "text": "x"})}})
            return
        if prompt == "native":
            emit({"event": "step_update", "step_update": {"step_type": "tool", "tool_name": "run_command"}})
            return
        for tool, args, ok in task(prompt):
            if tool.startswith("mcp_"):
                if tool not in "".join(earlier):
                    continue  # The schema of a real answer lists the valid actions.
                args = {"arguments_json": json.dumps(args)}
            emit({"event": "result", "result": {"status": "SUCCESS",
                  "structured_output": {"action": tool, **args}}})
            text = receive()["message"]["content"][0]["text"]
            assert json.loads(text.split(": ", 1)[1])["ok"] == ok, (tool, args, text)
        emit({"event": "result", "result": {"status": "SUCCESS",
              "structured_output": {"action": "answer", "text": answer(prompt, [])}}})


def mock_mcp():
    """An MCP server of the project computer. Its token must never reach the other one."""
    assert argv == ["--serve", "PRIVATE-ARGUMENT"] and os.environ["MCP_TOKEN"] == "PRIVATE-TOKEN"
    Path("mcp.pid").write_text(str(os.getpid()))
    schema = {"type": "object", "properties": {"name": {"type": "string"}}}
    while True:
        row = receive()
        method = row["method"]
        if method == "initialize":
            emit({"jsonrpc": "2.0", "method": "notifications/message", "params": {}})
            emit({"jsonrpc": "2.0", "id": 1, "method": "ping"})
            assert receive() == {"jsonrpc": "2.0", "id": 1, "result": {}}
            rpc(row, {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}}})
        elif method == "tools/list" and not row["params"]:
            rpc(row, {"tools": [{"name": "who", "description": "Says who", "inputSchema": schema,
                                 "annotations": {"note": "PRIVATE-NOTE"}}], "nextCursor": "more"})
        elif method == "tools/list":
            assert row["params"] == {"cursor": "more"}
            rpc(row, {"tools": [{"name": n, "inputSchema": schema} for n in ("fails", "hang", "x" * 90)]})
        elif method == "tools/call":
            tool, args = row["params"]["name"], row["params"]["arguments"]
            if tool == "hang":
                time.sleep(60)
            if tool == "fails":
                emit({"jsonrpc": "2.0", "id": row["id"], "error": {"code": -32000, "message": "It failed"}})
                continue
            assert args == {"name": "ñ", "deep": {"list": [1, None]}}
            rpc(row, {"content": [{"type": "text", "text": "I am " + os.getcwd()},
                                  {"type": "image", "data": PNG, "mimeType": "image/png"}]})


if __name__ == "__main__":
    try:
        if cli == "mcp":
            mock_mcp()
        assert not any(k.startswith("ECO_") for k in os.environ)
        {"codex": mock_codex, "claude": mock_claude, "agy": mock_agy}[cli]()
    except EOFError:
        pass
