# ECO over Noise/UDP

ECO runs on the [transport library](transport/README.md) in this repository, which speaks NX-WAN over UDP, as Nexus OS
does: a handshake of one round trip with X25519 and ML-KEM-768 against a public key that is known beforehand, and then
AEGIS-128L. The local CLI
talks to a small daemon over an owner-only Unix socket. The daemon shares one authenticated connection
across independent command, terminal, file and tunnel streams, one for each call. File transfers use
BLAKE3. The protocol is named `eco 5`; a change that breaks the format changes the name. Computers
with different ones do not connect, and find nobody there. Run `eco --version` to see
the binary version and protocol. The build takes `ECO_VERSION` or uses the Git revision.

A computer that refuses another says nothing at all, so that a stranger does not learn that it is there. What does not
connect may be off, on another version, or not allow this device or this folder.

## Build and pair

The verified builds are macOS arm64 and Linux x64. Build with Odin `dev-2026-12` or newer (set `ODIN`
to its path if another one is first in `PATH`), a C toolchain and Git. The
script fetches pinned odin-blake3 sources. On Linux, `pkg-config` and liburing development
headers enable the optional io_uring backend. All cryptography is Odin's; nothing links OpenSSL.

macOS uses poll for small descriptor sets and kqueue as they grow. Linux uses the same small-set
poll path and can use io_uring for larger sets when the kernel permits it. Set
`ECO_IO_URING=1` to exercise the ring even for small sets. With that override the server logs
`eco io_uring ready` after initializing the ring. Set `ECO_IO_URING=0` to use poll only.

The Odin daemon uses Noise, binary framing and pinned keys.

```sh
./src/build.sh
bin/eco keygen server.key  # run on the server machine
bin/eco keygen client.key  # run on the client machine
```

Leave the private files on their respective machines. The server accepts the clients in its
`CLIENTS` trust store, which it reads on every handshake, so a revocation applies to the client's
next session. Pairing fills both sides without copying keys:

```sh
# Server, with native read/write, command execution, PTY and forwarding enabled
mkdir -m 700 "$HOME/.eco-jobs"
ECO_JOBS="$HOME/.eco-jobs" \
  bin/eco serve 192.0.2.10:8443 server.key clients /path/to/repo run

# Client
export ECO_ADDR=192.0.2.10:8443
export ECO_KEY="$PWD/client.key"
bin/eco pair "$ECO_ADDR" laptop
bin/eco ping
```

Both screens show the same verification code, for example `0346-9283`. Pairing runs a
`Noise_XX` handshake in which the client first commits to its static key and a fresh nonce, and
opens the commitment only after the server has sent its own nonce; the server rejects a client
whose opening does not match before it shows a code. The code hashes both ephemeral keys, both
static keys and both nonces, and nothing a sender can choose after seeing the other side's nonce,
such as the names either side shows. A machine in the middle must fix its half of each code before
it learns the nonce that completes it, so it matches the two screens with probability 10⁻⁸ per
attempt. By default the server asks its operator. On
Windows and macOS a dialog in the operator's session shows the client's name, address and code,
with No as the default; on Linux the server's terminal asks `y` or `n`. A request expires after
five minutes. On approval the server adds the client to `CLIENTS` and the client stores the
server key under its address in the `ECO_HOME/servers` trust store (`~/.eco` by default), which
later commands use for that `ECO_ADDR`; `ECO_PEER` pins a key instead.

Any machine that reaches the port can raise a request, so approve only one you expect and whose
code matches. The server handles one request at a time and, after five denied or expired requests
in a row, ignores new ones for ten minutes. A client that does not open its commitment counts as a
denial. The code has 8 digits.

This is for a computer that is paired by its address. With [an invitation code](#devices) the two prove to each other
that they know it, and there are no digits to compare.

### Trust stores

`CLIENTS` and `ECO_HOME/servers` are binary trust stores. Each entry holds a public key, a label, the
time it was added, an optional expiry and a revoked flag; a BLAKE3 digest covers the whole file, and
a store that is malformed, truncated or of another version authorizes nothing. Every change writes
a private temporary file, syncs it and renames it over the store. A key lookup compares every entry
in constant time.

```sh
eco trust add clients CLIENT_PUBLIC laptop        # optional lifetime in seconds after the label
eco trust revoke clients CLIENT_PUBLIC
eco trust list clients                            # key, label, added, expiry, state
```

## Named shares and access

One listener can expose several independent directories. Use a private `ECO_HOME` on the server,
outside all shares. The commands below use the same account and environment as `serve`.
Substitute the client's 64-character public key for each key variable.

```sh
eco share add alpha /srv/projects/alpha
eco share add beta /srv/projects/beta
eco share list
eco access set "$OWNER_KEY" full
eco access set "$GUEST_KEY" guest
eco access screen "$GUEST_KEY" watch                       # or control, or none
eco access grant "$GUEST_KEY" alpha rwxg
eco access grant "$GUEST_KEY" beta r
eco access list "$GUEST_KEY"
eco serve 192.0.2.10:8443 server.key clients /srv/private-root run
```

Pair clients or add them to `clients` with `eco trust add`. Both trust and policy must permit the
operation. A peer with full access can select any share or use the ordinary server root with no selection.
The latter allows unconfined execution in `run` mode. A guest without a selected share can ping,
list grants and use absolute file paths inside saved grants. A paired key missing from an enabled
policy has discovery-only access.
A named selection confines commands even with full access. The listener mode still limits all
operations. An issuer-required listener uses signed grants and rejects named selections.

`eco shares` prints only authorized names and rights, separated by tabs. It never sends directory paths. The name travels in the encrypted handshake.
Native file operations accept absolute paths under the selected root and reject parent traversal,
symlink traversal and Windows reparse points. With no share selected, Eco can match a saved share
for a single absolute file request. This leaves the connection's permissions unchanged. A named
selection or signed grant limits paths to that scope. On Unix, Eco also recognizes a system
alias directly under `/` such as macOS `/tmp` for `/private/tmp` before the share. Links inside
the share remain blocked. Use the physical path on the server or a
relative path such as `eco --share alpha stat file.txt`. Working directories remain relative.
A share name or host alias uses 1–64 ASCII letters, digits, dots, underscores or hyphens. A single
dot, consecutive dots and an initial double hyphen are reserved.

| Right | Effect |
| --- | --- |
| `r` | Read files, metadata and directory listings |
| `w` | Replace files and enable writes by scoped commands |
| `x` | Run commands, terminals and jobs, including reading the project as a process |
| `t` | Forward connections from the server account, independent of the command sandbox |
| `g` | Allow GPU interfaces for scoped execution with `x` |
| `n` | Let scoped execution with `x` [connect to other computers](#network-of-scoped-commands). Off unless you add it |

The screen is a permission of the device, separate from its folders. `watch` permits monitor information,
captures and video. `control` adds the mouse, the keyboard and the clipboard, and gives no terminal and no
files. Full access includes all of it. `eco access list` shows a row per peer with `full` or `guest` and the
screen permission, and a row per folder. See [Desktop control](#desktop-control).

No default, preset or role includes `n`. Forwarding extends beyond the folder. Keep server keys, policy,
job storage and control sockets outside writable shares. Use separate, non-overlapping project
trees. A command can print its working directory. Discovery hides paths, execution does not.

```sh
eco access list
eco access revoke "$GUEST_KEY" beta
eco share remove beta
```

A grant replaces the existing rights for that key and share, and lasts until you change it. `access set KEY
full` and `guest` keep the folder grants and the screen permission, so turning full access off returns to
them. `access screen KEY` with `none` or `watch` also turns full access off. Removing a share clears its grants. The server checks changes on new operations and periodically revalidates
active sessions and jobs. Revocation terminates affected sessions. Reconnect after a
change. Jobs are separated by client and scope.

`ECO_HOME/policy.conf` starts with `eco-policy-v2` and contains tab-separated share, workspace, peer, agents
and grant records. The CLI locks updates and
atomically replaces the file. With no policy file, ordinary trust-store access applies. Creating
the first policy enables explicit access for all peers. Set `ECO_POLICY` to a dedicated file to
require it at startup. An invalid policy, or removal of a policy already loaded by a running
server, fails closed.

### Sandbox workspaces

A workspace is an empty folder that Eco makes for one guest, to work on this computer without any of its
files. An [invite](#invite-a-friend) makes it at the moment it is used:

```sh
eco invite create --workspace --name ana                   # rwx: read, write and run, offline
eco invite create --workspace rwxng                        # with network and GPU
eco share list                                             # its name is workspace-INVITE_ID
eco share remove workspace-INVITE_ID                       # ends the access and deletes the files
```

It is `ECO_HOME/workspaces/NAME`, private to your account, and works as any other share: the same grants,
`eco access` commands and [sandbox](#scoped-execution-and-gpu-access). That sandbox opens this folder and
nothing else of `ECO_HOME`. A workspace never has `t`, screen or an unconfined command. The other computer saves
it as the folder of that host, so `eco --host NAME run …` works there at once.

Revoking the access stops what runs there and keeps the files, so you can still take the
result or give access again. Only removing the workspace deletes them, without following links. If something
cannot be deleted, such as folders more than 100 levels deep, the command says so with the path, and the
access has ended anyway. There is no disk quota.

### Requesting a named share

The owner adds a folder and chooses the permissions applied on approval. The tray asks the
owner to choose once or always.
**Allow once** applies to the requesting authenticated connection only. The local client
daemon can reuse the connection between commands and exits after two idle minutes. Reconnecting
requires approval again. Persistent jobs and separate TCP transfers require a saved
grant. Use the foreground terminal and regular UDP transfers for a session-only approval.
The CLI default is read access. The preset is a column of the share record and does not change
existing grants. The listener's access mode still limits operations.

```sh
eco share add mirai /srv/projects/mirai
eco share preset mirai rw
```

Pair as a guest and ask for a name provided by the owner. On the requesting machine run

```sh
eco --host studio request mirai
eco --host studio --share mirai list .
```

The request waits on the authenticated connection for up to five minutes. Canceling or
disconnecting drops the outstanding request when the server observes the cancellation or
stream timeout. A newer request of the same device replaces its pending one. Among devices, the owner
sees the oldest one first. The tray and local control endpoint can approve or deny it. The server checks the
ticket, folder, preset and guest identity at approval. A missing share cannot be approved.
Use a separate paired key per agent if they must have independent grants. A host alias, a
display label and a selected model do not identify separate security principals.

### Scoped execution and GPU access

Scoped processes receive a minimal environment, and what they start ends with the command. Use a
[job](#driving-jobs-from-scripts-and-agents) for work that goes on. Linux uses Landlock ABI 3 or newer for file access
and seccomp to deny new network sockets. With `g`, available DRM and NVIDIA device nodes and
driver metadata are added to the allowlist. This requires host device permissions. On macOS,
`sandbox-exec` receives the share path as a Seatbelt parameter. The system loader can read
the root directory itself, the system shell selector and the metadata of the directories above the share. This
does not grant recursive access to the filesystem. The GPU option enables IOKit
and selected Metal services. These interfaces expose more of the host driver stack.

Windows creates a fresh [AppContainer](https://learn.microsoft.com/windows/win32/secauthz/appcontainer-isolation)
for each scoped command. It grants that SID an inheritable share ACL and requests no owner-profile
capabilities, and no network ones without `n`. The server needs permission to update the directory ACL. Normal
cleanup removes the grant and profile. Without `g`, the process also requests the
[Win32k system call restriction](https://learn.microsoft.com/windows/win32/api/processthreadsapi/nf-processthreadsapi-updateprocthreadattribute).
This can exclude GUI programs. It is not a hardware GPU isolation guarantee. With `g`, Windows
can use normal AppContainer graphics access. Scoped job trees cannot request breakaway.
A sandbox setup failure rejects execution. None of these options reserves GPU time or memory.

### Network of scoped commands

Scoped commands have no network. `n` lets them connect out, with DNS and the public certificates that HTTPS and
`git clone` need. The files stay as closed as before, and accepting connections stays denied.

```sh
eco share preset alpha rwxn
eco access grant "$GUEST_KEY" alpha rwxn
```

| | With `n` a command reaches | It does not reach |
| --- | --- | --- |
| macOS | Internet and your local network, over IPv4 | Any address of this computer, IPv6, Unix sockets |
| Linux | Internet, your local network and **the services of this computer**, such as a database on `127.0.0.1` | Unix sockets, such as D-Bus or Docker |
| Windows | Internet | This computer, and your local network when Windows has it as a private one |

Whoever has it connects **from your address**: what they do there looks like you, they can send out all that the
folder holds, and on macOS and Linux they can open your router and the devices of your network or VPN. Give it only to
who you would let into your network. Seatbelt has no rule for a range of addresses, and Landlock and
seccomp none for an address, so Eco cannot narrow it there.

## Host aliases and selection

`eco pair ADDRESS NAME` also saves NAME as a host alias on success. Add or update aliases
directly with a numeric endpoint, an optional private key path and an optional default share.

```sh
eco host add lab 192.0.2.10:8443 "$HOME/client.key"
eco host add build 192.0.2.10:8443 "$HOME/client.key" alpha
eco host list
eco --host lab shares
eval "$(eco use lab/alpha)"
eco status
eco --share beta list .
eco --host build whoami
eval "$(eco use --clear)"
eco use --default lab/alpha
eco use --default --clear
eco host remove build
```

`ECO_HOME/hosts.conf` stores one tab-separated row per alias with name, address, absolute key
path and share. Empty trailing fields are significant. A blank key uses `ECO_KEY`. The paired
server pin still comes from the address in `servers` or an explicit `ECO_PEER`.
`eco use` prints quoted POSIX shell exports. Its `--clear` form unsets those five variables in
the current shell when evaluated. The `--default` forms write or remove `ECO_HOME/current`
without modifying the calling shell. Use them on systems without a POSIX shell.

An explicit `--host` selects that alias and its own default share. `--share` overrides the share
for one invocation. Otherwise the shell selection wins over the saved default. A direct
`ECO_ADDR` or `ECO_SOCKET` also bypasses the saved default. Named and scoped clients derive
separate local endpoints for different targets, identities, pins and grants. `eco status` and
`eco whoami` show this local selection, socket and public keys without connecting.

### Finding a paired computer on the LAN

`eco --host studio route` sends an authenticated ping. The tab-separated response gives the
transport, current endpoint and elapsed microseconds for the ping, including retries. Initial
connection setup is excluded. `whoami` continues to report the configured address.

For a named private IPv4 target, Eco tries the saved endpoint first. If it stays silent, Eco
sends the encrypted handshake to the limited broadcast address on the same UDP port
after about 400 ms while there is no answer. A computer that answers from a private address with that port is asked
directly, and only one that proves the pinned server key can establish the session. The client daemon remembers the working endpoint in
memory. The alias, saved pin and permissions stay unchanged. LAN observers can see the presence,
timing and size of these datagrams.

An established connection that gets no answer sends its datagrams to the broadcast address too, and
follows the other computer to the address that proves itself there. A server that restarted
does not say so: when a call brings nothing for three seconds Eco tries a second connection beside it, and changes to it
if it answers. A ping or stat that was waiting is asked once more there. Eco never starts a command again
to recover a connection. Use detached jobs for work that must survive a lost session.

This requires a broadcast-capable LAN and a server listening on the unchanged port on all
IPv4 interfaces. Network isolation, firewalls and interface selection can prevent discovery.
Set `ECO_LAN=0` to disable it. Pairing by IP, explicit numeric targets without aliases, IPv6 and
`ping-early` use the configured address directly.

### Across networks

Eco uses a [coordinator](relay.md) at `mirai.net.ar` to introduce computers over IPv4
when they pair or change networks. It sees public keys, addresses, temporary pairing codes
and traffic timing. Session contents are encrypted end to end. `eco relay off` disables it,
and `eco relay set` uses [one of your own](relay.md#your-own-coordinator). Use `eco relay status` to see which one there is
and `eco --host studio route` to check the actual connection. If direct UDP fails, the coordinator
passes on commands, terminals, jobs and small files, sealed end to end and slowly, until a direct path
is found. It refuses the screen, files over 256 KiB and tunnels.

### Remote shells

```sh
eco --host studio shell
eco --host studio --share project shell -c 'pwd && git status --short'
ECO_HOST=studio ECO_SHARE=project eco -c 'printf "%s\n" "$1"' task 'first argument'
```

The interactive form uses a PTY. Within it, commands, pipelines and directory changes run
on the server until you exit. Each `-c` invocation starts a new shell in the server root or
selected folder. Arguments after the script supply `$0` (default `sh`), then `$1` and so on.
Use `-lc` to request a login shell. Interactive, login and explicit argument forms require
`sh` on the server's PATH. Shell access requires server run mode and permission to execute.

A runner can use the Eco binary itself as its shell executable. Give the runner a per-process
`ECO_HOST` and optionally `ECO_SHARE`. Bare `-c` and `-lc` require `ECO_HOST` or an explicit
`--host`, even with a saved default. The script travels with its arguments, piped input,
stdout, stderr and exit status. Executables launched directly by the runner and its built-in
file or screen tools are unaffected. No provider SDK, external service or global shell change
is required for this interface.

## Eco tray and login

Build the CLI and tray together and keep them in the same directory. Linux and macOS use the
SDL 3.4+ and SDL3_ttf development packages (`sdl3` and `sdl3-ttf` in pkg-config). Linux additionally
needs GIO and libdbusmenu-glib (`gio-2.0`, `dbusmenu-glib-0.4`). The tray uses a system font.
Set `ECO_TRAY_FONT` to a readable font file to override it.

SDL 3.4 loads the embedded PNG artwork on all platforms. To export it after editing the SVG,
run these commands from `src/tray` with librsvg installed.

```sh
rsvg-convert -z 2 eco.svg -o eco.png
rsvg-convert --export-id=stag -w 26 --page-width 32 --page-height 32 \
    --top 4 --left 3 eco.svg -o stag.png
```

```sh
./src/build.sh
./src/build.sh tray
bin/eco-tray                  # open Eco Control
bin/eco autostart enable      # launch the tray hidden at the next graphical login
bin/eco autostart status      # enabled or disabled
bin/eco autostart disable
```

Build `./src/build.sh desktop` to host desktop access and `./src/build.sh viewer` to display a
remote desktop. Each is optional. On Windows, use the x64 developer shell and run
`./src/build-windows.ps1` then `./src/build-windows.ps1 -Tray` with SDL3.lib and SDL3_ttf.lib
on the library path. Put their DLLs and runtime dependencies beside the executables.
For LLVM-MinGW, put both import libraries in `$SDL3_ROOT/lib` and run
`./src/build-windows-cross.sh "$LLVM_MINGW_BIN" tray`.

On macOS, use the [local app installer](#local-macos-installation) to keep the CLI, tray and
desktop components together. The login agent associates its network requests with Eco.

**Open at login**, in **Settings**, manages only the current user's registration. It uses
`$XDG_CONFIG_HOME/autostart/eco-tray.desktop` (default `~/.config/autostart` on Linux),
`~/Library/LaunchAgents/com.eco.tray.plist` on macOS and the `EcoTray` value under
`HKCU\Software\Microsoft\Windows\CurrentVersion\Run` on Windows. Status checks the saved
command for this installation. Re-enable after moving the binaries. The login session supplies
the environment, so set any custom `ECO_HOME` there as well.

On Plasma 6, the tray exports `org.kde.StatusNotifierItem` on the session bus and registers
with `org.kde.StatusNotifierWatcher` whenever it appears. Primary activation toggles the
window. The desktop reads the context menu from `/Menu`. Windows and macOS use SDL's native
tray menus. **Open the screen of** lists the computers that you can reach. Gray means stopped, green means running and
amber means a device is waiting for approval. Esc leaves the current field or detail view,
then hides the window. Closing the window also hides it. Use Ctrl+Q or the tray menu to quit.
Launching the tray again for the same Eco home brings it back. Quit stops the managed
server and helper. It leaves an external server, independent viewers, terminals and
persistent remote jobs running.

### Eco on a Mac

Move `Eco.app` to **Applications** and open it. It has a Dock icon while its window is open and
a menu bar icon until you choose **Quit**. Quit stops everything Eco started and nothing opens
it again. **Open at login** is off by default. It uses a normal login item called Eco, which
you can also turn off in **System Settings → General → Login Items**. Opening the app replaces
the agent file that earlier versions used and keeps your choice.

| macOS asks for | When | Needed for |
| --- | --- | --- |
| Local Network | You allow connections or connect to a computer on your network | Reaching your other computers |
| Screen Recording | You press **Screen Recording** in Eco after letting a device watch or control this screen | That device seeing this screen |
| Accessibility | You press **Accessibility** in Eco after letting a device control this screen | That device using the mouse and keyboard |
| Desktop, Documents and similar folders | A device or agent first opens a file there | Only folders you share or full access |

Controlling another computer and using its agents need neither Screen Recording nor
Accessibility on this Mac. The part of Eco that can read the screen runs only while a device has
that permission. These builds are not signed with an Apple developer account. macOS warns before
the first launch and can ask for permissions again after an update.

### Local macOS installation

Build the CLI, tray, desktop helper and viewer on Apple Silicon. Run `./src/build.sh app` to
assemble `bin/Eco.app` with private copies of its linked Homebrew libraries. The build uses
local ad hoc signatures by default and requires no Apple developer account. Use the following
commands only with a build you made and trust. A local signature does not identify a publisher.

```sh
python3 -B src/install-macos.py --local --check bin/Eco.app
# Quit Eco from the tray and stop any separately managed listener before installing.
python3 -B src/install-macos.py --local bin/Eco.app
open "$HOME/Applications/Eco.app"
```

The installer uses `~/Applications/Eco.app` and `~/.local/bin/eco`. It preserves the login
setting, hosts, keys, grants and folders. The check can run while Eco is active. A migration
from the loose binaries or a changed local signature stops before replacement. To accept the
possibility of new permission prompts, add `--accept-new-build` to the install command.
The installer records the previous CLI target and login entry under `~/.local/state/eco`,
and archives the previous bundle there when replacing it. It restores the old installation
if activation fails. Quit and install from a local terminal on the Mac, outside the running
Eco connection. If a login entry was already loaded, the new entry takes effect at next login.

Check `eco --host NAME route` from both computers after launching. See
[Local Network access](relay.md#macos-local-network-access) for permission troubleshooting.
Run `python3 -B src/macos_app_test.py` after building to test without replacing your own app.
`src/macos_ui_test.py` opens the app briefly in a disposable home. `src/macos_login_test.py`
changes the account's login items and runs only in CI.
For distribution builds, `ECO_CODESIGN_IDENTITY` selects a Developer ID Application identity.
Set `ECO_VERSION` to a three-part version and `ECO_BUILD` to a positive integer. Distribution
and notarization are separate from the local install workflow.

### Server and permissions

The first launch writes `ECO_HOME/tray.conf` with one `key=value` per line. Changes are
atomically replaced. Restart the tray after editing this file directly.

| Setting | Default and behavior |
| --- | --- |
| `listen_addr` | `0.0.0.0:8443` on all IPv4 interfaces. Use `127.0.0.1:8443` for local tests. |
| `root_path` | Absolute home directory. Choose a narrower root before enabling access. |
| `terminal_command` | An installed Linux terminal such as `konsole -e`, `Terminal.app` on macOS or `wt.exe` on Windows. Quote an executable path containing spaces with double quotes. Extra flags are space-separated. |

**Settings** (gear icon) holds these under **Advanced**, with the coordinator. Eco accepts connections whenever it runs.
What a device can do depends only on its own permissions: Eco Control always serves in `run` mode, and the
mode stays as an argument of `eco serve`. The tray starts
the desktop helper only while a device may watch or control the screen. On Linux the helper opens its capture backend on first use.
Devices with full access can execute commands as your account. Keep credentials, policy,
and jobs outside the directories you share. The tray uses a private `ECO_HOME` (0700 on Unix),
`server.key`, `clients`, `policy.conf` and `control` there. It creates a missing default server
identity and empty policy on first start. An explicit `ECO_POLICY` must exist. Set
`ECO_CONTROL_SOCKET` to override the endpoint. On Windows, the default pipe is the per-user
Eco pipe with `-control` appended. An external server can be monitored using that endpoint.
One server owns `ECO_HOME/server.lock` for its lifetime, across all listen addresses.
Use a separate temporary `ECO_HOME` for isolated test servers.
To manage its peers and jobs use the same trust store, policy and jobs directory.

When one of its files is damaged, Eco says which one and what starting over means. **Start over** renames
the old file to `NAME.old-TIME` and goes on. After a clean policy the paired devices stay, without access.

### What a device may do

The list shows each computer, green while it is connected, with two columns. **They can use here** is what it may do on this
computer: screen, folders, AI accounts or full access. **You can use there** is what it lets you do. Amber means only once.
While the other computer is away its last answer stays. An empty cell means nothing, or no answer yet.

Below are the commands of other devices that still run here, in all peer and share namespaces under `ECO_JOBS` (default `ECO_HOME/jobs`). **Stop** requests cancellation using the same marker
as `eco kill`. Open a device to change what it may do:

| | |
| --- | --- |
| Screen | **None**, **Watch** or **Control**. It applies at once, also to a session that is open. |
| Folders | **Add folder** offers the folders already shared and any other of this computer. Each one is **Read**, **Edit** or **Run**, and each level includes the ones before it. A folder that got `rx` from the command line shows a gap in **Edit**. **Network** appears with **Run**. Turn it on to let those programs [connect to other computers](#network-of-scoped-commands). |
| Use my AI accounts | Codex, Claude Code and Antigravity, on any folder of that device. It also sees their usage limits. |
| Full access: screen, files and terminal | Everything that your user can do. The rows of the screen and the folders go away, and come back with their values when you turn it off. |

An amber **Once** marks what ends with the connection. Changing the level of such a folder saves it. The cross next to a
folder takes it away from this device. In the menu of **Add folder**, the cross stops sharing a folder that no device has.
For a [folder made by an invite](#sandbox-workspaces) both ask before deleting its files. **Cancel** takes the place of the
button that asked, and no answer counts for the first 0.7 seconds, so a double click deletes nothing. GPU, tunnels and rights that
the three levels do not cover are set with `eco access grant` and stay until you choose another level.

### Requests

A request opens a small window over the others, at the top right of the screen where the mouse is. It never takes the
keyboard, and its buttons ignore clicks for the first 0.7 seconds, so neither what you were typing nor a click meant for
something else answers it. The name is the one that you gave the device. Choose **Allow once**, **Always allow** or **Deny**.
When a device asks for a folder that you do not share, **Choose folder** picks one. A computer that has the code you
made needs one press of **Pair**. One that pairs by address shows eight digits: compare them with those on its screen.
Each decision includes the handshake ticket.

### Who is using the screen

While somebody watches or controls this screen, a pill at the top shows an eye or a pointer, their name and a pencil. The
pencil opens the page of that device, where **None**, **Watch** and **Control** act on the session at once. There is one
pill for each person. A single picture, click or key shows it for three seconds. It stays on every desktop and over
full-screen apps, and you can drag it. If Eco cannot show it, nobody without full access gets the screen.

On Linux the pill needs X11 or Xwayland to stay on top. Under Wayland Eco cannot tell a remote click from yours, so while a
device without full access controls the screen, Eco refuses to give anybody more access. **Watch** and **None** still work.

### What you may do on another computer

The same page has a second card, with what the other computer lets you do. What you do not have can be asked for there, and
the cross takes the question back. **Said no** or **No answer** appears in the row that you asked. **Copy command** copies a
command for a terminal: `eco --host casa --share Photos list .` for a folder, and `eco --host casa agents` for the AI
accounts when T3 Code is not on this computer. **Ask** for the AI accounts first asks for the folder of yours that its
agents can read, and gives it to that computer as **Read**. Choose **Edit** or **Run** in the card above if they need it.

### Invite a friend

An invite pairs one computer while nobody is at this one. Neither side uses a terminal.

1. **Here**, choose **Invite**. Pick **My AI accounts**, **A new empty folder**,
   **One of my folders** or **Full access**, and until when the code can be used. **Create
   and copy** puts one long code, `eco-invite-1:…`, on the clipboard. Send it in a private chat.
2. **On the other computer**, choose **Pair → Paste → Pair**.
   After an invite for the accounts, **Add to T3 Code** is the only step left. Without T3 Code there, **Copy command** takes its place.

This computer has to be on, with Eco accepting connections. If it uses a [coordinator](relay.md) of its own, the
code brings its address and the other computer saves it. One that has paired computers already, or a
coordinator of its own, is asked before changing. With the coordinator off the code works on the same network only.

| | |
| --- | --- |
| Uses | One computer, once. That computer can repeat it for a minute, in case the answer got lost, and gets nothing more. |
| Withdraw | **Revoke**, on the first page, until it is used. Later, the device, as any other. |
| Gives | What you chose, from the moment it is used. The other computer can connect here and not the other way around. |
| My AI accounts | On any folder of the other computer, with the agents you picked. It also sees their usage limits. No access to files, screen or commands here. |
| A new empty folder | Read, write and run in [a folder](#sandbox-workspaces) that Eco makes, without your files. **Network** is off until you turn it on. |
| One of my folders | Read, edit, or also run, on one shared folder. With run, the network as above. |
| Full access | As **Full access** for a device, after a second click. |

Whoever has the code can use it, so treat it as a password. Eco keeps only a BLAKE3 digest of its
128-bit secret in `ECO_HOME/invites.conf`, next to what it gives and until when. The secret goes
inside the encrypted handshake, which also proves the keys of both computers. A wrong, used, expired or
withdrawn code gets no answer, and an address that keeps trying has to wait.
A device that was removed gets none of its old permissions back with an invite.

```sh
eco invite create --agents claude,codex --expires 24h --name ana   # prints the code
eco invite create --workspace rwxn                                          # without rights: rwx, offline
eco invite create --share docs rw
eco invite create --full
eco invite list                       # ID, seconds left, name and what it gives
eco invite revoke ID
eco invite join                       # reads the code from stdin; --replace-coordinator to change it
```

The secret in an argument of `eco invite join CODE` is visible to the other programs of that user.

### Devices

On the first computer, choose **Pair → Create code**. On the second, open **Pair**,
type the eight characters from the first computer, in any case and with or without spaces and hyphens, and select
**Pair**. Then select **Pair** on the first computer. There is nothing to compare: the request that it shows
comes from who has the code. A code is single use and expires in five minutes including approval.

The same code works on the same network, which is tried first, and over the internet. The search goes to
255.255.255.255 and to the broadcast address of each IPv4 network of this computer, on the listener port and on 47000,
where Nexus OS listens.

The two run CPace (draft-irtf-cfrg-cpace, X25519 with Elligator2 and BLAKE3) with the code, and its key goes into the
Noise XX handshake that pairs them. Who hears it all learns nothing to try codes on later. Each guess takes
an exchange with the computer that made the code, which has one every two seconds, so in five minutes somebody without
it gets 150 of a million million right by chance. `src/pace_test.odin` has the vectors of Nexus OS.

The CLI equivalents use the running managed listeners and their server identities.
Run `eco invite` for a code. Use `eco join` on
the other computer and enter the code at the prompt. `eco join NAME LAN_PORT` overrides
the default name and destination port. Approve the matching request in Eco Control.
Use `eco invite cancel` to withdraw the invitation. `ECO_LAN=0` disables LAN discovery.

To pair by address, enter a reachable numeric IP:port in place of the code, and a name. Compare the eight digits on both screens and choose **Pair**. Each PC uses its server identity
in both directions and saves the new peer as a guest. The return address uses the observed
IP and advertised listening port. Both addresses must be reachable for direct access.

A computer that is paired both ways is one device. Its page has two parts: what it may do here, and what you may do there.
**Remove device** takes both away.

**Ask to watch** and **Ask to control** request the screen, and **Ask for a folder** one folder by its name there. The
owner decides. A new request replaces the one that waits, and its cross takes it back. When the owner accepts, the screen opens. Folder permissions never grant screen access.

- **Watch screen** permits monitor information, screenshots and live video. The viewer ignores
  keyboard and mouse input, even when you already have full access.
- **Control screen** adds the mouse, the keyboard and the clipboard. It opens no terminal and no files.
  The operating system can require additional consent.

**Allow once** lasts for the authenticated connection. A screen allowed once ends five seconds after its
viewer closes, if it showed at least one frame, so a viewer that failed to open can try again.
**Always allow** stores the decision for this device key.

A device without full access uses the screen only while Eco Control is open on the computer that shows it,
since that is where its owner sees who is connected. Without it the call fails, or a live session ends, with
`Eco is not open on that computer`.

For the CLI, request the intended permission first. The `--pc` selector uses the device link
without changing the saved folder or granting additional permissions.

```sh
eco --host studio request --watch && eco --host studio --pc desktop view
eco --host studio request --control && eco --host studio --pc desktop control
eco access screen "$GUEST_KEY" control
eco access screen "$GUEST_KEY" none
```

**Watch** and **Control** open the screen, **Terminal** a shell in a folder with **Run**, and **Open** one with
full access. `eco --host NAME --pc permissions` prints everything the owner allows. `eco use --default`,
`eco host scope NAME SHARE` and `eco use NAME/SHARE` choose where commands go. Use Ctrl+] to detach from a terminal
and `eco --host NAME attach ID` to resume.

Run `./src/build.sh test` for the Odin tests. On Linux, `python3 -B src/tray_test.py` needs
Xvfb, XTest, dbus-daemon, Python GObject bindings and the built CLI, tray and helper. It uses
a private session bus and temporary home, exercises the SDL window with real input and checks
process ownership on Quit.

## Owner control endpoint

Set `ECO_CONTROL_SOCKET` for both `serve` and the local operator CLI. Use an absolute socket
path in an owner-only directory on Unix or a private `\\.\pipe\eco-control` on Windows.
The endpoint is optional and local. Enabling it replaces terminal and dialog approval.

```sh
export ECO_CONTROL_SOCKET="$HOME/.eco/control"
eco control status
eco control sessions
eco control pending
eco control approve 0346-9283 guest
eco control deny 8123-4567
eco control allow-share TICKET once
eco control end-once CLIENT_PUB [SHARE]
eco control allow-share TICKET always
eco control reject-share TICKET
eco control screen CLIENT_PUB watch
eco control reload
```

Compare the eight digits on both machines before approval. The server accepts the displayed
code with or without the hyphen, only for the current unexpired pending request. One that came with an invitation code
has `known` in place of the digits, and is answered with `known@TICKET`. Choose `guest`
for explicit grants or `full` for full access under the server mode. A denial, timeout or
completed decision invalidates that request. Reload validates policy and schedules immediate
session revalidation.

For local UI clients, send one frame per connection. A two-byte little-endian length counts the
opcode byte 23 followed by the command and tab-separated arguments, without a newline. The reply
has a two-byte length and UTF-8 text without an opcode. Mutations return `ok` or an `error` row.
Status includes the running mode and a row per active session with key, share, rights, expiry
and remote endpoint. A pending row contains `pending`, the digits or `known`, peer key, label, address and a
handshake ticket. A `screen` row is a live session of the screen, with peer key, device label, `watch` or
`control`, and `once` or `always`. UI clients should send `approve CODE@TICKET guest` or `deny CODE@TICKET` using
the ticket captured when displaying the request. This protects delayed actions even if another
request draws the same eight digits. The filtered queries return `none` when empty. An incomplete
request times out after two seconds.

A share request row contains `request`, ticket, peer key, device label, share name, rights,
and local directory. The name is `--watch`, `--control` or `--pc` for the screen and full access. Use the
displayed ticket with `allow-share TICKET once|always` or `reject-share TICKET`.
These decisions are separate from device pairing. `end-once` ends what a device has only once. With a share name it ends that
one, and an empty name ends the screen or full access.

`screen CLIENT_PUB none|watch|control` changes the permission of a device and the sessions it has now,
without closing its connection. A session allowed once changes only for that connection. `none` and `watch`
also turn full access off. `eco access screen` saves the same choice and drops the connection.

`marker` says that this program is showing who uses the screen. Send it at least every second. After three
seconds without it the server refuses the screen to devices without full access and ends their sessions.

## Client daemon and local queries

The client starts its daemon on demand and exits it after two minutes without local calls.
Alternatively, run `eco client SOCKET UDP KEY PEER` in the foreground. Use a separate
`ECO_SOCKET` in an owner-only directory for each distinct server, identity or capability.
An existing daemon keeps its original settings until it exits.

For reusable local queries, connect directly to that Unix socket. Each frame starts with a
two-byte little-endian length followed by an opcode byte and its body. Send opcode 23 with
an empty body to start a reusable session and wait for opcode 39. Send ping (1, empty body)
or stat (2, path bytes) serially. A stat response carries metadata (35, type byte
and two little-endian uint64 values for size and mtime in nanoseconds). Both operations end
with 37 and a zero 32-bit status, or 38 and an error message.

## Operations

```sh
eco stat path
eco list .
eco watch path
eco hash path
eco read path
eco put ./local.bin target.bin
eco get target.bin ./verified.bin
eco run --cwd subdir -- git status --short
eco run --stdin -- /usr/bin/cat
eco run --sh --cwd subdir -- 'make -j8 && printf "%s\n" "$1"' done
eco tty -- /bin/sh
eco forward 127.0.0.1:8765 127.0.0.1:8765
eco forward-udp 127.0.0.1:5354 127.0.0.1:5353

job=$(eco start -- /usr/bin/make)
eco jobs
eco attach "$job"
eco attach "$job" 128 0  # resume at these stdout and stderr byte offsets
eco kill "$job"

shell=$(eco start --tty --rows 40 --cols 120 -- /bin/bash)
eco attach "$shell"      # interactive from a terminal; Ctrl-] detaches
eco snapshot "$shell"    # the current screen as plain text
```

`run`, `tty` and `start` accept command arguments and a working directory totaling up to
128 KiB of encoded request data. The remote operating system can impose a smaller limit.
`run` automatically forwards piped or redirected stdin; pass `--stdin` to force forwarding or
`--no-stdin` to close remote stdin immediately. `run`, `tty` and `start` start the program
directly, without a shell. With `--sh`, the first word after `--` is a script for the server's
POSIX shell and the rest are its positional parameters `$1`, `$2`...; `$0` is `sh`. The shell is
`/bin/sh` on macOS and Linux and Git Bash on Windows, and it reads no profile.
A command's timeout includes draining its output. A responsive stream stays open even while a command produces no output.
Windows exit codes above 255 are printed in hexadecimal. On macOS and Linux
the CLI returns 125 for those codes because the local process status has only eight bits.

File paths can be absolute or relative to the server root or the granted subdirectory. Native operations walk
directory descriptors and reject symlink traversal. Uploads are verified before atomic replacement.
Downloads verify their whole BLAKE3 digest before replacing the local destination. `watch` samples
metadata every 250 ms and detects changes visible at the sampling boundary.

The remote target of a forward is a numeric IP and port as seen by the server. TCP forwarding
bridges two TCP connections over a stream and preserves half-close. UDP forwarding preserves
datagram boundaries over a stream, with a bounded queue per sender.

`start --id HEX` accepts a 32-character idempotency key. A detached worker owns the process and
spools stdout, stderr and the exit status to disk. `attach` works across server and client daemon
restarts. A worker that exits without publishing a result leaves an indeterminate job and the server
does not rerun it. When `serve ... run` starts without `ECO_JOBS` set, Eco uses a private
`ECO_HOME/jobs` directory automatically; set `ECO_JOBS=` (empty) to disable background jobs.
Jobs retain at most 64 MiB per output stream and remain on disk until the operator removes them.
A machine reboot can terminate the workers themselves.

Use `jobs --status` for tab-separated IDs and states. `pending` means the request is saved but
unclaimed, `running` means the worker holds its lock, and `completed` includes the exit code in
the third column. `unknown` means a claim exists without a verifiable worker or exit status.
Plain `jobs` still prints one ID per line.

On connection loss the CLI retries a persistent start once with the same ID, resumes a plain
attach or events stream from both byte offsets, and can repeat a wait or an untouched listing.
It never replays interactive input. For recovery after the CLI itself exits, choose the ID before
launch and resubmit the same arguments with that ID on the same host and share.

### Driving jobs from scripts and agents

```sh
job=$(eco start --tty --sh -- 'read -r line && printf "received %s\n" "$line"')
eco send "$job" hello --enter
eco wait "$job"
eco events "$job"
```

`send ID TEXT [--enter]` writes to a running terminal without attaching or changing its size.
It sends 1–1,119 bytes including the optional carriage return. A successful response means
the terminal accepted the bytes. The application may still be processing them. Check
`snapshot` after a lost response before deciding whether to repeat input.

`wait ID` waits for a terminal or plain job and returns its exit status without downloading
the output. Interrupting the wait leaves the job running.

`events ID [STDOUT_OFFSET STDERR_OFFSET]` follows the same persistent output as a plain
`attach` and returns the job's exit status. Each JSON line is a stdout or stderr chunk with
its initial byte offset and Base64 payload, or the final exit event. To resume, add each
decoded length to its offset and pass the next offsets for both streams. The streams have
independent offsets and no guaranteed ordering relative to each other.

```jsonl
{"event":"stdout","offset":0,"base64":"b2sK"}
{"event":"exit","code":0}
```

### Terminal jobs

`start --tty` runs the job's program on a pseudo-terminal that its worker keeps: a PTY on macOS
and Linux, ConPTY on Windows. `--rows` and `--cols` set its size, at most 500 by 1000; each
defaults to the local terminal or to 24 by 80. The default timeout of a terminal job is 24 hours
instead of one hour. The worker spools the raw terminal output to the job's stdout, feeds it to a
screen model and serves a control endpoint in the job directory: a Unix socket on macOS and Linux
and a private named pipe on Windows. The server relays attaches and snapshots to that endpoint, so
they work across restarts of the server and of the client daemon.

`attach ID` without offsets is interactive when its stdin and stdout are terminals and the job has
a terminal. The local terminal enters raw mode, the job's terminal takes the local size and the
attach repaints the current screen as plain text, without colors, before it streams live output.
Keystrokes and resizes are forwarded. `Ctrl-]` or the end of local input detaches, and so does a
lost connection; none of them stop the job. When the program exits, the attach exits with its
status. Several attaches may share a job; the last resize wins. An attach that cannot keep up skips
ahead to a repaint of the screen instead of slowing the program down. With offsets, or without a
local terminal, `attach` replays the raw output as it does for other jobs.

`snapshot ID` prints one line of metadata and then every row of the screen as plain UTF-8 with
trailing blanks removed and no escape sequences:

```text
rows=24 cols=80 cursor=5,0 cursor_visible=yes screen=main state=running
```

`cursor` is the zero-based row and column, which match the line index below the header. `screen`
is `alternate` while a full-screen program uses the alternate buffer, and `state` is `running` or
`exited code=N`. After the job ends, the worker publishes its final screen with its status.

The screen model handles C0 controls, cursor movement and positioning, erasing, insertion and
deletion of characters and lines, scrolling and scroll regions, origin mode, autowrap, saved
cursors, cursor visibility, the alternate screen (`?47`, `?1047`, `?1049`), resize, and double-width
and combining characters. It discards SGR attributes, OSC, DCS and other strings and modes it does
not model. Malformed UTF-8 becomes U+FFFD, and parameters, sequences and the screen size are
bounded. Queries such as cursor position reports go unanswered unless an attached terminal answers
them.

## Adapters for agents and tools

The [remote agents adapter](agents.md) runs the provider CLI on a paired device and serves a
local ACP command for T3 Code. The project tools and MCP servers run here, in the folder of each
session. The owner of the agent computer allows it with `eco --host DEVICE agents allow`, and
`eco --host casa t3 add` adds the agents to T3 Code. With `--share`, the tools go through a named
share instead. After granting the device access to a local folder, choose **Devices → computer → Ask to
use agents** or use `eco --host casa --share mirai agents request`. The agent computer chooses
the providers, and once or always. Their usage limits are shared with them. The local folder grant remains independent.
The adapter includes an optional loopback source for subscription limits. See the
[Spanish quick start](agentes.md) for setup with Eco Control.

Run `eco --host studio tools` to expose the selected computer to a local MCP client over
stdio. A named folder exposes only file operations. See [Eco tools](tools.md) for setup,
desktop permissions, screenshot coordinates and the JSON-RPC contract.

First-party tools use the ECO CLI or binary IPC for native operations. To try a third-party ACP
agent or MCP server over stdio, configure its client to launch
`eco run --stdin -- PROGRAM ARGS...`. The two ends still speak their original protocol.
For a third-party MCP server using Streamable HTTP, use `eco forward` and point the MCP client
at the local endpoint.

## Desktop control

`eco desktop` lets an agent see and drive a desktop: list monitors, capture one, move and click
the mouse, type, press keys and use the clipboard. A helper, `eco-desktop`, runs in the user's
graphical session as the same user as `eco serve` and owns the private endpoint that the server
connects to. Desktop calls require `run` mode and an unscoped link. `watch` permits monitor
information, captures and streaming. Input and clipboard reads and writes require `control`. Without full
access, both also require [Eco Control to be open](#devices) on that computer.
When a signed grant is required, only an unscoped grant with all four rights (`rwxt`) for a
device with full access permits desktop access.

| Host | Helper | Notes |
| --- | --- | --- |
| Linux X11 | XShm/XTest/RandR/XFixes/XInput 2 | Also Xvfb |
| Linux Wayland | RemoteDesktop + ScreenCast, PipeWire, libei | One monitor approved in the portal |
| Windows 10/11 | Odin, per-monitor DPI, `SendInput`, DXGI/GDI | Runs in the interactive session |
| macOS 14+ | Swift, ScreenCaptureKit, VideoToolbox, CGEvent | Needs Screen Recording and Accessibility |

### Start the helper

On Linux, install the X11 development packages listed below plus pkg-config, FFmpeg
(libavcodec, libavutil and libswscale), libportal with ConnectToEIS, PipeWire 0.3, libei
1.1+ and xkbcommon. For X11 or Xvfb, run

```sh
./src/build.sh desktop                      # needs libX11, libXext, libXtst, libXrandr, libXfixes, libXi
mkdir -p -m 700 "$HOME/.eco-desktop"
DISPLAY=:0 bin/eco-desktop --backend x11 "$HOME/.eco-desktop/helper.sock"
# Headless: Xvfb :99 -screen 0 1920x1080x24 & DISPLAY=:99 bin/eco-desktop --backend x11 "$HOME/.eco-desktop/helper.sock"
```

For KWin 6, start PipeWire and WirePlumber in the user session and install
`xdg-desktop-portal`, `xdg-desktop-portal-kde` and `wl-clipboard`. Run the helper from a
terminal in that session so it inherits the session bus, runtime directory and Wayland display.

```sh
bin/eco-desktop --backend portal "$HOME/.eco-desktop/helper.sock"
```

Select one monitor and grant screen, pointer and keyboard access. The helper opens its private
socket after approval. It uses the portal's PipeWire remote and mapped RGB/BGR buffers. The shared
monitor is ID 1 (also primary, ID 0), with coordinates relative to the shared output. Its cursor
is embedded by the compositor even for `--no-cursor`. The pointer location may be unknown.
Input uses libei, or RemoteDesktop notifications on portals without ConnectToEIS. Keys on libei
must exist in the supplied keyboard map. Text clipboard operations use `wl-copy` and `wl-paste`.
Restart the helper to select another display or after ending screen sharing.

With no backend flag, `WAYLAND_DISPLAY` selects the portal, otherwise the helper uses X11.
Explicit `--backend x11` under Wayland reaches Xwayland clients only. An X11 autostart or user
unit needs `DISPLAY` and possibly `XAUTHORITY`. The helper owns text set on X11 until it exits
or another application replaces the clipboard.

Windows desktop builds need an x64 FFmpeg SDK. Put the SDK include and import library directories
on `INCLUDE` and `LIB` for MSVC, or set `FFMPEG_ROOT` to the Windows SDK prefix for LLVM-MinGW.
The helper and the viewer load the matching FFmpeg DLLs from their folder or `PATH` when they first need
them. Without them the screen goes as JPEG.

Windows, built with `.\src\build-windows.ps1 -Desktop` or `./src/build-windows-cross.sh
LLVM_MINGW_BIN desktop`, runs without a console window. Register it to start at logon as the
user that runs `eco serve`, because the pipe admits only its owner:

```powershell
schtasks /Create /TN eco-desktop /SC ONLOGON /RL LIMITED /TR "C:\eco\bin\eco-desktop.exe \\.\pipe\eco-desktop"
```

The helper cannot drive windows of elevated processes (UIPI), and the lock screen and secure
desktop cannot be captured.

macOS:

```sh
./src/build.sh desktop
mkdir -p -m 700 "$HOME/.eco-desktop"
bin/eco-desktop --request-permissions
bin/eco-desktop "$HOME/.eco-desktop/helper.sock"
```

Enable Screen Recording and Accessibility for the helper or its launching app as macOS asks, then
relaunch the helper if prompted. Then start the server with the helper endpoint:

```sh
ECO_DESKTOP_SOCKET="$HOME/.eco-desktop/helper.sock" \
  bin/eco serve SERVER_IP:8443 server.key clients /path/to/repo run
# Windows: set ECO_DESKTOP_SOCKET=\\.\pipe\eco-desktop
```

### The remote pointer

Whoever controls the computer has a pointer of their own: an arrow with the name that the owner's
computer keeps for that device. Moving it never moves the owner's pointer, and it goes when control
ends. The pictures sent to the other side leave it out where the system allows that. Single commands
such as `eco desktop click` use the same pointer, without a name, and it goes three seconds after the last.

| Host | Clicks and drags | In the video |
| --- | --- | --- |
| Linux X11 | A second XInput 2 pointer, independent of the owner's. The X server draws it, Eco adds the name | The name is |
| Windows, macOS | There is one real pointer. A click borrows it for about 40 ms, a drag or a press over 250 ms for as long as it lasts, and scrolling until it pauses. Then it goes back | Left out (Windows 10 2004 or later) |
| Linux Wayland | The portal moves the real pointer only, so no second one is drawn | The real pointer is |

Where the pointer is borrowed, nothing is clicked while the owner holds a mouse button: a click waits
half a second and is then dropped, and a single command fails with `the mouse of that computer is in
use`. Hovering has no effect there, so a menu item lights up only when it is clicked. A click that the
owner makes in the 40 ms after a remote one lands at the remote pointer.

What stays shared is the keyboard: there is one keyboard focus. A remote click can bring its window
to the front and take the focus from the owner, and both type into the same window. On X11, programs
that know only the core protocol, such as some window managers, may follow the owner's pointer when
the remote one drags a window.

Clicks, scrolling and keys never reach the windows of the `eco-tray` beside the helper, so nobody can
approve their own request. Wayland does not say what is under the pointer or has the focus, so there
that protection does not exist, and [Eco gives no more access](#who-is-using-the-screen) while a guest controls the screen. A tray menu that the Linux desktop draws for Eco is not covered either.

### Commands

After [pairing](#build-and-pair), use the client CLI on the controlling machine:

```sh
bin/eco desktop info --max-dim 1280                  # JSON: monitors, pointer, layout serial
bin/eco desktop capture --monitor 2 --format png --meta > screen.png 2> meta.json
bin/eco desktop click 640 360 --double
bin/eco desktop click 10 20 right --mods Ctrl+Shift
bin/eco desktop drag 100 100 400 300
bin/eco desktop scroll 0 3                           # +DY scrolls down, in wheel notches
bin/eco desktop type 'Hello, wörld'
bin/eco desktop key Ctrl+Shift+t Return
bin/eco desktop clipboard set < notes.txt
bin/eco desktop clipboard get
bin/eco desktop stream 4 | ffplay -f mjpeg -i -
```

| Command | Arguments |
| --- | --- |
| `info` | `[--max-dim N]` |
| `capture` | `[--monitor ID] [--max-dim N] [--format jpeg\|png] [--quality Q] [--no-cursor] [--meta]` |
| `stream [FPS]` | `[--monitor ID] [--max-dim N] [--quality Q] [--no-cursor]`; JPEG, 1..10 FPS, default 4 |
| `view`, `control`, `stream --fps N` | `[--codec h264\|hevc\|av1\|tiles\|mjpeg] [--bitrate KBPS] [--monitor ID] [--max-dim N] [--no-cursor]` |
| `move X Y` | pointer flags |
| `click X Y [left\|right\|middle]` | `[--count 1\|2\|3]`, `--double`, `--triple`, `[--mods MODS]`, pointer flags |
| `mouse-down`, `mouse-up` | `[X Y] [BUTTON]`, pointer flags; without a point they act where the remote pointer is. A button left down goes up 30 seconds after the last command |
| `drag X1 Y1 X2 Y2 [BUTTON]` | `[--mods MODS]`, pointer flags |
| `scroll [X Y] DX DY` | notches, \|DX\|, \|DY\| <= 100; `[--mods MODS]`, pointer flags |
| `type TEXT` | up to 4096 bytes of UTF-8; newline is Return and tab is Tab |
| `key SPEC...` | up to 16 specs pressed in order |
| `clipboard get`, `clipboard set [TEXT]` | text only; `set` reads stdin without TEXT, up to 128 KiB |

Pointer flags are `--monitor ID` (default 0, the primary monitor), `--max-dim N` (default 1280; 0
is native pixels) and `--layout SERIAL`. Flags may follow positional arguments, `--` ends flags,
and a token such as `-3` is always a number. Errors exit with 125.

**Coordinates.** X and Y are pixels of the image that `capture` returns for the same `--monitor`
and `--max-dim`, origin top left; no state is kept between calls. Images never upscale: the longest
side is scaled to `--max-dim`, so mapping an image pixel to the monitor and back is exact. Monitor
IDs number the monitors from left to right (then top to bottom) by their position. `info` and
`capture --meta` report a layout serial; pass it as `--layout` and input fails with `desktop layout
changed; capture again` once monitors were added, removed or moved. `info` reports, per monitor,
its physical `pixels`, its `bounds` in the OS input space (X11 and Windows: pixels; macOS: points),
`scale` and the `image` size at `--max-dim`, and the pointer in image coordinates: the remote one once
it was used, before that the owner's.

**Keys.** A SPEC is `MOD+MOD+KEY`, case-insensitive. Modifiers are `Shift`, `Ctrl`/`Control`,
`Alt`/`Option`/`Opt` and `Meta`/`Super`/`Win`/`Cmd`/`Command` (Command on macOS, the Windows key,
Super on Linux). KEY is a named key — `Return` (`Enter`), `Escape`, `Tab`, `Space`, `Backspace`,
`Delete`, `Insert`, `Home`, `End`, `Page_Up`, `Page_Down`, the arrows `Left`/`Right`/`Up`/`Down`,
`F1`..`F24` (`F21`..`F24` are missing on macOS), `Caps_Lock`, `Num_Lock`, `Scroll_Lock`, `Print`,
`Pause`, `Menu`, `KP_0`..`KP_9`, `KP_Decimal`, `KP_Add`, `KP_Subtract`, `KP_Multiply`, `KP_Divide`,
`KP_Enter`, `KP_Equal`, xdotool aliases such as `Prior` and `Next`, or a lone modifier — or one
character, looked up on the host's current keyboard layout, so `Ctrl+v` pastes on AZERTY too.
`X++` and `plus` are the plus key; `minus`, `comma`, `period`, `slash`, `backslash`, `semicolon`,
`apostrophe`, `grave`, `bracketleft` and `bracketright` name punctuation. Letters fold to lowercase
and never add Shift: use `Shift+a`, or `type` for text. A symbol that the layout reaches only with
Shift or AltGr gets those modifiers (Windows, macOS), or a spare keycode (X11).

### Interactive video

Build the regular CLI and the optional viewer library on the viewing computer. The viewer
needs SDL3, SDL3_ttf and FFmpeg development files. On macOS and Linux both must be visible to pkg-config.
On Windows add SDL3 and SDL3_ttf to the SDK paths described above and run `src\build-windows.ps1 -Viewer`,
or set `SDL3_ROOT` too and run `./src/build-windows-cross.sh LLVM_MINGW_BIN viewer`. Put SDL3.dll and
SDL3_ttf.dll beside it. Keep `eco-viewer.so`, `.dylib` or `.dll` beside `eco`.
Use matching versions of the CLI, client daemon, server and helper.

```sh
./src/build.sh
./src/build.sh viewer
bin/eco desktop view
bin/eco desktop control --codec hevc --fps 60 --bitrate 18000 --max-dim 1920 --monitor 1
bin/eco desktop control --codec tiles
bin/eco desktop stream --codec h264 --fps 60 --bitrate 8000 > desktop.h264
bin/eco desktop stream --codec hevc --fps 60 | ffplay -fflags nobuffer -flags low_delay -f hevc -
bin/eco desktop stream --codec mjpeg --fps 20 --quality 75 | ffplay -f mjpeg -
```

One window lasts from connecting until the person closes it. When a session fails or ends, the window says why
and offers **Retry** (Return), which starts all of it again, and **Close** (Escape). Closing it then exits with
125, and closing it during the video with 0. If `eco-viewer` cannot load, `eco` says so on stderr, or in a
message box when Windows started it without a console.

The `view` window has no input channel. The `control` window opens one after the first picture. The local
pointer stays visible and free. The keyboard, system shortcuts included, goes to the other computer while the
window has the focus, and losing it releases held keys and buttons. **F8** sends the local text
clipboard to the remote clipboard (128 KiB maximum). Then use the remote paste shortcut. A key that does not
work there shows a note over the video. When control is refused or taken away the video goes on, and the
window asks for control again every two seconds.

One stream can run per host. A device that opens another one takes the place of its own, which also ends the
mouse and keyboard session it had, and other devices are refused until it ends.
Input events use a stream of their own and one helper connection. Keys and mouse buttons
held by that connection are released when it closes.

`view`, `control` and `stream` with a video option (`--fps`, `--codec` or `--bitrate`) default to H.264,
60 FPS, 12000 kbps and a longest side of 1280 pixels. FPS is a target from 1 through 60.
H.264 and HEVC take 100 to 200000 kbps and round image dimensions down to even numbers.
`--max-dim 0` requests native resolution. Choose a lower bitrate or resolution on slower links.
Check the direct path with `eco --host NAME route` before opening the desktop.
`stream` without video options retains concatenated JPEGs at 4 FPS, or 1 through 10 with positional
FPS. Only JPEG takes `--quality`.

`--codec tiles` is for a local network: the whole screen without loss, in squares of 64 by 64 pixels, where only
those that changed travel. It takes no `--max-dim` or `--bitrate`, and the viewer draws the owner's pointer, which
travels apart. Today Nexus OS sends tiles. `--codec av1` shows AV1 from a computer that encodes it. The helpers here
encode neither, so `view` and `control` get H.264 or HEVC from them.

`--codec` is where `view` and `control` start. When no encoder of the host gives that codec, the helper goes
on to H.264 or HEVC, and then to JPEG, and the viewer shows what arrives. A viewer that cannot
decode it asks for JPEG by itself. When JPEG comes and nobody asked for it, they ask once for tiles, or for AV1 if there
is a `--max-dim` or a `--bitrate`, and stay with JPEG if the host has neither. That is how a window on Nexus OS
opens without options. `stream` never changes the codec of its output.

Linux tries NVENC, VAAPI render nodes, then libx264 or libopenh264, or libx265, in software. Windows
uses Desktop Duplication with BitBlt fallback and tries NVENC, Media Foundation in hardware, for H.264 also in
software, and the same libraries when FFmpeg has them. To force one encoder for diagnostics, set `ECO_VIDEO_ENCODER`
on the helper to its FFmpeg name, for example `libx264` or `hevc_nvenc`. macOS uses continuous
ScreenCaptureKit and VideoToolbox, in hardware and then in software. Video uses zero B frames and a two-second keyframe
interval. The viewer tries CUDA or VAAPI on Linux, D3D11VA or CUDA on Windows and VideoToolbox
on macOS, and goes on in software when that fails. Set `ECO_VIDEO_DECODER=software` on the viewer to
force CPU decoding.

On Linux and Windows the H.264 and HEVC helpers fingerprint the captured RGB image, including
the cursor when requested. After a final delta to make loss detectable, repeated images skip
encoding and transmission until the next change or keyframe. Capture continues at the requested
rate. On macOS the helper tracks completed ScreenCaptureKit samples instead of scanning pixels.
It skips encoding after one trailing delta until a new sample or refresh is due.
A forced refresh takes precedence and an idle keyframe is requested every two seconds.
Keep the server and its local helper from the same build. A successful status-only video reply
means no frame was emitted and consumes no frame ID.

### Protocol

The server validates every request before it reaches the helper, and the helper validates again.
Between them each message is a 32-bit little-endian length and a body; requests start with the
protocol version (2) and an action, replies with a status byte. A helper and an eco of different
versions fail with `desktop request version mismatch; update eco and eco-desktop`. A capture
reply holds 28 bytes of metadata (layout, monitor, format, sizes, bounds) and the image, at most
16 MiB; captures, `info` and `clipboard get` travel as streams, and long `type` and
`clipboard set` bodies use the command-argument path. `src/desktop_ipc.h` lists the limits, and
`src/desktop_wire` holds the codecs, the coordinate math and the command line.

The helper may start when the owner first allows the screen, so the server waits up to 10 seconds for its
endpoint. Only then does a call fail with `desktop helper not running`.

Video is one stream. Each frame is an `Info` message with its size in 32 bits and its codec in 8, and then its bytes in
`Stdout` messages. The client answers each whole frame with `Touch`, and the server takes no new picture
while more frames are on their way than a round trip holds, so a slow path lowers the frame rate instead
of adding delay. A lost datagram is sent again and no frame is skipped. An access unit can be up to
4 MiB. Plain JPEG requests keep their 256 KiB limit. H.264 and HEVC stdout is raw Annex B with
repeated parameter sets at keyframes. An AV1 frame is one temporal unit in the low-overhead format, which starts with a
temporal delimiter (`12 00`) and at keyframes goes on with a sequence header.

A frame of tiles is 12 bytes and then its tiles, little endian:

| At | Size | What |
| --- | --- | --- |
| 0 | 1 | 1: nothing of the picture before this frame counts. 2: the owner's pointer is on the screen |
| 1 | 1 | shape of the pointer: 0 arrow, 1 horizontal, 2 vertical, 3 falling diagonal, 4 rising diagonal |
| 2 | 2, 2 | width and height of the screen |
| 6 | 2, 2 | x and y of the pointer |
| 10 | 2 | how many tiles follow, maybe none |
| each | 1, 1, 2 | column, row and size, then that many bytes of [QOI](https://qoiformat.org/qoi-specification.pdf) chunks |

Tiles go from left to right and from top to bottom. Each one starts QOI again, without its header and end marker, and
fills its square, which is smaller at the right and bottom edges. What does not fit in 4 MiB goes in the next frame.

`Desktop_Control` opens with version 2 and action 14. The server passes that to the helper with the
name it keeps for the device, up to 64 bytes; it refuses a name sent by the client. Each subsequent `Input` message carries one
validated pointer, wheel, key-down, key-up, release or clipboard action. Large clipboard messages
can prefix the final `Input` with `Arguments` fragments. The server serializes helper requests
without waiting for a remote round trip per event. An event that the helper cannot carry out comes back as
`Info` with the reason, and the channel stays open. The server checks the permission to control before
opening the control channel or accepting input, including fragmented clipboard writes.

## Capability grants

The listener defaults to `read`. Set `write` to enable writes, `tunnel` for forwarding or `run` for
full access. Add an Ed25519 issuer public key as the last argument to require a signed grant in
addition to the pinned client identity.

```sh
eco issuer-keygen issuer.key  # keep this file on the granting machine
eco grant issuer.key SERVER_PUBLIC CLIENT_PUBLIC r 3600 subdir
# Add ISSUER_PUBLIC after the server access mode. On the client:
export ECO_CAPABILITY=SIGNED_GRANT_FROM_PREVIOUS_COMMAND
```

A grant binds the server and client identities, expiry, operations and directory. The letters are
`r` for file reads and metadata, `w` for writes, `x` for processes and jobs, `t` for forwarding, and `n` for the
[network](#network-of-scoped-commands) of the processes of a subdirectory.
The server mode and grant both apply. Forwarding grants use the full-root scope `.`, and targets
are reachable wherever the daemon account can connect.

For file-only collaboration, use a `write` listener with a required issuer and an `rw` grant for
the project subdirectory. This permits native file operations there without granting commands,
jobs or forwarding. The server checks the grant after syncing the temporary upload and before
replacing its destination. An expired upload leaves the destination untouched.

On Linux with Landlock ABI 3 or newer, an `x` grant can target a subdirectory. Run, PTY and
detached jobs inherit that directory boundary. They can read system tool directories, write
inside the granted project, and receive a minimal environment. A seccomp filter denies creation
of network sockets without `n` and access to selected host-wide interfaces. This is filesystem and process
confinement for builds with local dependencies. It does not impose CPU or disk quotas.
Systems that cannot enforce the scope reject a scoped execution request. An explicit `x` grant
for the full root `.` uses the daemon account's ordinary privileges. Signed job lifetimes also
respect the grant expiry. The job namespace binds to the client identity and granted directory.

## Transport behavior

- The [transport library](transport/README.md) describes the handshake, congestion control, moving to
  another address and what the limits are. A UDP payload has at most 1,200 bytes.
- A copied first message brings no connection and runs nothing: only who holds the client's private
  key gets one. Commands, writes, jobs and tunnels need that connection.
- A connection serves every call and has no age limit. It ends with the client daemon, with a
  withdrawn or expired right, or after 12 seconds without an answer. A call in flight can then have
  an unknown result. Use detached jobs and their explicit IDs when restart recovery matters.
- One sending rate for each connection follows the path, and its streams share it. There is nothing
  to configure.
- When either computer gets another address, a call goes on over it. Behind NATs the coordinator that
  introduced the two says where the other is, within about a second. A link made without it asks after three
  silent seconds, unless it is off. A change of the network of the computer itself is noticed at once.
- Without a direct path the coordinator passes on what the two send, up to 64 KiB/s each way. A call that is
  not for it, such as the desktop or a large file, waits three seconds for a direct path when it was there
  before, and ends with the reason. The connection tries every five seconds to get direct again.
- Canceling a call resets its stream: what still waited to go is dropped and the remote process ends.

The current implementation uses bounded copies in the framing and retransmission paths.
The Windows backend targets x64 Windows 10 version 1809 or newer, including Windows 11.
Named Pipes use IOCP for asynchronous reads, writes and accepts. Winsock notifications wake
the same completion loop. Windows uses ConPTY for terminal sessions and Job Objects to
cancel process trees. An unconfined process created with `CREATE_BREAKAWAY_FROM_JOB`, such as a detached
server or editor that a command starts, leaves the tree and outlives the command; the client
daemon and job workers break away from a job that Eco itself runs in when that job allows it.
Project-relative native file operations reject NTFS reparse points.
For scoped execution see [Scoped execution and GPU access](#scoped-execution-and-gpu-access).

### Build and run on Windows

Run the native build from an x64 Visual Studio developer shell with Odin, Git and a recent
Windows SDK.

```powershell
.\src\build-windows.ps1
py -3 .\src\windows_smoke.py
```

Cross-compile on macOS or Linux with a matching LLVM-MinGW UCRT toolchain.

```sh
./src/build-windows-cross.sh /absolute/path/to/llvm-mingw/bin
```

Both builds produce `bin/eco.exe`; `-Desktop` and the cross build's `desktop` argument produce
the desktop helper `bin/eco-desktop.exe` instead, and `-Viewer` and `viewer` produce `bin/eco-viewer.dll`. The cross build refuses an Odin whose Windows
entry point is `main`, which receives arguments in the ANSI code page and mangles non-ASCII paths.

#### Windows release ZIP

`-Tray` and the cross build's `tray` argument also produce `bin/eco-launcher.exe`. In the release it is
`Eco.exe`, the only program at the top of the ZIP: it opens `app\eco-tray.exe`, and `app` holds everything
else. Never pack `bin` by hand. Run the *Native release builds* workflow, download its `windows-amd64`
artifact and pack that on any system, from the commit it was built from:

```sh
python3 src/windows_app.py windows-amd64.zip 0.14.0   # eco-v0.14.0-windows-amd64.zip
```

`src/windows_app_test.py` checks the layout. On Windows, with every product and the SDL DLLs in `bin`,
it also opens `Eco.exe` from a fresh folder.

`--sh` scripts sent to a Windows computer need [Git for Windows](https://git-scm.com/download/win) there.
They run with its Git Bash (`Git\bin\bash.exe`, found
from `git.exe` on `PATH` or in the machine or per-user install folder), never with WSL's
`System32\bash.exe`. Git Bash parses its command line through the MSYS2 runtime, which expands
wildcards and truncates long quoted words, so the server passes the script and its parameters as
escaped words that a short prelude decodes; they arrive byte for byte. On Windows, the default IPC
endpoint is
`\\.\pipe\eco-<current-user-SID>`. For a second daemon, set `ECO_SOCKET` to a
different local pipe name, such as `\\.\pipe\eco-work`. Set `ECO_ADDR` and
`ECO_KEY`, and pair, as on Unix. Key generation creates a private ACL.
The job directory must be on NTFS and owned by the launching user with an ACL scoped to
that user and trusted system administrators. Eco creates `ECO_HOME/jobs` and the namespace of
each client inside the job directory with an ACL of that user and SYSTEM that the jobs inherit.

From any client, a single program runs directly and a sequence of commands runs as a Git Bash
script, never through PowerShell or `cmd.exe` quoting:

```sh
eco run -- git.exe -C C:/src/project status --short
eco run --sh -- 'cd C:/src/project && git pull --ff-only && ./build.sh'
eco forward 127.0.0.1:7940 127.0.0.1:7940
```

The Windows smoke suite runs on a native host. It exercises identity, IOCP IPC, binary I/O,
ConPTY resize, reparse-point rejection, files, `--sh` scripts through Git Bash
with hostile parameters, forwarding, reattaching to a
detached job, and pairing through the approval dialog with denial, approval and revocation.

## Verify and measure

```sh
./src/build.sh
./src/build.sh test
python3 -B src/smoke.py
python3 -B src/shares_test.py
python3 -B src/unattended_test.py
python3 -B src/workspace_test.py       # needs a C compiler; skips HTTPS without internet
python3 -B src/extended_test.py
python3 -B src/pty_job_test.py
python3 -B src/shell_test.py
python3 -B src/tools_test.py
python3 -B src/relay_test.py
python3 -B src/public_relay_test.py
python3 -B src/lan_test.py            # Linux, unshare with user namespaces and iproute2
python3 -B src/terminal_bench.py      # POSIX, optional Neovim or Vim samples
python3 -B src/desktop_test.py
python3 -B src/desktop_pointer_test.py  # needs a C compiler
python3 -B src/desktop_x11_test.py   # needs Xvfb and ./src/build.sh desktop
./src/build.sh viewer
python3 -B src/desktop_viewer_test.py  # a C compiler and FFmpeg with libx264 and libx265
python3 -B src/desktop_stream_test.py  # Xvfb, FFmpeg and ffprobe
ECO_VIDEO_ENCODER=libx264 ECO_VIDEO_DECODER=software python3 -B src/desktop_stream_test.py
python3 -B src/bench.py --bulk-mib 8
python3 -B src/compare.py
```

The LAN test runs inside a separate network namespace. It checks discovery after an IP change,
live path changes, server restart, a mismatched pin and the discovery opt-out. The shell test
checks a real configured-shell runner, PTY geometry, arguments, input, exit status and grants.
The terminal benchmark uses a 120 by 40 PTY and a loopback datagram counter. It compares full
and incremental updates of the same counter at 60 Hz, then measures an idle editor and typing.
UDP payload counts include acknowledgments and exclude IP and UDP headers.

The public relay test runs a coordinator without a trust store: two computers behind NATs pair with a code and
with an invite, with a hole through them and without, and what it relays in a day ends.
The unattended test uses invites over a real coordinator that knows only the computer that made them:
agents, a folder and full access, without any way but the relay, used twice, expired, withdrawn and forged.
`./src/build.sh test` also presses the buttons of Eco Control on both computers, on windows that are never shown.
Set `ECO_TRAY_SHOTS` to a folder to keep pictures of some pages.

The shares test covers pairing, control framing, concurrent selections, what the screen permissions refuse, the marker and Linux DRM access.
The loopback tests cover binary files, verified atomic replacement, concurrent streams, terminal
resize, stdin, both types of forwarding, signed scopes, replay and corruption handling, source-port
migration, scoped builds on Linux and job recovery after restarting
both daemons. `src/pty_job_test.py` covers terminal jobs: interactive input, resize, detaching,
reattaching after restarting both daemons, and plain-text snapshots of running and finished jobs.
`src/desktop_test.py` drives every desktop command through eco to a fake helper and checks the
exact helper requests, metadata, hostile helper replies and video under loss;
`src/desktop_viewer_test.py` runs the viewer without a screen against a server and a helper that fails in every
way: it checks what the window says, Retry, each codec and its fallback, control, and a link through the
coordinator. Set `ECO_VIEWER_SHOTS` to a folder to keep a picture of each state.
`src/desktop_pointer_test.py` checks when the owner's pointer is borrowed and draws the arrow;
`src/desktop_x11_test.py` runs the real Linux helper under Xvfb with two RandR monitors and checks
capture pixels, pointer mapping, clicks, drags, scrolling, keys, typing, clipboard, that the owner's
pointer stays put, that the second one goes even after a crash, Eco's own windows and the layout
serial against an X11 probe window. The streaming test drops a video datagram, checks that every
frame still arrives, parses NAL types, counts decoded frames and verifies persistent input and clipboard.
With the viewer built it checks pixels and input on a second Xvfb server. The comparison interleaves ECO and a local OpenSSH instance with
temporary credentials. It reports CLI launch separately from warm requests and validates each
download independently.
