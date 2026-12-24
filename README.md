# ECO

ECO lets you and your agents work on a remote machine from a local CLI. The Odin client keeps one
authenticated session open for commands, terminals, native file operations, and TCP or UDP forwarding.
Detached jobs can be reattached after a connection drops.

ECO uses a binary protocol over UDP with Noise authentication and encryption. Builds are documented
for macOS arm64, Linux x64 and arm64, and Windows x64.

## Desktop release

Download the [latest release](https://github.com/mirai-engine/eco/releases/latest) and extract
the archive into a dedicated folder. Open Eco (`Eco.app`, `Eco.exe`, or `eco-tray` on Linux) and keep
the files that came with it together. Use it to pair devices,
manage shared folders and approve requests. See the [tray guide](src/README.md#eco-tray-and-login)
for setup and [Devices](src/README.md#devices) for the difference between viewing and controlling.

- On macOS, move `Eco.app` to **Applications** and open it. macOS warns before the first launch
  because the app is not signed with an Apple developer account. See
  [what macOS asks for and when](src/README.md#eco-on-a-mac). If only one direction uses the LAN,
  check [permissions and active clients](src/relay.md#macos-local-network-access).
  v0.11.0 has loose binaries that need `brew install sdl3 sdl3_ttf ffmpeg`.
- On Windows, extract the whole ZIP and open `Eco.exe`. The `app` folder holds the rest, with the
  CLI at `app\eco.exe`. For sharper and smoother screens, run `app\install-media.ps1` from PowerShell. It
  downloads the matching FFmpeg build, verifies its SHA-256 and installs the four shared libraries
  in `app`. Everything works without this download, with the screen as JPEG. Up to v0.13.0 there is no `Eco.exe`: open
  `eco-tray.exe`.
- On Linux, see the release notes for the shared libraries required by the binaries.

Upgrade both computers together and restart Eco. A saved desktop grant now permits viewing only.
Controlling the screen requires full access.

## Get started

On macOS or Linux, run `./src/build.sh` to build `bin/eco`. On Windows, use the
[Windows build instructions](src/README.md#build-and-run-on-windows). ECO on Windows requires
[Git for Windows](https://git-scm.com/download/win): its Git Bash is the POSIX shell of `--sh`
scripts, so scripts and agent recipes use one shell language on macOS, Linux and Windows.

Follow the [pairing instructions](src/README.md#build-and-pair) to authorize a client. Choose `run`
when starting the server if the client should be able to run tools on that machine. Remote processes
run with the server account's privileges unless a scoped execution grant applies.

To lend a computer without any of its files, `eco invite create --workspace` gives a friend or an agent
[an empty sandboxed folder](src/README.md#sandbox-workspaces), offline unless you add the network.

## Connect across networks

Eco sends session traffic directly between paired computers. Local connections need no
infrastructure. Across IPv4 networks an [optional coordinator](src/relay.md) helps the peers
try UDP hole punching. Add `--map` when configuring it to request a temporary UDP port via
PCP or NAT-PMP. If no direct path works, the connection fails.

## Use ECO from an agent

To keep Codex, Claude Code or Antigravity signed in on a second computer and work in
a local folder from T3 Code, see [remote agents over ACP](src/agents.md) or the
[quick start in Spanish](src/agentes.md). This preview requires the matching build on
both computers and Python 3.9 or newer.

For a paired host, `eco --host mac shell` opens an interactive remote shell. Run
`eco --host mac route` to see the authenticated UDP endpoint and ping time.

For a local tool that lets you choose its shell, set the shell executable to the absolute path
of `eco` and set `ECO_HOST=mac` in that process. Optionally set `ECO_SHARE=project`.
The tool can now invoke the shell with `-c` or `-lc` and a script. Only shell calls made through
that executable run remotely. Direct filesystem and desktop APIs still target the local machine.
See [remote shells](src/README.md#remote-shells) for examples and permission requirements.

An agent can run a persistent terminal with `eco start --tty`, send input with `eco send`,
read its screen with `eco snapshot`, and wait for completion with `eco wait`. Use `eco events`
to stream or resume its output as JSON lines. See [job control](src/README.md#driving-jobs-from-scripts-and-agents).

For clients that support MCP over stdio, launch `eco --host mac tools` to use remote files,
screenshots and input. Launch `eco --host mac --share project tools` for files only.
See [Eco tools](src/tools.md) for setup, scope and limits.

After pairing and setting the client environment, an agent with a local shell tool can call the CLI
directly. This example uses a client built on macOS or Linux and a remote checkout with Git installed.

```sh
./bin/eco ping
./bin/eco run -- git status --short
./bin/eco run --sh -- 'git fetch -q && git status --short | head -n 20'
./bin/eco read README.md
./bin/eco forward 127.0.0.1:8765 127.0.0.1:8765
```

`run -- PROGRAM` starts the program directly, without a shell. `run --sh -- SCRIPT` runs a POSIX
shell script on the server: `/bin/sh` on macOS and Linux, Git Bash on Windows. `forward` reaches a
service that listens only on the remote loopback, such as an editor's local API.

With a [job store](src/README.md#build-and-pair) configured on the server, use `start` and `attach`
for long-running commands. See the [Eco guide](src/README.md) for CLI options, access modes, and
[adapters for third-party agents and tools](src/README.md#adapters-for-agents-and-tools).

For screenshots, input, or live JPEG preview, see [desktop control](src/README.md#desktop-control).
