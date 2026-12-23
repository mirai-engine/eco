"""An MCP server that Antigravity starts to look at the images of its conversation.

It takes the number of an image and never a path, so whatever the model asks for it can only get
one of the files that the worker put in its folder."""
from __future__ import annotations

import base64
import json
import os
import re
import sys
from pathlib import Path

from common import MAX_IMAGE, image_type

SCHEMA = {"type": "object", "properties": {"number": {"type": "integer", "minimum": 1}},
          "required": ["number"], "additionalProperties": False}


def picture(folder, number):
    if type(number) is not int or not 0 < number < 1 << 31:
        return None
    for path in Path(folder).iterdir():
        if re.fullmatch(rf"img_{number}\.(png|jpeg|webp|gif)", path.name):
            fd = os.open(path, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_BINARY", 0))
            with os.fdopen(fd, "rb") as file:
                raw = file.read(MAX_IMAGE + 1)
            mime = image_type(raw)
            return {"type": "image", "mimeType": mime, "data": base64.b64encode(raw).decode()} if mime else None
    return None


def answer(folder, method, params):
    if method == "initialize":
        return {"protocolVersion": params.get("protocolVersion", "2025-06-18"), "capabilities": {"tools": {}},
                "serverInfo": {"name": "eco-images", "version": "1"}}
    if method == "tools/list":
        return {"tools": [{"name": "image", "description": "Look at an image of this conversation by its number.",
                           "inputSchema": SCHEMA}]}
    if method == "tools/call" and params.get("name") == "image":
        try:
            found = picture(folder, (params.get("arguments") or {}).get("number"))
        except (OSError, AttributeError):
            found = None
        return {"content": [found or {"type": "text", "text": "There is no image with that number now."}],
                "isError": not found}
    return {} if method == "ping" else None


def serve(folder):
    for line in sys.stdin:
        try:
            row = json.loads(line)
            ident, method, params = row.get("id"), row.get("method"), row.get("params") or {}
        except (ValueError, AttributeError):
            continue
        if ident is None or not isinstance(params, dict):
            continue
        result = answer(folder, method, params)
        reply = {"result": result} if result is not None else {"error": {"code": -32601, "message": "Unknown method"}}
        print(json.dumps({"jsonrpc": "2.0", "id": ident, **reply}), flush=True)
