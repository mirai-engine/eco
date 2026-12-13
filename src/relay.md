# Self-hosted rendezvous and relay

Eco works directly with no coordinator by default. To reach a paired computer across networks,
run one additional Eco process on a server with a reachable UDP port. It can share a machine
with other services on different ports. Neither endpoint needs an inbound port forwarding rule.
Both endpoints must be able to send and receive UDP. Networks that block UDP are unsupported.

## Setup

1. [Pair the devices directly](README.md#build-and-pair). Use the same Eco build on both ends
   and the coordinator. For bidirectional access, pair both ways and configure both listeners.
   Check `eco --host mac whoami` on the client. The identity and peer fields are public keys.
   If a machine uses different client and listener identities, admit each key it uses.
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
   Check the actual route from the client.

   ```sh
   eco --host mac route
   ECO_RELAY_ONLY=1 eco --host mac route
   ```

The first column shows `udp` for direct traffic and `relay` for forwarding. The other columns
show the current endpoint and ping time in microseconds, excluding connection setup. The second
command forces forwarding for that client, useful for testing even on a LAN.

`eco relay clear` removes the saved setting in `ECO_HOME/relay.conf`. Changes apply to new CLI
invocations and newly started listeners. Existing sessions keep their settings. Alternatively,
set both `ECO_RELAY` and `ECO_RELAY_PEER` in the environment to override the saved pair. A
partial override fails. Use the same settings for a manually launched client daemon and its
callers. The daemon socket selection includes the relay address, public key and forced mode.

For Linux, the optional [systemd unit](eco-relay.service) runs the coordinator as an
unprivileged `eco-relay` user and group. It expects the binary in `/usr/local/bin/eco` and
the files from step 2 in `/etc/eco-relay`. The service account must own the private key with
mode 0600 and be able to read the trust store. Use the unit in place of the foreground command.
The service only needs read access to those files. Run trust updates outside the service.

## How the route works

- Each listener uses its configured address for pairing and LAN connections. When the relay
  is enabled, that same process binds a separate ephemeral UDP port on the same interface
  for registration, WAN introductions and forwarding. Pairing is disabled on that port.
  The client tries the saved address and eligible LAN discovery first.
  After about 500 ms without a reply it asks the coordinator to introduce
  the peers. The listener checks its own trust store before accepting an introduction.
  After authenticated direct traffic it refreshes the return path every second for four
  seconds to keep invitations reachable. The normal idle interval is five seconds.
- The coordinator shares observed addresses so each peer can send from the same socket to open
  a NAT mapping. After another 500 ms without a direct handshake, the client also tries the
  relay. The first valid reply from the pinned server establishes the session.
- A stalled request can trigger discovery again. Eco validates a new path with encrypted
  challenges. During forwarding the client retries the last direct address (initially the
  saved address) and checks the coordinator's public candidate about every 15 seconds.
  Switching paths preserves the live session and does not resubmit commands. Use detached
  jobs for work that must outlive the session or survive a server restart.
- A forced client skips direct probes. With a relay configured, file transfers use the same
  UDP transport even if `ECO_BULK_TCP=1`. Pairing and `ping-early` are direct operations.
  IPv6 targets stay direct and cannot use forced relay mode.

## macOS local network access

In System Settings, open Privacy & Security → Local Network. Allow the copy of Eco you use.
An incoming connection or a system ping can work while macOS blocks outgoing LAN access.
A separately signed copy may require its own permission. Keep the tray and CLI in the same
installation. See [Apple's local network guidance](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy).

Check `eco --host NAME route` in both directions. If a session stays on the relay after a
permission change, check that `ECO_RELAY_ONLY` is unset. A client started by another copy can
remain connected until idle. Let active commands finish, leave the client idle for two minutes
and check the route again. A direct session reports `udp` and the other computer's address.

## Trust and limits

The coordinator uses independent Noise IK control sessions. It sees public identities, network
addresses, session IDs, timing and traffic volume. During forwarding it handles every encrypted
packet. The original Eco handshake and data stay end to end. A relay operator can interrupt
traffic. The host still enforces its own trust store and grants. Relay admission grants no
access to files, commands or desktop control. Pairing packets are never forwarded.

Use `eco trust revoke peers "$MAC_PUB"` on the coordinator to remove relay admission. The
relay rechecks its store about once per second. This does not revoke direct access. Manage
device trust and folder permissions on the host separately.

The coordinator accepts up to 128 control starts per second and holds 128 slots shared by
registrations and route requests. Unconfirmed slots expire after five seconds. Idle listener
registrations expire after 45 seconds and idle routes after 90 seconds. Control records use
ECO3 kinds 128 through 133 with separate handshake state and counters. Data keeps its existing
ECO3 framing. The relay matches a route by session ID and the two confirmed endpoints.

## Local verification

After building, run `./src/build.sh test` and `python3 -B src/relay_test.py` on Linux. The
integration test uses disposable keys and local UDP proxies. It checks direct discovery,
blocked and asymmetric paths, a live command during failover, a return to direct operation,
file transfers, MCP file calls and trust checks. It requires no public server.
