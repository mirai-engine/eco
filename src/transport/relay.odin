package transport

import "core:crypto"
import "core:encoding/endian"

// Two peers that a coordinator introduced, and between whom nothing gets through, send to each other by way
// of it: each datagram as it is, behind a header with the token of the pair. The coordinator passes on what
// comes from the address of one to that of the other. It has no key of theirs and sees what anybody on the
// path would see.
//
// For the rest of the package that way is an address like any other, of the kind Relay. It names the
// connection to the coordinator, whose address may change, and the token. A handshake goes over it and a
// connection moves to it as to any address, with these differences:
//
//   - An attempt uses it when the direct ones had RELAY_AFTER, and a connection with its third unanswered probe.
//   - While it is used, the opener asks for the other end again each RELAY_UPGRADE, and both try to get through.
//   - A direct address that was proven takes its place, also when the relay has brought newer datagrams, and
//     as long as something came by it in the last RELAY_HOLD nothing that still comes by the relay leads back.
//
// The coordinator allows each pair so many bytes per second each way, and all of them together so many. The
// two ends hear the rate with the introduction and send a little less, so that nothing waits or is dropped.

RELAY_HEADER :: HEADER_BYTES // with the token in the place of the ConnID
// The largest datagram there is: one of PACKET_BYTES by way of a coordinator, still under the IPv6 minimum MTU.
DATAGRAM_BYTES :: PACKET_BYTES+RELAY_HEADER
#assert(DATAGRAM_BYTES <= 1280-40-8)

@(private) RELAY_PAIRS :: 256
@(private) RELAY_UNUSED :: 60.0 // seconds after which a pair gives way to another
@(private) RELAY_AFTER :: 0.6
@(private) RELAY_PROBES :: 3
@(private) RELAY_UPGRADE :: 5.0
@(private) RELAY_FIRST_UPGRADE :: 1.0
@(private) RELAY_HOLD :: 1.0
@(private) RELAY_SHARE :: 0.85 // of the rate that data takes: headers, acknowledgements and probes need some

// In bytes per second, and burst in bytes. Zero is the value named here.
Relay_Desc :: struct {
    enabled: bool,
    rate: int,  // of a pair each way; 64 KiB
    burst: int, // that a pair may send at once each way, and all together; 256 KiB
    total: int, // of all pairs, both ways; 512 KiB
    // In bytes of a day of 24 hours; zero is no limit. What is over goes nowhere, and no new pair is made.
    day: int, // of all pairs
    address_day: int, // of what comes from one IP address, or IPv6 network
}

@(private) RELAY_DAY :: 24*60*60.0
@(private) RELAY_DAY_ADDRESSES :: 1 << 14

@(private)
Relay_Day :: struct {
    began: f64,
    used: int,
    addresses: map[Address]int,
}

@(private)
Bucket :: struct { tokens, time: f64 }

@(private)
Relay_Pair :: struct {
    token: u64, // its place in the low 16 bits; zero is free
    ends: [2]Connection,
    used: f64,
    ways: [2]Bucket, // from each end
}

@(private)
relay_init :: proc(e: ^Endpoint) -> bool {
    r := &e.desc.relay
    if !r.enabled { return true }
    if r.rate == 0 { r.rate = 64 << 10 }
    if r.burst == 0 { r.burst = 256 << 10 }
    if r.total == 0 { r.total = 512 << 10 }
    if !e.desc.coordinator || r.rate < 0 || r.rate > int(max(u32)) || r.burst < DATAGRAM_BYTES || r.total < 0 || r.day < 0 || r.address_day < 0 { return false }
    e.relay_total.tokens = f64(r.burst)
    return true
}

@(private)
bucket_fill :: proc(b: ^Bucket, now: f64, rate, burst: int) {
    b^ = {min(b.tokens+(now-b.time)*f64(rate), f64(burst)), now}
}

// Whether this many bytes more from the address stay under the limits of the day.
@(private)
relay_day_allows :: proc(e: ^Endpoint, from: Address, size: int) -> bool {
    d, r := &e.relay_day, e.desc.relay
    if e.now-d.began >= RELAY_DAY { d.began, d.used = e.now, 0; clear(&d.addresses) }
    if r.day != 0 && d.used+size > r.day { return false }
    if r.address_day == 0 { return true }
    network := address_network(from)
    used, known := d.addresses[network]
    return used+size <= r.address_day && (known || len(d.addresses) < RELAY_DAY_ADDRESSES)
}

@(private)
relay_day_spend :: proc(e: ^Endpoint, from: Address, size: int) {
    e.relay_day.used += size
    if e.desc.relay.address_day == 0 { return }
    e.relay_day.addresses.allocator = e.allocator
    e.relay_day.addresses[address_network(from)] += size
}

// The token of two peers that agreed to be introduced. Asking again brings the same one, with what it has spent.
// Zero: there is no relay here, or no room.
@(private)
relay_pair :: proc(e: ^Endpoint, p, q: ^Peer) -> u64 {
    ends := [2]Connection{peer_handle(p), peer_handle(q)}
    free: ^Relay_Pair
    index, near := 0, 0
    for &pair, i in e.relays {
        if pair.token != 0 && (pair.ends == ends || pair.ends == {ends[1], ends[0]}) { pair.used = e.now; return pair.token }
        gone := pair.token == 0 || e.now-pair.used > RELAY_UNUSED || peer_from(e, pair.ends[0]) == nil || peer_from(e, pair.ends[1]) == nil
        if gone { if free == nil { free, index = &pair, i }; continue }
        for end in pair.ends { if a := address_network(peer_from(e, end).address); a == address_network(p.address) || a == address_network(q.address) { near += 1; break } }
    }
    // One address leaves nearly all the places to the others.
    if free == nil || near >= len(e.relays)/16 || !relay_day_allows(e, p.address, 1) || !relay_day_allows(e, q.address, 1) { return 0 }
    full := Bucket{f64(e.desc.relay.burst), e.now}
    free^ = {ends = ends, used = e.now, ways = {full, full}}
    crypto.rand_bytes(([^]u8)(&free.token)[:8])
    free.token = free.token &~ (0xffff | 1 << 63) | 1 << 62 | u64(index) // positive, and never zero
    return free.token
}

// False: it is of no pair here.
@(private)
relay_forward :: proc(e: ^Endpoint, bytes: []u8, token: u64, from: Address) -> bool {
    index := int(token & 0xffff)
    if index >= len(e.relays) || token == 0 || e.relays[index].token != token { return false }
    pair := &e.relays[index]
    ends := [2]^Peer{peer_from(e, pair.ends[0]), peer_from(e, pair.ends[1])}
    if ends[0] == nil || ends[1] == nil { pair^ = {}; return false }
    // An end that moved is heard again once its own connection has followed it.
    way := 0 if from == ends[0].address else 1
    if from != ends[way].address { return false }
    r, size := e.desc.relay, f64(len(bytes))
    bucket_fill(&pair.ways[way], e.now, r.rate, r.burst)
    bucket_fill(&e.relay_total, e.now, r.total, r.burst)
    if pair.ways[way].tokens < size || e.relay_total.tokens < size || !relay_day_allows(e, from, len(bytes)) { e.stats.relay_dropped += 1; return true }
    pair.ways[way].tokens -= size
    e.relay_total.tokens -= size
    relay_day_spend(e, from, len(bytes))
    pair.used = e.now
    e.stats.relayed += u64(len(bytes))
    send_copy(e, ends[1-way].address, bytes)
    return true
}

@(private)
relay_receive :: proc(e: ^Endpoint, bytes: []u8, from: Address) {
    // One in another is nobody's.
    if len(bytes) >= RELAY_HEADER+HEADER_BYTES && len(bytes) <= DATAGRAM_BYTES && from.kind != .Relay &&
       endian.unchecked_get_u64le(bytes[8:]) == u64(Packet.Relay) && Packet(bytes[RELAY_HEADER+8]) != .Relay {
        token := endian.unchecked_get_u64le(bytes)
        if relay_forward(e, bytes, token, from) { return }
        for slot in e.slots {
            c := slot.peer
            if c == nil || c.state != .Connected || c.relay_rate == 0 || c.address != from { continue }
            packet_receive(e, bytes[RELAY_HEADER:], relay_address(c, token))
            return
        }
    }
    e.stats.invalid += 1
}

@(private)
relay_address :: proc(coordinator: ^Peer, token: u64) -> (address: Address) {
    address = {kind = .Relay, port = u16(coordinator.index), zone = coordinator.generation}
    endian.unchecked_put_u64le(address.ip[:], token)
    return
}

// The connection that this address leads through, if it is a relay and there is one.
@(private)
relay_coordinator :: proc(e: ^Endpoint, address: Address) -> ^Peer {
    if address.kind != .Relay { return nil }
    c := peer_from(e, Connection(u64(address.zone) << 32 | u64(address.port)))
    return c if c != nil && c.state == .Connected && c.address.kind != .Relay else nil
}

// Moves a datagram of the buffer behind the header, and says where it goes. .None: nowhere.
@(private)
relay_wrap :: proc(e: ^Endpoint, to: Address, size: int) -> (Address, int) {
    c := relay_coordinator(e, to)
    if c == nil { return {}, 0 }
    ip, out := to.ip, outgoing(e)
    copy(out[RELAY_HEADER:], out[:size])
    header_write(out, endian.unchecked_get_u64le(ip[:]), .Relay)
    return c.address, size+RELAY_HEADER
}

// Bytes per second that the connection may send now.
@(private)
pace :: proc(p: ^Peer) -> f64 {
    c := relay_coordinator(p.endpoint, p.address)
    return p.congestion.rate if c == nil else min(p.congestion.rate, RELAY_SHARE*c.relay_rate)
}

// When the opener looks for a direct path again.
@(private)
upgrade_due :: proc(p: ^Peer) -> f64 { return p.upgrade_at if p.opened && p.address.kind == .Relay else max(f64) }
