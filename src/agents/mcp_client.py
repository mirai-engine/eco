"""The caller's own MCP servers. Their commands, addresses and tokens never leave this computer:
the agent computer only receives the name, description and schema of each tool."""
from __future__ import annotations

import hashlib
import http.client
import json
import os
import re
import sys
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from urllib.parse import urlsplit

from common import MAX_IMAGES, MAX_LINE, Child, Error, image
from tools import LIMIT, MCP_BYTES, MCP_TOOLS

VERSION = "2025-06-18"
START, CALL = 20, 3600


class Stdio:
    def __init__(self, server, cwd):
        env = dict(os.environ)
        env.update({v["name"]: v["value"] for v in server.get("env") or []})
        self.child = Child([server["command"], *(server.get("args") or [])], cwd, env)
        self.seq = 0

    def notify(self, method, params=None):
        self.child.write({"jsonrpc": "2.0", "method": method, **({"params": params} if params else {})})

    def request(self, method, params, seconds, canceled):
        self.seq += 1
        self.child.write({"jsonrpc": "2.0", "id": self.seq, "method": method, "params": params})
        deadline = time.monotonic() + seconds
        while True:
            try:
                row = self.child.next(deadline - time.monotonic(), canceled)
            except Error:
                if self.child.reader.is_alive():
                    self.notify("notifications/cancelled", {"requestId": self.seq})
                    raise Error("Canceled" if canceled.is_set() else "The MCP server took too long") from None
                raise Error("The MCP server stopped") from None
            if "method" in row:
                if "id" in row:
                    reply = {"result": {}} if row["method"] == "ping" else {
                        "error": {"code": -32601, "message": "Unsupported"}}
                    self.child.write({"jsonrpc": "2.0", "id": row["id"], **reply})
            elif row.get("id") == self.seq:
                return row

    def close(self):
        self.child.close()


class Http:
    """Streamable HTTP: each request is a POST answered with JSON or with an event stream."""

    def __init__(self, server, _cwd):
        self.url = urlsplit(server["url"])
        if self.url.scheme not in ("http", "https") or not self.url.hostname:
            raise Error("Unsupported MCP address")
        self.headers = {h["name"]: h["value"] for h in server.get("headers") or []}
        self.seq, self.session, self.version = 0, None, None

    def connect(self, seconds):
        kind = http.client.HTTPSConnection if self.url.scheme == "https" else http.client.HTTPConnection
        return kind(self.url.hostname, self.url.port, timeout=seconds)

    def send(self, conn, method, body=None):
        headers = {"Content-Type": "application/json", "Accept": "application/json, text/event-stream",
                   **self.headers}
        if self.session:
            headers["Mcp-Session-Id"] = self.session
        if self.version:
            headers["MCP-Protocol-Version"] = self.version
        path = (self.url.path or "/") + ("?" + self.url.query if self.url.query else "")
        conn.request(method, path, json.dumps(body).encode() if body else None, headers)
        return conn.getresponse()

    def notify(self, method, params=None):
        conn = self.connect(START)
        try:
            row = {"jsonrpc": "2.0", "method": method, **({"params": params} if params else {})}
            self.send(conn, "POST", row).read()
        finally:
            conn.close()

    def request(self, method, params, seconds, canceled):
        self.seq += 1
        conn, box = self.connect(seconds), []

        def work():
            try:
                response = self.send(conn, "POST", {"jsonrpc": "2.0", "id": self.seq, "method": method,
                                                    "params": params})
                if response.status != 200:
                    raise Error(f"The MCP server answered HTTP {response.status}")
                self.session = response.headers.get("Mcp-Session-Id") or self.session
                box.append(self.answer(response))
            except Error as exc:
                box.append(exc)
            except (OSError, ValueError, http.client.HTTPException):
                box.append(Error("Cannot reach the MCP server"))

        thread = threading.Thread(target=work, daemon=True)
        thread.start()
        deadline = time.monotonic() + seconds
        while thread.is_alive() and not canceled.is_set() and time.monotonic() < deadline:
            thread.join(.25)
        if thread.is_alive():
            if conn.sock:
                conn.sock.close()
            raise Error("Canceled" if canceled.is_set() else "The MCP server took too long")
        conn.close()
        if isinstance(box[0], Error):
            raise box[0]
        return box[0]

    def answer(self, response):
        if response.headers.get_content_type() != "text/event-stream":
            raw = response.read(MAX_LINE + 1)
            if len(raw) > MAX_LINE:
                raise Error("The MCP server sent too much data")
            return json.loads(raw)
        data, total = [], 0
        while raw := response.readline(MAX_LINE + 1):
            total += len(raw)
            if total > 2 * MAX_LINE:
                raise Error("The MCP server sent too much data")
            line = raw.decode().rstrip("\r\n")
            if line.startswith("data:"):
                data.append(line[5:])
            elif not line and data:
                row = json.loads("\n".join(data))
                data = []
                if isinstance(row, dict) and row.get("id") == self.seq and "method" not in row:
                    return row
        raise Error("The MCP server ended without an answer")

    def close(self):
        if self.session:
            conn = self.connect(2)
            try:
                self.send(conn, "DELETE").read()
            except (OSError, http.client.HTTPException):
                pass
            finally:
                conn.close()


class Server:
    def __init__(self, server, cwd):
        self.label = str(server["name"])
        kind = server.get("type", "stdio")
        if kind not in ("stdio", "http"):
            raise Error("Unsupported MCP transport")
        self.link = (Stdio if kind == "stdio" else Http)(server, cwd)
        try:
            never = threading.Event()
            hello = self.result("initialize", {"protocolVersion": VERSION, "capabilities": {},
                                "clientInfo": {"name": "eco", "version": "1"}}, START, never)
            if kind == "http":
                self.link.version = str(hello.get("protocolVersion", VERSION))
            self.link.notify("notifications/initialized")
            self.tools, cursor = [], None
            for _ in range(32):
                rows = self.result("tools/list", {"cursor": cursor} if cursor else {}, START, never)
                self.tools += rows["tools"]
                cursor = rows.get("nextCursor")
                if not cursor or len(self.tools) >= MCP_TOOLS:
                    break
        except BaseException:
            self.link.close()
            raise

    def result(self, method, params, seconds, canceled):
        row = self.link.request(method, params, seconds, canceled)
        if "error" in row:
            raise Error(str((row["error"] or {}).get("message", "The MCP server failed"))[:2000])
        return row["result"]


def tool_name(server, tool):
    full = "mcp_" + re.sub("[^A-Za-z0-9_-]", "_", f"{server}_{tool}")
    # Codex accepts names of up to 64 characters.
    return full if len(full) <= 64 else full[:55] + "_" + hashlib.sha256(full.encode()).hexdigest()[:8]


def content(result):
    """Text and images of a tools/call result, within what the agent computer accepts."""
    texts, pictures, size = [], [], 0
    for block in result.get("content") or []:
        kind = block.get("type")
        if kind == "text":
            texts.append(str(block.get("text", "")))
        elif kind == "image":
            try:
                picture, length = image(block.get("data"), block.get("mimeType"))
                if size + length > MAX_IMAGES or len(pictures) == 32:
                    raise Error("The images of one result must fit in 16 MiB")
            except Error as exc:
                texts.append(f"[Image omitted: {exc}]")
                continue
            size += length
            pictures.append(picture)
        elif kind == "resource" and isinstance((block.get("resource") or {}).get("text"), str):
            texts.append(block["resource"]["text"])
        elif kind == "resource_link":
            texts.append(str(block.get("uri", "")))
        else:
            texts.append(f"[{kind} content omitted]")
    if not texts and not pictures and result.get("structuredContent") is not None:
        texts.append(json.dumps(result["structuredContent"], ensure_ascii=False))
    raw = "\n".join(texts).encode(errors="replace")
    text = raw[:LIMIT].decode(errors="ignore") + ("\n[output truncated]" if len(raw) > LIMIT else "")
    return text or ("" if pictures else "Done"), pictures


class Servers:
    def __init__(self, configs, cwd):
        self.servers, self.routes, self.tools = [], {}, []
        if not configs:
            return

        def start(config):
            try:
                return Server(config, cwd)
            except (Error, OSError, KeyError, TypeError, ValueError, AttributeError) as exc:
                label = config.get("name") if isinstance(config, dict) else None
                # Never print a command, an address or an unexpected error: they can hold a token.
                reason = str(exc) if isinstance(exc, Error) else "invalid configuration or answer"
                print(f"eco: MCP server {label} is not available: {reason[:200]}", file=sys.stderr)
                return None

        with ThreadPoolExecutor(max_workers=8) as pool:
            self.servers = [s for s in pool.map(start, configs[:32]) if s]
        size = 0
        for server in self.servers:
            for tool in server.tools:
                if (not isinstance(tool, dict) or not isinstance(tool.get("name"), str) or
                        not isinstance(tool.get("inputSchema"), dict)):
                    continue
                name = tool_name(server.label, tool["name"])
                row = {"name": name, "description": str(tool.get("description") or "")[:16384],
                       "inputSchema": tool["inputSchema"]}
                size += len(json.dumps(row, ensure_ascii=False).encode()) + 2
                if name in self.routes or len(self.tools) == MCP_TOOLS or size > MCP_BYTES - 1024:
                    print(f"eco: MCP tool {name} is not available: too many tools", file=sys.stderr)
                    continue
                self.routes[name] = server, tool["name"]
                self.tools.append(row)

    def call(self, name, args, canceled):
        server, tool = self.routes[name]
        try:
            result = server.result("tools/call", {"name": tool, "arguments": args}, CALL, canceled)
            text, pictures = content(result)
            return result.get("isError") is not True, text, pictures
        except Error as exc:
            return False, str(exc), []
        except (OSError, KeyError, TypeError, ValueError, AttributeError):
            return False, "The MCP server sent an invalid answer", []

    def close(self):
        for server in self.servers:
            try:
                server.link.close()
            except (Error, OSError, ValueError):
                pass
        self.servers = []
