#!/usr/bin/env python3
"""Optional test against an installed T3 Code checkout, using its client and schemas."""
from contextlib import ExitStack
import os
from pathlib import Path
import subprocess
import sys

from agents_test import BINARY, PNG, Pair, output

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

# The file Eco writes must decode with T3's own schemas, down to the provider's settings.
CHECK_SETTINGS = """
import * as Schema from "effect/Schema";
import { ServerSettings } from "../contracts/src/settings.ts";
import { AcpRegistrySettings } from "./src/settings.ts";
import { readFileSync } from "node:fs";
import assert from "node:assert/strict";
const file = JSON.parse(readFileSync(0, "utf8"));
const settings = Schema.decodeUnknownSync(ServerSettings)(file);
for (const agent of ["codex", "claude", "agy"]) {
  const entry = settings.providerInstances["eco-casa-" + agent];
  assert.equal(entry.driver, "acpRegistry");
  const config = Schema.decodeUnknownSync(AcpRegistrySettings)(entry.config);
  assert.equal(config.source, "local");
  assert.equal(config.commandPath, process.env.ECO_BIN);
  assert.deepEqual(config.commandArgs, ["--host", "casa", "acp", agent]);
}
assert.equal(settings.usageLimitSources.eco.kind, "http");
console.log("generated T3 settings accepted");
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
      process.env.ECO_BIN, ["--host", "casa", "acp", provider],
      { cwd: process.env.PROJECT, env: { ...process.env } },
    ));
    yield* Effect.gen(function* () {
      const acp = yield* AcpClient.AcpClient;
      const permissions = [], updates = [], said = [];
      yield* acp.handleRequestPermission(request => Effect.sync(() => {
        permissions.push(request.toolCall.kind);
        return { outcome: { outcome: "selected", optionId: "allow" } };
      }));
      yield* acp.handleSessionUpdate(msg => Effect.sync(() => {
        updates.push(msg.update.sessionUpdate);
        if (msg.update.sessionUpdate === "agent_message_chunk") said.push(msg.update.content.text);
      }));
      const init = yield* acp.agent.initialize({
        protocolVersion: 2, clientInfo: { name: "t3code", version: "1.0" },
        clientCapabilities: { fs: { readTextFile: false, writeTextFile: false }, terminal: false },
      });
      assert.equal(init.protocolVersion, 1);
      const caps = init.agentCapabilities;
      assert.equal(caps.loadSession, true);
      assert.equal(caps.promptCapabilities.image, true);
      // The shape that T3 gives its own server for an agent that defers tools through a proxy.
      const mcpServers = [{ name: "t3-code", command: process.env.MCP, args: ["--serve", "PRIVATE-ARGUMENT"],
        env: [{ name: "MCP_TOKEN", value: "PRIVATE-TOKEN" }] }];
      const session = yield* acp.agent.createSession({ cwd: process.env.PROJECT, mcpServers });
      const sessionId = session.sessionId;
      const model = session.configOptions[0].options.at(-1).value;
      const config = yield* acp.agent.setSessionConfigOption({ sessionId, configId: "model", value: model });
      assert.equal(config.configOptions[0].currentValue, model);
      // The option that T3 shows as Effort is found by its category.
      const thought = config.configOptions.find(option => option.category === "thought_level");
      assert(thought.type === "select" && thought.currentValue === "default");
      assert(["low", "high"].every(level => thought.options.some(option => option.value === level)));
      const harder = yield* acp.agent.setSessionConfigOption({ sessionId, configId: thought.id, value: "high" });
      assert.equal(harder.configOptions.find(option => option.id === thought.id).currentValue, "high");
      assert.equal(harder.configOptions[0].currentValue, model);
      yield* acp.agent.prompt({ sessionId, prompt: [{ type: "text", text: "effort" }] });
      assert.match(said.join(""), /high/);
      const response = yield* acp.agent.prompt({ sessionId, prompt: [{ type: "text", text: "go" }] });
      assert.equal(response.stopReason, "end_turn");
      assert.deepEqual(permissions, ["edit", "edit", "execute"]);
      assert(updates.includes("agent_message_chunk"));
      permissions.length = 0;
      const prompt = [{ type: "text", text: "mcp" }];
      prompt.push({ type: "image", data: process.env.PNG, mimeType: "image/png" });
      assert.equal((yield* acp.agent.prompt({ sessionId, prompt })).stopReason, "end_turn");
      assert.deepEqual(permissions, ["other", "other"]);
      yield* acp.agent.closeSession({ sessionId });
      updates.length = 0;
      const loaded = yield* acp.agent.loadSession({ sessionId, cwd: process.env.PROJECT, mcpServers });
      assert.equal(loaded.configOptions[0].currentValue, "default");
      assert.deepEqual(updates, ["user_message_chunk", "agent_message_chunk", "user_message_chunk", "agent_message_chunk",
                                 "user_message_chunk", "agent_message_chunk"]);
      yield* acp.agent.closeSession({ sessionId });
      console.log(provider, "model, effort, approvals, tools, MCP, images and session load passed");
    }).pipe(Effect.provide(AcpClient.layerChildProcess(child)));
  }
});
await Effect.runPromise(program.pipe(Effect.scoped, Effect.provide(NodeServices.layer)));
"""


def main(checkout):
    with ExitStack() as stack:
        pair = Pair(stack, one_way=True)
        pair.allow()
        env = dict(pair.client, ECO_BIN=str(BINARY), PROJECT=str(pair.project), PNG=PNG,
                   MCP=str(pair.test_bin / "mcp"))
        for key in ("USER", "SHELL", "TERM"):
            if key in os.environ:
                env[key] = os.environ[key]
        quotas = output(pair.client, *pair.flags, "usage", "--instance", "codex=test-codex")
        t3 = pair.base / "t3"
        (t3 / "userdata").mkdir(parents=True)
        output(dict(pair.client, T3CODE_HOME=str(t3)), *pair.flags, "t3", "add")
        subprocess.run(["node", "--input-type=module", "-e", CHECK_SETTINGS], env=env,
                       cwd=checkout / "packages/provider-acp-registry",
                       input=(t3 / "userdata/settings.json").read_bytes(), timeout=45, check=True)
        for package, script in [("contracts", CHECK_QUOTAS), ("effect-acp", CHECK_ACP)]:
            subprocess.run(["node", "--input-type=module", "-e", script], env=env,
                           cwd=checkout / "packages" / package, input=quotas.encode(), timeout=45, check=True)
        for provider in ("codex", "claude", "agy"):
            assert (pair.project / (provider + ".copy")).read_text() == "hola ☀\n"


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("usage: python3 -B src/agents_t3_test.py /path/to/t3code")
    main(Path(sys.argv[1]).resolve())
