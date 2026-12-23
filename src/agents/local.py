"""Run the project tools on this computer, inside the folder of the session."""
from __future__ import annotations

import base64
import os
import shutil
import signal
import stat
import subprocess
import tempfile
import threading
from pathlib import Path

from common import Error, MAX_IMAGE, image_type
from tools import LIMIT, Output, RUN_DEFAULT, page, replace_once

FILE_MAX = 32 * 1024 * 1024  # A larger file is not even paged.


def kill_tree(p):
    """End a command and everything it started."""
    if os.name == "nt":
        subprocess.run(["taskkill", "/T", "/F", "/PID", str(p.pid)], stdin=subprocess.DEVNULL,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)
    else:
        try:
            os.killpg(p.pid, signal.SIGKILL)
        except (ProcessLookupError, PermissionError):
            pass


def shell():
    if os.name != "nt":
        return "/bin/sh"
    # A bare bash.exe on PATH can be the one of WSL, which sees other paths.
    git = shutil.which("git")
    roots = [Path(git).parent.parent] if git else []
    roots += [Path(os.environ[k]) / tail for k, tail in (("ProgramFiles", "Git"), ("ProgramW6432", "Git"),
                                                        ("LOCALAPPDATA", "Programs/Git")) if os.environ.get(k)]
    for root in roots:
        if (root / "bin/bash.exe").is_file():
            return str(root / "bin/bash.exe")
    raise Error("Running commands on Windows needs Git Bash")


def command_env(script):
    # T3 starts this process with the token of its own MCP server. A command must not
    # print it to the agent by accident.
    env = {k: v for k, v in os.environ.items() if not k.startswith(("ECO_", "T3_ACP_"))}
    # Git Bash rewrites command lines, so the script travels in the environment.
    env["ECO_SCRIPT"] = script
    return env


class Local:
    def __init__(self, root):
        self.root = Path(root).resolve(strict=True)
        self.lock = threading.Lock()
        self.running = None
        self.stopped = False

    def path(self, value):
        """Follow links before checking, so none of them leads out of the folder."""
        try:
            path = (self.root / value).resolve()
        except (OSError, RuntimeError):
            raise Error("Cannot resolve that path") from None
        if path != self.root and self.root not in path.parents:
            raise Error("Path must be inside the selected folder")
        return path

    def bytes(self, value, limit):
        path = self.path(value)
        try:
            # Opening a pipe or a device could block forever.
            if not path.is_file():
                raise Error("No such file")
            with open(path, "rb") as file:
                data = file.read(limit + 1)
        except OSError as exc:
            raise Error("Cannot read that file: " + (exc.strerror or "error")) from None
        if len(data) > limit:
            raise Error(f"The file exceeds {limit // (1024 * 1024)} MiB")
        return data

    def write(self, value, text):
        path = self.path(value)
        if path == self.root or path.is_dir():
            raise Error("That path is a folder")
        try:
            path.parent.mkdir(parents=True, exist_ok=True)
            mode = stat.S_IMODE(path.stat().st_mode) if path.exists() else None
            fd, tmp = tempfile.mkstemp(dir=path.parent, prefix=".eco-")
            try:
                with os.fdopen(fd, "wb") as file:
                    file.write(text.encode())
                if mode is None:
                    # mkstemp is private. A new file gets the permissions any program would give it.
                    mask = os.umask(0)
                    os.umask(mask)
                    mode = 0o666 & ~mask
                os.chmod(tmp, mode)
                os.replace(tmp, path)
            except BaseException:
                Path(tmp).unlink(missing_ok=True)
                raise
        except OSError as exc:
            raise Error("Cannot write that file: " + (exc.strerror or "error")) from None
        return "Saved " + value

    def run(self, args):
        cwd = self.path(args["cwd"])
        if not cwd.is_dir():
            raise Error("No such directory")
        seconds = args.get("timeout_ms", RUN_DEFAULT) / 1000
        start = {} if os.name == "nt" else {"start_new_session": True}
        argv = [shell(), "-c", 'eco=$ECO_SCRIPT; unset ECO_SCRIPT; eval "$eco"', "sh"]
        with self.lock:
            if self.stopped:
                raise Error("Canceled")
            try:
                p = subprocess.Popen(argv, cwd=cwd, env=command_env(args["command"]), stdin=subprocess.DEVNULL,
                                     stdout=subprocess.PIPE, stderr=subprocess.STDOUT, **start)
            except OSError:
                raise Error("Cannot start the shell") from None
            self.running = p
        output = Output()

        def drain():
            while data := os.read(p.stdout.fileno(), 65536):
                output.add(data)

        reader = threading.Thread(target=drain, daemon=True)
        reader.start()
        late = False
        try:
            p.wait(seconds)
        except subprocess.TimeoutExpired:
            late = True
        finally:
            with self.lock:
                self.running = None
            # Also ends what the script left in the background, which would keep the pipe open.
            kill_tree(p)
            p.wait()
            reader.join(5)
        if not reader.is_alive():
            p.stdout.close()
        text = output.text()
        if self.stopped:
            raise Error("Canceled")
        if late:
            raise Error(f"Stopped after {seconds:g} s. Do not assume the operation had no effect.\n{text}")
        if p.returncode:
            raise Error(f"Exit {p.returncode}. Do not assume the operation had no effect.\n{text}")
        return text or "Exit 0"

    def stop(self):
        """End the running command at once and refuse to start another until resume()."""
        with self.lock:
            self.stopped = True
            if self.running:
                kill_tree(self.running)

    def resume(self):
        self.stopped = False

    def execute(self, tool, args):
        """Return the text and the images of the result."""
        if tool == "eco_run":
            return self.run(args), []
        path = args["path"]
        if tool == "eco_list":
            try:
                with os.scandir(self.path(path)) as entries:
                    names = sorted(e.name + ("/" if e.is_dir() else "") for e in entries)
            except OSError as exc:
                raise Error("Cannot list that directory: " + (exc.strerror or "error")) from None
            text = "\n".join(names)
            if len(text.encode(errors="replace")) > LIMIT:
                raise Error("Too many entries. Use eco_run to list a part of them.")
            return text or "Empty", []
        if tool == "eco_read_image":
            data = self.bytes(path, MAX_IMAGE)
            mime = image_type(data)
            if not mime:
                raise Error("Not a PNG, JPEG, WebP or GIF image")
            return f"{path}: {mime}, {len(data)} bytes", [
                {"data": base64.b64encode(data).decode(), "mimeType": mime}]
        if tool == "eco_read":
            return page(self.bytes(path, FILE_MAX), args), []
        text = args["text"] if tool == "eco_write" else replace_once(
            page(self.bytes(path, LIMIT), {}), args["old"], args["new"])
        return self.write(path, text), []
