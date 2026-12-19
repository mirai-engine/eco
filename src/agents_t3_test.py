#!/usr/bin/env python3
"""Optional test against an installed T3 Code checkout, using its client and schemas."""
from contextlib import ExitStack
import os
from pathlib import Path
import subprocess
import sys

from agents_test import BINARY, Pair, output

# Running the snippets from the package directories resolves T3's own dependencies
# without copying them or changing global settings.
CHECK_QUOTAS = """
import * as Schema from "effect/Schema";
import { HttpQuotaResponse } from "./src/providerUsageLimits.ts";
import { readFileSync } from "node:fs";
import assert from "node:assert/strict";
const reply = Schema.decodeUnknownSync(HttpQuotaResponse)(JSON.parse(readFileSync(0, "utf8")));
assert.equal(reply.accounts[0].providerInstanceId, "test-codex");
assert.equal(reply.accounts.length, 3);
"""

CHECK_ACP = """
import * as Effect from "effect/Effect";
import { ChildProcess, ChildProcessSpawner } from "effect/process";
import * as NodeServices from "@effect/platform-node/NodeServices";
import * as AcpClient from "./src/client.ts";
import assert from "node:assert/strict";

const program = Effect.gen(function* () {
  const spawner = yield* ChildProcessSpawner.ChildProcessSpawner;
  for (const provider of ["codex", "claude", "agy"]) {
    const child = yield* spawner.spawn(ChildProcess.make(
      process.env.ECO_BIN, ["--host", "casa", "--share", "mirai", "acp", provider],
      { cwd: process.env.PROJECT, env: { ...process.env } },
    ));
    yield* Effect.gen(function* () {
      const acp = yield* AcpClient.AcpClient;
      const permissions = [], updates = [];
      yield* acp.handleRequestPermission(request => Effect.sync(() => {
        permissions.push(request.toolCall.kind);
        return { outcome: { outcome: "selected", optionId: "allow" } };
      }));
      yield* acp.handleSessionUpdate(msg => Effect.sync(() => updates.push(msg.update.sessionUpdate)));
      const init = yield* acp.agent.initialize({
        protocolVersion: 2, clientInfo: { name: "t3code", version: "1.0" },
        clientCapabilities: { fs: { readTextFile: false, writeTextFile: false }, terminal: false },
      });
      assert.equal(init.protocolVersion, 1);
      const session = yield* acp.agent.createSession({ cwd: process.env.PROJECT, mcpServers: [] });
      const sessionId = session.sessionId;
      const model = session.configOptions[0].options.at(-1).value;
      const config = yield* acp.agent.setSessionConfigOption({ sessionId, configId: "model", value: model });
      assert.equal(config.configOptions[0].currentValue, model);
      const response = yield* acp.agent.prompt({ sessionId, prompt: [{ type: "text", text: "go" }] });
      assert.equal(response.stopReason, "end_turn");
      assert.deepEqual(permissions, ["edit", "edit", "execute"]);
      assert(updates.includes("agent_message_chunk"));
      yield* acp.agent.closeSession({ sessionId });
      console.log(provider, "model, approvals, tools and final response passed");
    }).pipe(Effect.provide(AcpClient.layerChildProcess(child)));
  }
});
await Effect.runPromise(program.pipe(Effect.scoped, Effect.provide(NodeServices.layer)));
"""


def main(checkout):
    with ExitStack() as stack:
        pair = Pair(stack)
        pair.approve("1w")
        env = dict(pair.client, ECO_BIN=str(BINARY), PROJECT=str(pair.project))
        for key in ("USER", "SHELL", "TERM"):
            if key in os.environ:
                env[key] = os.environ[key]
        quotas = output(pair.client, *pair.flags, "usage", "--instance", "codex=test-codex")
        for package, script in [("contracts", CHECK_QUOTAS), ("effect-acp", CHECK_ACP)]:
            subprocess.run(["node", "--input-type=module", "-e", script], env=env,
                           cwd=checkout / "packages" / package, input=quotas.encode(), timeout=45, check=True)
        for provider in ("codex", "claude", "agy"):
            assert (pair.project / (provider + ".copy")).read_text() == "hola ☀\n"


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("usage: python3 -B src/agents_t3_test.py /path/to/t3code")
    main(Path(sys.argv[1]).resolve())
