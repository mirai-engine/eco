# Self-hosted UDP rendezvous

Eco can connect directly with no coordinator. For paired computers on separate IPv4 networks,
the `eco relay` command runs a coordinator that introduces peers for UDP hole punching.
In standard builds all sessions require a direct path. If no path works, Eco reports a
connection failure. The coordinator never carries terminal, file or desktop traffic.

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
   ```

The route reports `udp`, the authenticated endpoint and ping time in microseconds.
`eco relay clear` removes the saved setting in `ECO_HOME/relay.conf`. To override the saved
configuration, set both `ECO_RELAY` and `ECO_RELAY_PEER`. A partial override or
`ECO_RELAY_ONLY=1` is rejected. Restart listeners and manually launched client daemons after
changing settings. Existing sessions keep their settings.

For Linux, the optional [systemd unit](eco-relay.service) runs the coordinator as an
unprivileged `eco-relay` user and group. It expects the binary in `/usr/local/bin/eco` and
the files from step 2 in `/etc/eco-relay`. The service account must own the private key with
mode 0600 and be able to read the trust store. Use the unit in place of the foreground command.
The service only needs read access to those files. Run trust updates outside the service.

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
A missing mapping leaves hole punching available. Double NAT, restrictive firewalls and UDP
blocking can prevent a direct connection. IPv6 targets use direct connections independently.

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
session IDs and the timing of introductions. Both endpoints still enforce pairing and grants.
Use `eco trust revoke peers "$MAC_PUB"` on the coordinator to remove admission. Manage device
trust and folder permissions on the host separately. Pairing is disabled on the WAN socket.

## Local verification

After building on Linux, run `./src/build.sh test`, `python3 -B src/relay_test.py` and
`python3 -B src/portmap_test.py`. The port mapping test uses a private network namespace
and simulated gateways. It requires unprivileged user and network namespaces and iproute2.
It exercises direct sessions through mapped ports, renewal and release without touching
the physical router.
