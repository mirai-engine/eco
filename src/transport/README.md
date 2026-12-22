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
endpoint_disconnect(&e, c, code)
message_send(&e, c, channel, bytes, .Unreliable)  // or .Sequenced: only the newest matters
s, err := stream_open(&e, c)                      // either end, at any time
n, err := stream_write(&e, s, bytes)              // takes what fits; a .Stream event says there is room
n, end, err := stream_read(&e, s, buffer)         // end: the other end finished and all was read
stream_finish(&e, s); stream_reset(&e, s, code)   // half-close; abort both directions
```

Events: `Connected` (peer key and claim), `Disconnected`, `Message`, `Opened`, `Stream` (read or write
again) and `Reset`. A stream is released once both ends finished and its data was read, or on reset.
Reliable messages are a length and bytes on a stream: `stream_send_message`, `stream_read_message`.

- **Handshakes.** Noise IK against a pinned key. With `endpoint_invite(&e, secret)` on one end and
  `secret` in the connect, Noise NKpsk0. `check(peer, claim)` runs once the client proved it holds its
  keys. No application data is taken before it accepts. A claim is up to 512 bytes.
- **Flow control** is per stream: a reader that stops holds back its stream only.
- **Introduction.** A coordinator is an endpoint with `coordinator = true` that both peers connect to.
  `connection_advertise` gives it the LAN, mapped and IPv6 addresses. Naming its connection in a
  connect makes it send each peer the other's addresses, and both open their NAT. `stats.observed`
  is the address the other end sees, which replaces a UDP echo.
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
