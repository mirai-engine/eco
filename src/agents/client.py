"""Local CLI, authenticated Eco stdio channel and T3's optional quota source."""
from __future__ import annotations

import argparse
import hmac
import json
import os
import re
import threading
from http.server import BaseHTTPRequestHandler, HTTPServer

import t3
from common import Child, ECO, Error, PROTOCOL, PROVIDERS, eco_env, name, target


NOT_OPEN = ("The other computer did not open its agents. It may be off, or your access may have ended. "
            "Choose Ask to use agents in Eco Control.")


class Channel(Child):
    def __init__(self, host, op, **params):
        self.keys = target(host)
        super().__init__([ECO, "--host", host, "--pc", "agent-channel"], env=eco_env(self.keys))
        try:
            self.write({"version": PROTOCOL, "op": op, "identity": self.keys[0],
                        "peer": self.keys[1], **params})
        except Error:  # The refusal came before this was written.
            self.close()
            raise Error(NOT_OPEN) from None
        except BaseException:
            self.close()
            raise

    def receive(self, timeout=45):
        try:
            msg = self.next(timeout)
        except Error:
            raise Error(NOT_OPEN) from None
        if msg.get("type") == "error":
            raise Error(str(msg.get("message", "Agent failed"))[:350])
        return msg


def ask(host, op):
    with Channel(host, op) as channel:
        reply = channel.receive()
    if reply.get("type") != op or not isinstance(reply.get("agents"), list):
        raise Error("Unexpected response from Eco agent service")
    return reply


def inventory(host, op):
    return ask(host, op)["agents"]


def quotas(host, instances):
    rows = inventory(host, "usage")
    accounts = []
    for row in rows:
        provider = row["id"]
        if provider not in PROVIDERS or not row.get("windows"):
            continue
        item = {"id": host + "-" + provider, "label": f"{provider} · {host}",
                "windows": row["windows"]}
        if provider in instances:
            item["providerInstanceId"] = instances[provider]
        accounts.append(item)
    if not accounts and any(r.get("unavailable") for r in rows):
        raise Error("Subscription limits unavailable. Check the provider logins and CLI versions.")
    return {"version": 1, "accounts": accounts}


def t3_quotas():
    """Limits from every computer added to T3 Code. One that is off does not hide the rest."""
    accounts, failed = [], None
    for host, item in t3.load().items():
        try:
            accounts += quotas(host, item["ids"])["accounts"]
            t3.shares_limits(host)
        except (Error, KeyError, TypeError, ValueError, OSError) as exc:
            if item["usage"]:
                failed = exc
    if failed and not accounts:
        raise Error("No computer reported limits") from failed
    return {"version": 1, "accounts": accounts}


def serve_limits(port, collect, interval=60):
    # Refresh in the background. T3 times out after ten seconds, even when e.g.
    # a fresh account/rateLimits/read is waiting on the provider network.
    token = os.getenv("ECO_USAGE_TOKEN")
    stop = threading.Event()
    snapshot = None

    def refresh():
        nonlocal snapshot
        while not stop.is_set():
            try:
                snapshot = json.dumps(collect(), allow_nan=False).encode()
            except (Error, KeyError, TypeError, ValueError, OSError):
                snapshot = None
            stop.wait(interval)

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def handle(self):
            self.connection.settimeout(4)
            super().handle()

        def do_GET(self):
            if self.path != "/usage" or self.headers.get("Host") != f"127.0.0.1:{self.server.server_port}":
                self.send_error(404)
                return
            if token and not hmac.compare_digest(self.headers.get("Authorization", "").encode(),
                                                ("Bearer " + token).encode()):
                self.send_error(401)
                return
            payload = snapshot
            if payload is None:
                self.send_error(503)
                return
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Cache-Control", "no-store")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)

    try:
        server = HTTPServer(("127.0.0.1", port), Handler)
    except (OSError, OverflowError):
        raise Error("Cannot listen on that loopback port") from None
    with server:
        print(f"http://127.0.0.1:{server.server_port}/usage", flush=True)
        threading.Thread(target=refresh, daemon=True).start()
        try:
            server.serve_forever()
        except KeyboardInterrupt:
            pass
        finally:
            stop.set()


def main(host, share, action, *args):
    if action == "t3" and args == ("serve",):
        # Each refresh starts the provider CLIs on the other computers, so do it sparingly.
        serve_limits(t3.PORT, t3_quotas, 300)
        return
    name(host)
    if action == "t3":
        if args == ("add",):
            t3.add(host, name(share) if share else "", ask(host, "agents"))
        elif args == ("remove",):
            t3.remove(host)
        else:
            raise Error("Expected t3 add or t3 remove")
        return
    parser = argparse.ArgumentParser(prog="eco --host NAME " + action)
    if action == "agents":
        parser.add_argument("--json", action="store_true")
        if parser.parse_args(args).json:
            print(json.dumps(inventory(host, "agents")))
        else:
            for agent in inventory(host, "agents"):
                status = {True: "signed in", False: "signed out", None: "unknown"}[agent["authenticated"]]
                if not agent["installed"]:
                    status = "not installed"
                names = [m["name"] + " (version unconfirmed)" for m in agent["models"]]
                print(agent["id"], status, ", ".join(names), sep="\t")
    elif action == "usage":
        parser.add_argument("--serve", metavar="PORT", type=int)
        parser.add_argument("--instance", metavar="AGENT=T3_ID", action="append", default=[])
        opts = parser.parse_args(args)
        instances = {}
        for val in opts.instance:
            agent, _, ident = val.partition("=")
            if agent not in PROVIDERS or not re.fullmatch("[a-zA-Z][a-zA-Z0-9_-]{0,63}", ident):
                parser.error("Expected --instance AGENT=T3_ID")
            instances[agent] = ident
        if opts.serve is None:
            print(json.dumps(quotas(host, instances)))
        else:
            keys = target(host)

            def collect():
                if target(host) != keys:
                    raise Error("Quota source device changed")
                return quotas(host, instances)
            serve_limits(opts.serve, collect)
    else:
        from acp import ACP
        parser.add_argument("provider", choices=PROVIDERS)
        opts = parser.parse_args(args)
        ACP(host, name(share) if share else "", opts.provider, Channel).serve()
