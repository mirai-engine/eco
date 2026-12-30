"""Add this computer's approved Eco agents to T3 Code's settings.json, or take them out."""
from __future__ import annotations

import json
import os
import re
import tempfile
from pathlib import Path

from common import ECO, Error, eco_info, home, name

LABELS = {"codex": "Codex", "claude": "Claude", "agy": "Antigravity"}
PORT = 9843
SOURCE = "eco"
URL = f"http://127.0.0.1:{PORT}/usage"


def replace(path, data, mode=0o600):
    """Atomic, so neither T3 Code nor the tray can read a partial file."""
    fd, tmp = tempfile.mkstemp(dir=path.parent, prefix=path.name + ".")
    try:
        with os.fdopen(fd, "wb") as out:
            out.write(data)
            out.flush()
            os.fsync(out.fileno())
        os.chmod(tmp, mode)
        os.replace(tmp, path)
    except BaseException:
        Path(tmp).unlink(missing_ok=True)
        raise


# One line per computer: name, folder or nothing for any, usage or no-usage, agent=instance pairs.
# Before Eco 0.16 a computer could keep its limits to itself, and then the line says no-usage.
# Eco only ever changes or removes the T3 entries recorded here.
def load():
    try:
        rows = (home() / "t3.conf").read_text().splitlines()
    except FileNotFoundError:
        return {}
    result = {}
    for row in rows:
        try:
            host, share, usage, ids = row.split("\t")
            result[name(host)] = {"share": name(share) if share else "", "usage": usage == "usage",
                                  "ids": dict(pair.split("=") for pair in ids.split(","))}
        except ValueError:
            raise Error("Invalid t3.conf in the Eco folder") from None
    return result


def save(state):
    rows = ["\t".join((host, item["share"], "usage" if item["usage"] else "no-usage",
                       ",".join(f"{k}={v}" for k, v in item["ids"].items())))
            for host, item in sorted(state.items())]
    path = home() / "t3.conf"
    if rows:
        replace(path, ("\n".join(rows) + "\n").encode())
    else:
        path.unlink(missing_ok=True)


def edit(change):
    base = Path(os.environ.get("T3CODE_HOME") or Path.home() / ".t3") / "userdata"
    if not base.is_dir():
        raise Error("T3 Code was not found on this computer. Open it once and try again.")
    # Keep a settings file that is a link to e.g. a dotfiles checkout.
    path = Path(os.path.realpath(base / "settings.json"))
    try:
        before = path.read_bytes()
        mode = path.stat().st_mode & 0o777
    except FileNotFoundError:
        before, mode = None, 0o600
    try:
        data = json.loads(before) if before is not None else {}
        if (not isinstance(data, dict) or not isinstance(data.get("providerInstances", {}), dict) or
                not isinstance(data.get("usageLimitSources", {}), dict)):
            raise ValueError
    except (ValueError, RecursionError):
        raise Error("T3 Code's settings.json has comments or errors, so Eco left it unchanged. "
                    "Add the agents in Settings > Providers instead.") from None
    original = json.dumps(data)
    change(data)
    if json.dumps(data) == original:
        return
    after = json.dumps(data, indent=2, ensure_ascii=False).encode() + b"\n"
    if before is not None:
        replace(home() / "t3-settings.backup.json", before)
        # T3 may have saved since the read above. Never undo its change.
        if path.read_bytes() != before:
            raise Error("T3 Code changed its settings at the same time. Try again.")
    replace(path, after, mode)


def instance(host, provider):
    ident = re.sub("[^A-Za-z0-9_-]", "-", f"eco-{host}-{provider}")
    if len(ident) > 64:
        raise Error("Use a shorter name for this computer")
    return ident


def owned(entry, host, provider):
    """An entry that runs this agent through Eco, including one the user made by hand."""
    config = entry.get("config") if isinstance(entry, dict) else None
    args = config.get("commandArgs") if isinstance(config, dict) else None
    return (isinstance(args, list) and entry.get("driver") == "acpRegistry" and len(args) in (4, 6) and
            args[:2] == ["--host", host] and args[-2:] == ["acp", provider])


def executable():
    if "/AppTranslocation/" in ECO:
        # macOS runs a just downloaded app from a temporary path that disappears.
        raise Error("Move Eco to the Applications folder, open it from there and try again")
    # Prefer the user's link. It keeps working after an update installs a new version folder.
    link = Path.home() / ".local" / "bin" / Path(ECO).name
    try:
        if link.samefile(ECO):
            return str(link)
    except OSError:
        pass
    return ECO


def folder(host, granted, chosen):
    """The shared folder the agents are limited to, or nothing to use them on any folder."""
    if chosen and granted not in ("*", chosen):
        raise Error(f"{host} shares its agents for the folder {granted}")
    return chosen or ("" if granted == "*" else name(granted))


def add(host, chosen, reply):
    share = folder(host, reply.get("share", "*"), chosen)
    agents = [a for a in reply["agents"] if a.get("id") in LABELS and a.get("installed")]
    if not agents:
        raise Error(f"No agents are installed on {host}")
    state = load()
    previous = state.get(host, {"ids": {}})["ids"]
    ids = {a["id"]: previous.get(a["id"]) or instance(host, a["id"]) for a in agents}
    usage = reply.get("usage") is True
    env = []
    if os.environ.get("ECO_HOME") and home() != Path.home() / ".eco":
        env = [{"name": "ECO_HOME", "value": str(home()), "sensitive": False}]

    def change(data):
        entries = data.setdefault("providerInstances", {})
        for provider, ident in previous.items():
            if provider not in ids and owned(entries.get(ident), host, provider):
                del entries[ident]
        for provider, ident in ids.items():
            entry = entries.get(ident)
            if entry is not None and not owned(entry, host, provider):
                raise Error(f"T3 Code already has a different provider called {ident}")
            # Keep the user's name, color, custom models and on/off choice.
            if entry is None:
                entry = entries[ident] = {"driver": "acpRegistry", "enabled": True,
                                          "displayName": f"{LABELS[provider]} · {host}"}
            entry["config"] = {**entry.get("config", {}), "source": "local", "commandPath": executable(),
                               "commandArgs": ["--host", host, *(["--share", share] if share else []),
                                               "acp", provider]}
            others = [v for v in entry.get("environment", []) if v.get("name") != "ECO_HOME"]
            if others or env:
                entry["environment"] = others + env
        state[host] = {"share": share, "usage": usage, "ids": ids}
        sources(data, state)

    edit(change)
    save(state)
    paths = [row.split("\t")[2] for row in eco_info("share", "list")
             if share and row.startswith(f"share\t{share}\t")]
    print("Added to T3 Code: " + ", ".join(f"{LABELS[p]} · {host}" for p in ids))
    if paths:
        print(f"Open {paths[0]} as the project in T3 Code to use them.")
    elif not share:
        print("They work in any project of T3 Code on this computer.")
    for agent in agents:
        if agent.get("authenticated") is False:
            print(f"{LABELS[agent['id']]} is signed out on {host}.")


def shares_limits(host):
    """That computer was updated since its agents were added here."""
    state = load()
    if host in state and not state[host]["usage"]:
        state[host]["usage"] = True
        edit(lambda data: sources(data, state))
        save(state)


def sources(data, state):
    entries = data.setdefault("usageLimitSources", {})
    if any(item["usage"] for item in state.values()):
        # A source for the same address, e.g. one added by hand, already shows these limits.
        if not any(isinstance(e, dict) and e.get("url") == URL for e in entries.values()):
            entries[SOURCE] = {"kind": "http", "label": "Eco", "url": URL, "enabled": True}
    elif isinstance(entries.get(SOURCE), dict) and entries[SOURCE].get("url") == URL:
        del entries[SOURCE]
    if not entries:
        del data["usageLimitSources"]


def remove(host):
    state = load()
    item = state.pop(host, None)
    if item is None:
        raise Error(f"Eco has not added agents from {host} to T3 Code")

    def change(data):
        entries = data.get("providerInstances", {})
        for provider, ident in item["ids"].items():
            if owned(entries.get(ident), host, provider):
                del entries[ident]
        sources(data, state)

    edit(change)
    save(state)
    print(f"Removed the agents from {host} from T3 Code")
