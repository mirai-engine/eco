# Transport

One UDP transport for Eco, Kai and Mirai's multiplayer. The package imports only `core:`. One thread
owns an `Endpoint`, which both accepts and opens connections on one socket. Nothing blocks.

## API

```odin
endpoint_init(&e, {transport = udp_transport(&udp), protocol = "eco 1", identity = key,
                   authorize = {data, check}})    // no authorize: it only opens connections
events := endpoint_update(&e, now)                // receives, sends; valid until the next update
wait := endpoint_due(&e)                          // seconds until update is needed: poll udp.socket
                                                  // with your other handles, or udp_wait / udp_wake
c, err := endpoint_connect(&e, {peer = key, claim = bytes, addresses = list})
endpoint_disconnect(&e, c, code)                  // in order; a Disconnected event brings the outcome
endpoint_abort(&e, c, code)                       // at once, without an event
message_send(&e, c, channel, bytes, .Unreliable)  // or .Sequenced: only the newest matters
s, err := stream_open(&e, c)                      // either end, at any time
n, err := stream_write(&e, s, bytes)              // takes what fits; a .Stream event says there is room
n, end, err := stream_read(&e, s, buffer)         // end: the other end finished and all was read
stream_finish(&e, s); stream_reset(&e, s, code)   // half-close; abort both directions
stream_send_message(&e, s, bytes); stream_read_message(&e, s, buffer)
```

- **Events:** `Connected` (peer key, claim), `Disconnected` (reason, code, delivered), `Message`,
  `Opened`, `Stream` (read or write again) and `Reset`.
- **Closing:** when either end disconnects, neither accepts more to write, and what both had accepted
  still goes and can be read. `Closed` means that every byte of both arrived. Any other reason is a
  failure, and `delivered` says whether this end's bytes did: `Timeout` (12 s without an answer),
  `Forgotten` (it restarted, noticed in about a second), `Incomplete` (nobody read for 12 s),
  `Aborted`. When the path died, not delivered means not known: the last bytes may have arrived and
  their acknowledgement not. What arrived can be read until nobody reads for 12 s: then `Expired`.
- **Connecting:** an attempt ends in `Connect_Timeout`, `Unauthorized`, `Protocol`, `Full`, `Absent`
  or `No_Path`. A listener is silent to who lacks its public key, so a caller's text for
  `Connect_Timeout` should name both causes: it is not running or not reachable, or its key changed.
- **Handshakes:** Noise IK against a pinned key. With `endpoint_invite(&e, secret)` on one end and
  `secret` in the connect, Noise NKpsk0. `check(peer, claim)` judges a key the handshake proved, and
  its verdict comes back sealed in the one answer: `Connected` always means accepted. It must only
  decide, as a copied handshake can call it again. The accepting end hears `Connected`, and takes
  data, once the client proved it is no copy. A claim is up to 512 bytes.
- **Flow control and memory:** a reader that stops holds back its stream only. Each stream can always
  hold `stream_bytes` (32 KiB) each way. Those read as fast as the path brings them grow into the rest
  of `peer_bytes` (20 MiB), the most that one peer can make this end hold in all. A caller that has not
  proved its key costs nothing, and a copied handshake 7 KiB for 5 s.
- **Introduction:** a coordinator is an endpoint with `coordinator = true` that both peers connect to.
  `connection_advertise` gives it the LAN, mapped (`mapping_start`) and IPv6 addresses. Naming its
  connection in a connect makes it send each peer the other's addresses, and both open their NAT.
  `stats.observed` is the address the other end sees, which replaces a UDP echo.
- **Extension** is the boundary for replication: `write`, `read` and `resolved` add bytes to the
  datagrams of a connection and hear which arrived.

## Sources

| From | What |
| --- | --- |
| Mirai `net/` | Datagram format, acknowledgements, loss detection, roaming, cookies, rekeying, sockets, port mapping, simulator, conditioner |
| Eco | Streams, coordinator, capability-sized claims, idle sessions |
| `core:` | Noise (`crypto/noise`), AEGIS-128L, HKDF, containers |
| Published | BBR congestion control, in place of `net/`'s additive growth |

Left in Mirai: objects, clocks, scope, matches, tickets, invitation codes, the frame queues between
its threads and relay nodes. Dropped from `net/`: channels configured in advance, connecting without
a known key, data in the first datagram and the bit stream.

## Deleted when Eco is ported

`wire`, `pacing`, `portmap` and `bulk*`, KCP, and the session halves of `client`, `server` and `relay`.
