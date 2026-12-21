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
- For separate networks, configure [UDP rendezvous](relay.md) on both computers.
  First-time internet invitations require a coordinator on the same build with both
  public keys admitted. Both connections still need a direct UDP path.

## Permissions

Start both managed servers. On the project computer select **Devices → Pair computer →
Create code** and choose **Same network** or **Another network**. On the agent computer
select **Enter code**, type the eight characters and choose **Connect**. Compare the
verification digits on both screens before selecting **Pair both ways** on the project
computer. You can also pair by IP address. For these examples, `casa` is the agent computer's alias on the project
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

Use the tray's **Devices → casa → What you allow casa → mirai** or grant the guest
the minimum rights needed. Set `CASA_PUB` to the `peer` field above. For example, to allow
read, write and scoped command execution for one hour, use
`eco access grant "$CASA_PUB" mirai rwx 3600`. Use the listener's Run mode for commands.
For file-only work use `r` or `rw` and the corresponding listener mode. A timed or persistent
grant is required. **Allow once** does not survive client reconnections.

On the **agent computer**, the listener can stay in Read mode. Agents are a permission of their
own. The other computer needs no share there, and it can also have full access or watch the
screen. Verify the return path.

```sh
eco --host mac --pc whoami
eco --host mac --share mirai route
eco --host mac --share mirai list .
```

### Request access from the project computer

In **Devices → casa → Use the agents of casa in T3 Code**, choose **Ask to use agents** and select the
local folder. The equivalent CLI is `eco --host casa --share mirai agents request`.
The request travels on the device connection. Only the folder name is sent. Keep the
command running until the other computer responds or cancel it. The listener holds the
request for up to five minutes. A device can have one outstanding request for agents,
a folder or desktop access at a time.

On the **agent computer**, open Eco Control when its icon turns amber. Check the
requesting device and folder. Select Codex, Claude Code or Antigravity in any combination.
**Share limits** controls access to subscription statistics. Sending prompts can spend
quota even when this switch is off. Choose a duration and approve or deny the request.
An approval covers the selected agents for that device and folder. It adds no file,
desktop or shell permissions on either computer.

| Duration | Effect |
| --- | --- |
| Once | Held in memory for this authenticated connection, which can carry multiple prompts. A new connection requires approval. |
| 12 hours, 1 day, 1 week | 12, 24 or 168 hours from approval on the agent computer. Reconnecting preserves the original deadline. |
| Always | Saved until you revoke it or remove the device. |

Timed grants stop active agent channels at expiry. Already completed actions and quota
consumed remain in effect. Each side manages its own deadline. If the folder expires first,
the project computer rejects new prompts and the folder listener withdraws tool access.
Quota discovery can continue until the separate agent permission expires. Request again
after expiry or revoke the current approval before changing folders.

With a private `ECO_CONTROL_SOCKET` configured on the listener and in the owner's terminal,
the owner can use the same approval flow from the CLI. Copy the ticket from the
`agents-request` row in the local pending list and choose exactly one response.

```sh
eco control pending
eco control allow-agents "$TICKET" 12h codex,claude,agy usage
```

Duration values are `once`, `12h`, `1d`, `1w` and `always`. Use `no-usage` to withhold
limits. To decline, run `eco control reject-agents "$TICKET"`. To end a one-connection
grant, run `eco control end-agents "$MAC_PUB"` with the requesting device's public key.

### Preauthorize an unattended agent computer

On the agent computer, **Devices → mac → What you allow mac → Let it use them…** lets
you select a duration for all three CLIs and usage reporting. Set **Its folder** to
`mirai` to limit the approval to that name. The default in this dialog is 12 hours.
For specific providers use `eco --host mac --share mirai agents allow --for 1d --no-usage codex claude`.
The CLI's `--for` accepts `12h`, `1d`, `1w` or `always`. Omitting it retains the original
permanent CLI grant. Omitting `--no-usage` enables limits. Each manual grant replaces the
previous policy for this guest. An empty folder or omitted `--share` applies to **all**
its allowed reverse shares. An interactive request always specifies a folder.
`eco access list` shows saved
`agents` records including expired ones. No agent access exists by default.

On the project computer, use **Devices → casa → Check availability** or run the following commands.

```sh
eco --host casa agents
eco --host casa agents --json
eco --host casa usage
```

## T3 Code

After approval choose **Devices → casa → Add to T3 Code**, or run
`eco --host casa --share mirai t3 add`. `--share` is optional when the approval names a folder.
Eco adds one provider per installed agent, for example **Codex · casa**, to
`~/.t3/userdata/settings.json` (or `T3CODE_HOME`). T3 Code picks up the change without a restart.
Open the shared folder as the project in T3 Code.

- Eco changes only the entries it added. Your names, colors and on/off choices survive **Update
  T3 Code**. The previous file is kept as `ECO_HOME/t3-settings.backup.json`.
- A settings file with comments or errors is left unchanged. Use the manual steps below.
- With **Share limits** approved, Eco also adds the usage source. Eco Control serves it while open.
- Choose **Update T3 Code** after moving Eco or approving other agents or another folder.
- **Remove from T3 Code** or `eco --host casa t3 remove` works while casa is off. It does not end
  casa's folder grant or your approval there.

### Add the providers by hand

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
checks the folder, local permission and device identity before sending a prompt and
before approving each tool. A worktree in another directory needs its own named share
and matching command.

The adapter supports ACP v1 over stdio, model selection, text prompts, streamed updates,
permissions, cancellation and session close. The T3 client negotiates v1 from its v2 probe.
It does not forward client MCP servers, load past native conversations or pass image prompts.
Canceling a turn closes the remote worker. A later prompt reconnects with fresh provider
context. No command is automatically replayed after an interruption.

## Subscription limits

Enable **Share limits** at approval. **Add to T3 Code** sets up the source and refreshes it every
five minutes for all added computers while Eco Control is open. Without the tray, run
`eco --host casa usage --serve 9843` in the foreground. Add
`http://127.0.0.1:9843/usage` under **Settings → Providers → Usage providers → Add HTTP
source**. Check **Usage → Limits** after the first refresh. The server stays on loopback,
refreshes once a minute with that command and returns 503 while the first snapshot is pending or unavailable.
Stop the source or quit the tray to stop polling. After revocation, the last local
snapshot may remain visible until the next refresh.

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
- Antigravity is **experimental**. Eco uses a temporary primary agent with only the
  `finish` tool for returning structured decisions, strict permissions and deny rules.
  It checks the startup profile, mode, schema and directory and stops on reported
  native actions. The CLI can advertise its general tool registry even when the
  profile is restricted. This is a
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

On the agent computer use **End agent access** for a one-time connection or **Revoke
agents** for a saved permission. The CLI command `eco --host mac agents revoke` clears
the saved authorization and asks the local control endpoint to end one-time approvals.
For a custom endpoint, set `ECO_CONTROL_SOCKET` in the terminal too. Revoking a saved
grant closes active channels on the next policy check. Changing full access keeps it. Forgetting the
device clears it. Other work open on the same connection continues. Revoke the independent project grant on the project
computer with `eco access revoke "$CASA_PUB" mirai`. Stopping a session cannot undo completed
writes or quota consumption. Before returning to Eco 0.11, remove all `agents` grants with
this build. Earlier versions reject policy files with the new record type.
