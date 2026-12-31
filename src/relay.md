# The coordinator

Two computers on different networks do not find each other alone. A coordinator introduces them, and from then
on they talk directly. When no direct path works, it passes on what the two send each other: see
[Relay](#relay). It decides nothing: each computer only lets in who is paired with it.

Eco uses `mirai.net.ar` on UDP port 9443 by default. It tries the built-in IPv4 address too
and checks the coordinator's public key at either address. A computer that listens on `127.0.0.1` only, or
that is reached there, does not use it.

| | |
| --- | --- |
| `eco relay status` | Which one this computer uses: its name or address and its key, or `off` |
| `eco relay off` | None. Computers are found on the same network and at their saved address |
| `eco relay set IP:PORT KEY` | One of your own |
| `eco relay clear` | Again the one that Eco comes with |

**Settings → Advanced → Coordinator** does the same. The choice is kept in `ECO_HOME/relay.conf`. To override
it, set both `ECO_RELAY` and `ECO_RELAY_PEER`, or `ECO_RELAY=off`. A partial override or
`ECO_RELAY_ONLY=1` is rejected. Restart listeners and manually launched client daemons after
changing settings. Existing sessions keep their settings.

The route reports `udp`, the authenticated endpoint and ping time in microseconds, or `relay` and
the address of the coordinator:

```sh
eco --host mac route
```

## Your own coordinator

1. On a computer with a public IPv4 address, as an unprivileged account in a private directory, create an
   identity once and start it. Save the printed public key. Allow inbound UDP 9443.

   ```sh
   eco keygen relay.key
   eco relay 0.0.0.0:9443 relay.key
   ```

2. On each computer, with the public address of the coordinator:

   ```sh
   eco relay set 192.0.2.10:9443 "$RELAY_PUB"
   ```

That one serves everybody who knows its address and key. To serve only your computers, give it a trust store with the
key that `eco identity` prints on each:

```sh
eco trust add peers "$LINUX_PUB" linux
eco trust add peers "$MAC_PUB" mac
eco relay 0.0.0.0:9443 relay.key peers
```

`eco trust revoke peers "$MAC_PUB"` takes one out.

For Linux, the optional [systemd unit](eco-relay.service) runs the coordinator as an
unprivileged `eco-relay` user and group. It expects the binary in `/usr/local/bin/eco` and
`relay.key` in `/etc/eco-relay`, owned by that account with mode 0600. It serves everybody: add `peers` at the end
of its command for a trust store, which the account has to be able to read. Run trust updates outside the service.

### What each may use

| Without a trust store | |
| --- | --- |
| Connections | 1024, of which 64 from one address and 16 of one key. Up to 270 KiB of memory for each |
| Relayed in a day | 1 GiB, of which 128 MiB from one address. `ECO_RELAY_DAY` sets other MiB, or 0 for no limit |
| All that it sends in a day | Twice that, of which an eighth to one address. Then 16 KiB/s until the next day |
| Codes | 40 tries for each connection |
| Invites and their devices | 320 of each computer |

These counters cover 24-hour periods and reset on a service restart. After the relay quota
runs out, introductions and direct connections can still work. The separate outbound limit
includes pairing, protocol traffic and IPv4/UDP headers. These limits do not cap the AWS bill.

With a trust store there are 128 connections and no limit for the day, unless `ECO_RELAY_DAY` sets one.

## Computers that come with an invite

This matters to a coordinator with a trust store. A computer that uses an [invite](README.md#invite-a-friend) needs
no `eco trust add` there. The computer that made the invite, which `peers` names, tells the coordinator over its authenticated connection the digest of
a second secret of the code. Whoever brings that secret is admitted while the invite is open, with up to
four connections, and can only be introduced. Once the invite is used, the same computer vouches for the key
that used it, for as long as it stays paired there.

- The coordinator learns no secret that opens the other computer. The two secrets do not lead to each other.
- It writes nothing. It forgets what a computer withdraws at once, and thirty seconds after that one stops
  repeating it.
- Only the computers in `peers` can bring others. One that came with an invite cannot.
- `eco trust revoke peers KEY` also ends what KEY brought.

## Optional port mapping

To let Eco request a temporary UDP mapping on this computer's gateway, configure it with

```sh
eco relay set 192.0.2.10:9443 "$RELAY_PUB" --map
eco relay status
```

The `map` suffix shows that mapping is enabled. It does not confirm a lease. Repeat the set
command without `--map` to disable it. `ECO_PORTMAP=1` or `ECO_PORTMAP=0` overrides the saved
choice for that process. Existing configurations leave mapping off.

The listener registers a separate UDP socket for WAN access. The client tries the saved
address and eligible LAN discovery first. After about 500 ms it requests an introduction.
If enabled, mapping runs on the WAN socket in parallel with hole punching. Eco tries PCP
first and then NAT-PMP. It renews a lease halfway through its lifetime and requests deletion
on clean shutdown. After a crash, the router can retain the mapping until the lease expires.

The coordinator passes on the observed address and, when the reported external IPv4 address
matches it, an alternate mapped port. The peers try both and verify the pinned identity.
A missing mapping leaves hole punching available. If the path of a call goes silent or either computer
changes networks, they are introduced again and the call goes on over the new one. Double NAT, restrictive firewalls and UDP
blocking can prevent a direct connection. IPv6 targets use direct connections independently.

## Relay

Two symmetric NATs, or a firewall, can leave no way between two computers that the coordinator
introduced. After about 600 ms of trying they connect by way of it. It forwards their datagrams as they
are: they are sealed with keys that only the two have, and the coordinator learns what anybody on the
path does, which is who talks when and how much. A connection whose direct path closes goes on the same
way, and every five seconds the two try to get direct again. A direct path always takes over.

| By the relay | |
| --- | --- |
| Commands, shells, jobs, agents, `stat`, `list`, `hash`, `watch` | yes |
| `get`, `put`, `read`, `write`, `forward`, `forward-udp` | yes (rate-limited) |
| Desktop input, clipboard and `desktop info` | yes |
| Desktop video and captures (`desktop stream`, `desktop capture`) | no |

The serving computer decides this. What is refused says that there is no direct path. A transfer or
desktop session that was running when the direct path closed stands still for three seconds and
then ends with the same reason.

Two devices get 64 KiB/s each way, with bursts of 256 KiB, and all devices together 512 KiB/s. The
computers know the rate and keep to it, so terminals stay quick. Set `ECO_RELAY_RATE` for the
coordinator to other KiB/s, with four times that as burst and eight times that for all, or to 0 to
relay nothing. Only two devices that both agreed to the introduction are relayed.

## macOS local network access

In System Settings, open Privacy & Security → Local Network. Allow the copy of Eco you use.
An incoming connection or a system ping can work while macOS blocks outgoing LAN access.
A separately signed copy may require its own permission. Keep the tray and CLI in the same
installation. See [Apple's local network guidance](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy).

Check `eco --host NAME route` in both directions after a permission change. A client started
by another copy can remain connected until idle. Let active commands finish, leave the client
idle for two minutes and check the route again.

## Trust and limits

The coordinator uses separate control sessions of its own. It sees public identities, addresses,
the timing of introductions, and how much it relays when. It keeps none of it on disk. The one that Eco comes with sees this of every computer
that uses it. It tells a device where a listener is only when that listener agrees,
which it does for the devices in its own trust store. Both endpoints still enforce pairing and grants.
Address-based pairing is disabled on the WAN
socket. While a pairing code is open, the listener tells the coordinator a name for it over the
authenticated connection, and the coordinator introduces who asks for that name. The name is made of the code and the
coordinator's key with Argon2id, 64 MiB for each. To try all the codes would take a processor core thousands of years, and
one is good for five minutes, so in practice the coordinator does not learn the code. It also passes the packets of that pairing on, in case
nothing else gets through. The two computers prove the code to each other, so neither the coordinator nor anybody on the
way can stand between them. The listener accepts one only from who the coordinator named, for the session that it named.
One code allows a single request within five minutes, which the owner confirms.

## Local verification

After building, run `./src/build.sh test`, which tests port mapping against a simulated gateway, and
`python3 -B src/relay_test.py` and `python3 -B src/public_relay_test.py`. None touches the physical router.
