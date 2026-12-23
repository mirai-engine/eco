# Transport acceptance

`python3 -B src/acceptance.py` checks, from outside, what users need from Eco's transport. It runs
any `eco` binary and never reads a datagram, so one suite measures different transports.

```sh
python3 -B src/acceptance.py                         # bin/eco of this checkout, about four minutes
python3 -B src/acceptance.py --binary /path/to/eco
python3 -B src/acceptance.py --only 'bulk|echo'      # tests whose name matches
python3 -B src/path_emulator.py                      # the emulator's own accuracy
```

Each row is one limit. The exit status is 1 if any is missed. It needs macOS or Linux and only
Python's standard library. Every test has its own `ECO_HOME`, keys, sockets and loopback ports.
Run it on a quiet machine: `[busy machine]` marks a row whose emulator delivered over 1% of its
packets more than 5 ms late. The rows with no conditions show what the machine itself allows.

## What users depend on

| Need | Checked by |
| --- | --- |
| Files arrive whole or not at all | `smoke`, every transfer in `acceptance` |
| Transfers use the available link, with delay and loss | `acceptance` bulk rows (`bench` measures loopback only) |
| Typing stays quick during a transfer | `acceptance` keystroke rows |
| Independent streams share one session fairly | `smoke`, `extended` (concurrency), `acceptance` (fairness) |
| Output, stdin, exit status, long arguments, timeouts, terminal resize | `smoke`, `extended`, `shell_test` |
| TCP and UDP forwarding, half-close | `extended` on loopback, `acceptance` half-close with loss |
| A session survives a new client address or a short outage | `acceptance`, `extended` (port), `lan_test` (IP, Linux) |
| A silent command stays connected, a dead path ends both sides | `acceptance`, `extended` |
| A canceled transfer stops at once and leaves nothing behind | `acceptance` |
| Reconnection after a server restart | `pty_job_test` (clean, idle), `acceptance` (crash, mid-transfer) |
| Jobs outlive connections | `extended`, `pty_job_test` |
| Only pinned servers and admitted keys, revocation is prompt | `smoke`, `shares_test`, `acceptance` |
| A command never runs twice. Damaged and replayed packets do no harm | `acceptance`, `extended` |
| Pairing codes, share and session approval | `shares_test` |
| An invite pairs one computer with nobody there, once, and gives only what it says | `unattended_test`, `build.sh test` |
| Direct connection through two NATs. Without one, commands go by the coordinator and large files say why not | `acceptance`, `relay_test` |
| A call goes on when its path is cut and the coordinator knows another, or is one | `relay_test` |
| Port mapping, LAN discovery | the transport library's tests, `lan_test` (Linux namespaces) |
| Screen images keep coming despite loss | `acceptance` (JPEG), `desktop_stream_test` (video, Linux) |
| Paths with a small MTU, such as VPNs | `acceptance` |
| Little memory, CPU and traffic when idle | `acceptance` |

`acceptance.py` also runs the existing tests. Parts of `extended_test.py` and `desktop_test.py` look at
the kind of a packet and need changes when the format does.

## Limits of the emulation

- Loopback has one address on macOS, so an address change is a new UDP port, as after a NAT rebinds.
- The NATs are port-restricted with either endpoint-independent or per-destination mapping. Both
  peers share the loopback, so a transport that also tries local addresses can bypass them.
- The queue holds one round trip at the link rate, at least 32 KiB. Loss is random and applies to
  each direction. Headers count against the rate, and results count file bytes only.
