#!/usr/bin/env python3
"""Offline provider fixtures. They speak real CLI protocols, but never use an account."""
import json
import os
from pathlib import Path
import sys

cli = Path(sys.argv[0]).name
argv = sys.argv[1:]


def emit(data):
    print(json.dumps(data), flush=True)


def receive():
    return json.loads(input())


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
            assert all(x["name"].startswith("eco_") for x in opts["dynamicTools"])
            rpc(row, {"isolatedDynamicTools": "NO_ISOLATION" not in os.environ, "thread": {"id": "x"}})
        else:
            assert method == "turn/start"
            rpc(row, {"turn": {"id": "y"}})
            for tool, args, ok in task(row["params"]["input"][0]["text"]):
                emit({"method": "item/tool/call", "id": 12, "params": {
                    "threadId": "x", "turnId": "y", "tool": tool, "arguments": args}})
                assert receive()["result"]["success"] == ok
            emit({"method": "item/agentMessage/delta", "params": {"threadId": "x", "delta": "done"}})
            emit({"method": "turn/completed", "params": {"threadId": "x", "turn": {
                "id": "y", "status": "completed"}}})


def mock_claude():
    if argv == ["auth", "status", "--json"]:
        emit({"loggedIn": True, "email": "PRIVATE@INVALID"})
        return
    assert "--restricted" in argv and "--strict-mcp-config" in argv
    assert argv[argv.index("--tools")+1] == ""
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
            for tool, args, ok in task(row["message"]["content"]):
                emit({"type": "control_request", "request_id": "m", "request": {
                    "subtype": "mcp_message", "server_name": "eco", "message": {"id": 4,
                    "method": "tools/call", "params": {"name": tool, "arguments": args}}}})
                assert receive()["response"]["response"]["mcp_response"]["result"]["isError"] != ok
            emit({"type": "result", "subtype": "success", "result": "done"})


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
        prompt = receive()["message"]["content"][0]["text"].split("User request:\n")[-1]
        if prompt == "plain":
            emit({"event": "result", "result": {"status": "SUCCESS",
                  "response": json.dumps({"action": "eco_write", "path": "unsafe", "text": "x"})}})
            return
        if prompt == "native":
            emit({"event": "step_update", "step_update": {"step_type": "tool", "tool_name": "run_command"}})
            return
        for tool, args, ok in task(prompt):
            emit({"event": "result", "result": {"status": "SUCCESS",
                  "structured_output": {"action": tool, **args}}})
            text = receive()["message"]["content"][0]["text"]
            assert json.loads(text.split(": ", 1)[1])["ok"] == ok
        emit({"event": "result", "result": {"status": "SUCCESS",
              "structured_output": {"action": "answer", "text": "done"}}})


if __name__ == "__main__":
    try:
        assert not any(k.startswith("ECO_") for k in os.environ)
        {"codex": mock_codex, "claude": mock_claude, "agy": mock_agy}[cli]()
    except EOFError:
        pass
