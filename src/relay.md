# Self-hosted UDP rendezvous and relay

Eco can connect directly with no coordinator. For paired computers on separate IPv4 networks,
the `eco relay` command runs a coordinator that introduces peers for UDP hole punching.
When no direct path works, the coordinator passes on what the two send each other: see
[Relay](#relay).

## Setup

1. Use this build on both computers and the coordinator. To pair by invitation across
   networks, start both managed servers and run `eco identity` on each to obtain its public
   key. Admit both public keys in step 2 before pairing. Leave each `server.key` in place.
   If you already [paired directly](README.md#build-and-pair), you can also get the keys
   from `eco --host mac whoami`. Admit each identity used as either client or listener.
2. On the coordinator, as an unprivileged account in a private directory, create a separate
   relay identity once. Save the printed public key for the endpoints. Substitute the actual
   public keys for the two variables. Keep each private key on its own machine.

   ```sh
   eco keygen relay.key
   eco trust add peers "$LINUX_PUB" linux
   eco trust add peers "$MAC_PUB" mac
   eco relay 0.0.0.0:9443 relay.key peers
   ```

3. Allow inbound UDP 9443 on the coordinator. On each computer replace the example address
   below with the coordinator's public IPv4 address. Use the relay public key from step 2.

   ```sh
   eco relay set 192.0.2.10:9443 "$RELAY_PUB"
   eco relay status
   ```

4. Restart the existing Eco listener on each computer when active work can be interrupted.
   Use its existing identity, permissions and folders. No extra listener is needed on the PC.
   For new devices, choose **Devices → Pair computer → Create code → Another network**
   on one computer. On the other, use **Enter code → Connect**. Compare the eight digits
   on both screens and approve **Pair both ways** on the first computer only if they match.
   Check the actual route from the client using the saved alias.

   ```sh
   eco --host mac route
   ```

The route reports `udp`, the authenticated endpoint and ping time in microseconds, or `relay` and
the address of the coordinator.
`eco relay clear` removes the saved setting in `ECO_HOME/relay.conf`. To override the saved
configuration, set both `ECO_RELAY` and `ECO_RELAY_PEER`. A partial override or
`ECO_RELAY_ONLY=1` is rejected. Restart listeners and manually launched client daemons after
changing settings. Existing sessions keep their settings.

For Linux, the optional [systemd unit](eco-relay.service) runs the coordinator as an
unprivileged `eco-relay` user and group. It expects the binary in `/usr/local/bin/eco` and
the files from step 2 in `/etc/eco-relay`. The service account must own the private key with
mode 0600 and be able to read the trust store. Use the unit in place of the foreground command.
The service only needs read access to those files. Run trust updates outside the service.

## Computers that come with an invite

A computer that uses an [invite](README.md#invite-a-friend) needs no `eco trust add` here. The computer that
made the invite, which `peers` names, tells the coordinator over its authenticated connection the digest of
a second secret of the code. Whoever brings that secret is admitted while the invite is open, with up to
four connections, and can only be introduced. Once the invite is used, the same computer vouches for the key
that used it, for as long as it stays paired there.

- The coordinator learns no secret that opens the other computer. The two secrets do not lead to each other.
- It writes nothing. It forgets what a computer said ten seconds after that one stops repeating it.
- Only the computers in `peers` can bring others. One that came with an invite cannot.
- `eco trust revoke peers KEY` also ends what KEY brought.

Both the coordinator and the computer that makes the invite need this version.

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
| `get`, `put`, `read`, `write` | up to 256 KiB |
| Desktop input, clipboard and `desktop info` | yes |
| Desktop video and captures, `forward` and `forward-udp` | no |

The serving computer decides this. What is refused says that there is no direct path. A transfer or
desktop session that was running when the direct path closed stands still for three seconds and
then ends with the same reason.

Two devices get 64 KiB/s each way, with bursts of 256 KiB, and all devices together 512 KiB/s. The
computers know the rate and keep to it, so terminals stay quick. Set `ECO_RELAY_RATE` for the
coordinator to other KiB/s, with four times that as burst and eight times that for all, or to 0 to
relay nothing. Only devices in its trust store that both agreed to the introduction are relayed.

## macOS local network access

In System Settings, open Privacy & Security → Local Network. Allow the copy of Eco you use.
An incoming connection or a system ping can work while macOS blocks outgoing LAN access.
A separately signed copy may require its own permission. Keep the tray and CLI in the same
installation. See [Apple's local network guidance](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy).

Check `eco --host NAME route` in both directions after a permission change. A client started
by another copy can remain connected until idle. Let active commands finish, leave the client
idle for two minutes and check the route again.

## Trust and limits

The coordinator uses separate Noise IK control sessions. It sees public identities, addresses,
the timing of introductions, and how much it relays when. It tells a device where a listener is only when that listener agrees,
which it does for the devices in its own trust store. Both endpoints still enforce pairing and grants.
Use `eco trust revoke peers "$MAC_PUB"` on the coordinator to remove admission. Manage device
trust and folder permissions on the host separately. Address-based pairing is disabled on the WAN
socket. An internet invitation publishes a temporary code to the coordinator over the
authenticated connection. The coordinator can see this code and introduces admitted
devices. The listener accepts an invitation handshake only for a matching live invitation,
endpoint and session. One code allows a single verification request within five minutes.
The coordinator cannot approve it. The owner still compares the digits and confirms.

## Local verification

After building, run `./src/build.sh test`, which tests port mapping against a simulated gateway, and
`python3 -B src/relay_test.py`. Neither touches the physical router.
