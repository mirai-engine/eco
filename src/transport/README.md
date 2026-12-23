# Transport

One UDP transport for Eco, Kai and Mirai's multiplayer. The package imports only `core:`. One thread
owns an `Endpoint`, which both accepts and opens connections on one socket. Nothing blocks.

## API

```odin
endpoint_init(&e, {transport = udp_transport(&udp), protocol = "eco 4", identity = key,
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
  `Connect_Timeout` should name the causes: it is not running or not reachable, its key changed, or
  the invitation is used or over.
- **Handshakes:** Noise IK against a pinned key. `check(peer, claim)` judges a key the handshake
  proved, and its verdict comes back sealed in the one answer: `Connected` always means accepted. The
  accepting end asks it again once the client proved it is no copy. It must only decide. A claim is up
  to 512 bytes. An empty one may be an introduction (below).
- **Post-quantum keys:** under the keys of Noise the two exchange a secret with ML-KEM-768 and mix it
  into the keys of both directions before anything of the application goes. It takes one round trip
  when connecting and nothing later: the opener hears `Connected` after two, or three when it was asked
  for a cookie. Nothing goes earlier, as what comes before the proof could be a copy. It keeps what
  is recorded today from who breaks X25519 later. Who the ends are still rests on X25519.
- **Ed25519 identities:** an application that knows its users by such keys puts `identity_sign(seed,
  endpoint_key, protocol)` in front of its claim, once made and used for every connect.
  `identity_verify(claim, peer, protocol)` gives `check` the key that vouches for `peer`, and the rest.
- **Invitations:** with `endpoint_invite(&e, secret, seconds)` on one end and `secret` in the connect,
  Noise NKpsk0. It brings one connection, and the one that connects hears it when nobody else can take
  it any more.
- **Flow control and memory:** a reader that stops holds back its stream only. Each stream can always
  hold `stream_bytes` (32 KiB) each way. Those read as fast as the path brings them grow into the rest
  of `peer_bytes` (20 MiB), the most that one connection can make this end hold in all, and one key
  has `max_per_key` (8) of them. A caller that has not proved its key costs nothing, and a copied
  handshake 7 KiB for 5 s.
- **Out of memory:** an allocation that fails ends the process, in the whole package. Only the thread of
  `mapping_start` cannot promise it: it uses the allocator of the context, and says `false` or
  `Unavailable`.
- **Moving:** a connection follows its other end to a new address once that end answered there. When the
  other end is behind a NAT, which drops what comes from a new address, the end that gets no answers asks
  the coordinator with its second probe, and the two find each other within a second. Any connection to
  that peer is found so, also one made without the coordinator, as long as each end has a connection to
  it: the opener names its own with `coordinator` in the connect or later with `connection_coordinator`,
  the other with `connection_advertise`.
- **Relay:** with `relay = {enabled = true}` a coordinator also passes on the datagrams of two peers it
  introduced, when nothing gets through between them. An attempt goes by it after 0.6 s, a connection with
  its third unanswered probe. `stats.relayed` says so, and `stats.address` is then the coordinator's. Every
  5 s the two look for a direct path, which takes over as soon as it is proven. The datagrams stay sealed
  between the two and have 9 bytes more, 1209 at most. `rate` (64 KiB/s for a pair, each way), `burst`
  (256 KiB) and `total` (512 KiB/s) are limits of the coordinator; the peers hear the rate and send at
  85% of it, so nothing waits in a queue. What is worth sending that way is for the application to say.
- **A change of network:** `endpoint_network_changed(&e, &mapping)` asks on every connection at once, tells
  the coordinators the addresses again and has the router map the port anew. An application calls it when
  the address of the machine changes or it wakes up. A silent connection otherwise notices with its next
  question, up to `keepalive` later, and nothing can reach it behind its new address before.
- **Introduction:** a coordinator is an endpoint with `coordinator = true` that both peers connect to.
  `connection_advertise` gives it the LAN, mapped (`mapping_start`) and IPv6 addresses, or none, and
  lets it introduce others to this end: a listener has to call it. Naming its connection in a connect
  makes it ask the other peer, whose `check` hears the key with an empty claim. If it agrees, each gets
  the addresses of the other, and both open their NAT. If not, it is `Absent`. While an invitation is
  open, it agrees to everybody.
  `stats.observed` is the address the other end sees, which replaces a UDP echo.
- **Extension** is the boundary for replication: `write`, `read` and `resolved` add bytes to the
  datagrams of a connection and hear which arrived.

## What the application has to do

- **Check `event.peer` before serving a stream.** Every connection may open streams, also one that this
  end opened itself, such as the one to a coordinator.
- **Claims are not secret for ever.** Who records a handshake and later gets the accepting end's private
  key, or breaks X25519, reads its claim. Everything after the handshake stays closed to them. Put nothing in a claim
  that is still worth something then.
- **An invitation needs a random secret of 32 bytes,** never six digits: anybody with the public key may
  try, 200 times a second in all. Wrong tries do not end an invitation, or they could end each one.
- **A recorded handshake or Check breaks the silence.** Who recorded one and sends it again gets an
  answer, and so learns that the listener is still there, but no connection. Telling an old one from
  a new one would take a clock that both ends agree on, or a memory of all that ever came.
- **Bytes are wiped** from streams, waiting messages and claims when their memory is given back. What a
  datagram brought stays in the receive buffers until others come, or `endpoint_destroy`.
- **A relayed connection moves to any direct address that proves itself,** also when the relay has brought newer
  datagrams. So somebody on the path who copies them, arrives first and passes the proof on becomes that
  path. They still read and change nothing, and when they drop what comes the relay takes over again.
- Somebody who can hold back datagrams on the path can end a connection. So can one who copies them from
  the first of the handshake on, always arrives first and passes the answer on: the connection then ends,
  and nothing else happens. Who only adds datagrams later ends nothing.

## Sources

| From | What |
| --- | --- |
| Mirai `net/` | Datagram format, acknowledgements, loss detection, roaming, cookies, rekeying, sockets, port mapping, simulator, conditioner |
| Eco | Streams, coordinator, capability-sized claims, idle sessions |
| `core:` | Noise (`crypto/noise`), ML-KEM-768, Ed25519, AEGIS-128L, HKDF, containers |
| Published | BBR congestion control, in place of `net/`'s additive growth |

Left in Mirai: objects, clocks, scope, matches, tickets, invitation codes, the frame queues between
its threads and relay nodes. Dropped from `net/`: channels configured in advance, connecting without
a known key, data in the first datagram and the bit stream.
