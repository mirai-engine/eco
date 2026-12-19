# Remote agents for T3 Code

[Guía rápida en español](agentes.md)

Run T3 Code on the project computer and use existing CLI sign-ins on a second computer.
This preview supports `codex`, `claude` and `agy`. T3 launches a local ACP command. The
command opens an authenticated Eco stream to the agent computer. Project tools return over
a second authenticated connection to a **named share on the project computer**. Each
direction reuses Eco's client daemon. There is no project mount or sync step.

## Requirements

- Build the same revision on both computers. `./src/build.sh` or `src/build-windows.ps1`
  installs the optional `eco-agents` Python package next to the CLI. Keep them together.
  `./src/build.sh app` embeds it under `Contents/Resources` on macOS. Eco's existing
  commands work without Python.
- Use Python 3.9+ on both sides. Eco looks for `python3` on Unix or `python.exe` on Windows
  in absolute PATH entries. Set `ECO_AGENT_PYTHON` to an absolute executable path if needed.
  The runtime uses the standard library and starts in Python isolated mode.
- Install the desired native CLI on the agent computer, signed in as the user running the
  Eco listener. To override discovery, set `ECO_AGENT_CODEX`, `ECO_AGENT_CLAUDE` or
  `ECO_AGENT_AGY` on that listener to an absolute executable path. Windows requires a native
  executable. The project computer does not need those CLIs. The agent computer does not
  need T3 Code.
- For a remote house, check [UDP rendezvous](relay.md). The standard coordinator introduces
  paired peers. Both connections need a direct route. No changes to the coordinator, router
  settings or desktop permissions are part of this feature.

## Permissions

Use **Devices → Pair computer → Pair both ways** with both listeners running and verify the
code on both screens. For these examples, `casa` is the agent computer's alias on the project
computer. `mac` is the project computer's alias on the agent computer. Substitute the actual
aliases. Both directions must use the saved server keys and pins. Check the two `whoami`
outputs. Each `identity` must equal the other computer's `peer`.

On the **project computer**, check the connection and add a share if needed.

```sh
eco --host casa --pc whoami
eco --host casa route
eco share add mirai /absolute/path/to/project
eco access list
```

Use the tray's **Devices → casa → Access to this computer → mirai** or grant the guest
the minimum rights needed. Set `CASA_PUB` to the `peer` field above. For example, to allow
read, write and scoped command execution for one hour, use
`eco access grant "$CASA_PUB" mirai rwx 3600`. Use the listener's Run mode for commands.
For file-only work use `r` or `rw` and the corresponding listener mode. A timed or persistent
grant is required. **Allow once** does not survive client reconnections.

On the **agent computer**, leave the listener in Read mode and give the other computer the
Guest role with no desktop access. It needs no share there. Verify the return path, then
opt in under **Devices → mac → Access to this computer → Share agents…** or with the CLI.

```sh
eco --host mac --pc whoami
eco --host mac --share mirai route
eco --host mac --share mirai list .
eco --host mac agents allow
```

`agents allow` changes **local** policy. The named device can now prompt the three CLIs
and query sign-in status, model lists and limits. This may consume paid quota. To restrict
the list, supply the names, e.g. `eco --host mac agents allow codex claude`. Each call replaces
the previous list. `eco access list` shows `agents` records. No agent access exists by default.

On the project computer, use **Devices → casa → List agents** or run the following commands.

```sh
eco --host casa agents
eco --host casa agents --json
eco --host casa usage
```

## T3 Code

Open **Settings → Providers → Add provider → Show more → Local ACP command** on the
project computer. Use the absolute path of this build's `eco` executable, e.g.
`/Applications/Eco.app/Contents/MacOS/eco`. Enter each argument in a separate row,
without shell quoting. Create one entry for each provider you want.

| Display name | Arguments in order |
| --- | --- |
| Eco · Codex · casa | `--host` `casa` `--share` `mirai` `acp` `codex` |
| Eco · Claude · casa | `--host` `casa` `--share` `mirai` `acp` `claude` |
| Eco · Antigravity · casa | `--host` `casa` `--share` `mirai` `acp` `agy` |

Choose the model in T3. Start with **Supervised**. Eco requests permission for each edit
and command. T3 can answer automatically in other permission modes. Use the exact project
root shared as `mirai`. T3 can probe available models in a temporary directory, but Eco
checks the folder, local guest grant and device identity before sending a prompt and
before approving each tool. A worktree in another directory needs its own named share
and matching command.

The adapter supports ACP v1 over stdio, model selection, text prompts, streamed updates,
permissions, cancellation and session close. The T3 client negotiates v1 from its v2 probe.
It does not forward client MCP servers, load past native conversations or pass image prompts.
Canceling a turn closes the remote worker. A later prompt reconnects with fresh provider
context. No command is automatically replayed after an interruption.

## Subscription limits

Choose **Devices → casa → Subscription limits for T3 → Start source**, then **Copy URL**.
Alternatively, run `eco --host casa usage --serve 9843` in the foreground. Add
`http://127.0.0.1:9843/usage` under **Settings → Providers → Usage providers → Add HTTP
source**. Check **Usage → Limits** after the first refresh. The server stays on loopback,
refreshes once a minute and returns 503 while the first snapshot is pending or unavailable.
Stop the source or quit the tray to stop polling.

By default any process on this computer can read the loopback snapshot. Set `ECO_USAGE_TOKEN`
on the launching process and enter the matching bearer token in T3 to require authentication.
Use a separate token, never a provider credential. To bind bars to T3's thread cards, use
the actual instance IDs assigned by T3 with the foreground command.

```sh
eco --host casa usage --serve 9843 --instance codex=my-codex --instance claude=my-claude --instance agy=my-agy
```

The response contains only labels, optional instance IDs and reported quota windows.
Unavailable windows are omitted. This does not import token history, costs, reset credits
or account credentials.

## Boundaries and verification

Both devices and the installed CLI programs must be trusted. A folder grant belongs to
the guest device. Any process using that identity can exercise the grant outside T3.
Keep secrets and Eco configuration outside the share. A file inside it can contain
untrusted instructions. Review edits and commands before accepting them. Prompts, selected
file contents and tool output can reach the other computer and the model service. The
CLIs can update caches, logs, session history or their own sign-in state there.

The fixed agent operation accepts no executable, shell arguments or environment from the
peer. Each provider starts in its own temporary directory. The five project tools are
`eco_list`, `eco_read`, `eco_write`, `eco_edit` and `eco_run`. Text files and command output
are limited to 128 KiB, prompts to 512 KiB and commands to 120 seconds. Edits require a
single exact match. An edit is a read followed by a write. Avoid concurrent edits to the
same file. [Scoped execution](README.md#scoped-execution-and-gpu-access) still applies.

- Codex must acknowledge `isolatedDynamicTools` before the worker sends the prompt.
  The app-server receives only the five dynamic tools and an empty environment list.
- Claude Code runs in restricted mode with built-in tools disabled and one in-process
  MCP server. Its tools use the same five operations.
- Antigravity is **experimental**. Eco uses a temporary primary agent with an empty tool
  list, strict permissions, deny rules and structured decisions. It checks the startup
  profile, mode, schema and directory and stops on reported native actions. The CLI can
  advertise its general tool registry even when the profile is restricted. This is a
  policy boundary inside the CLI. The CLI runs under the agent computer's user account.
  Start a fresh session to change the Antigravity model.

Run `python3 -B src/agents_test.py -v` after building on macOS or Linux. The suite uses
real loopback listeners and simulated providers. `python3 -B src/agents_cli_test.py` is an
optional compatibility check with all three executables installed. It uses disposable homes,
local model responses for Codex and Claude, and a startup check for Antigravity. CLI versions
tested on Apple Silicon were Codex 0.179.0, Claude Code 2.1.353 and Antigravity 1.6.1.
With Node.js and an installed T3 checkout, run
`python3 -B src/agents_t3_test.py /path/to/t3code` to verify the ACP client and HTTP
quota schema against the simulated providers. This leaves T3 settings untouched.

## Stop access or roll back

On the agent computer use **Revoke agents** or `eco --host mac agents revoke`. This closes
the active agent channel on the next policy check. Resetting the guest's role or forgetting
the device clears the grant too. Revoke the independent project grant on the project
computer with `eco access revoke "$CASA_PUB" mirai`. Stopping a session cannot undo completed
writes or quota consumption. Before returning to Eco 0.11, remove all `agents` grants with
this build. Earlier versions reject policy files with the new record type.
