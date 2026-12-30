package transport

import "base:runtime"
import "core:crypto"
import "core:math"
import "core:slice"

// Slot in the low half, generation in the high one. Zero is none.
Connection :: distinct u64

Error :: enum u8 {
    None,
    Invalid,   // an argument out of range
    Gone,      // the connection or stream ended or is closing, or is not connected yet
    Expired,   // the connection ended and nobody read what it had brought for Endpoint_Desc.timeout
    Full,      // no room now
    Too_Large,
}

Disconnect_Reason :: enum u8 {
    None,
    Closed,          // one end left, with its code
    // Failures. Event.delivered says whether all this end had accepted was acknowledged before, as it does of Closed.
    Timeout,         // the other end stopped answering, or it restarted and does not know the connection
    Incomplete,      // while closing, what this end had accepted found no reader for too long
    Protocol_Error,  // the other end sent what cannot be parsed or breaks the rules
    // Of an attempt to connect. Who is refused hears nothing, as does who has a wrong key, speaks another protocol or
    // finds the other end full.
    Connect_Timeout, // nobody answered
    Absent,          // nor did the coordinator say where the peer is: it is not there, or does not want to be found
    No_Path,         // the coordinator introduced the peer, and nothing gets through to it, or it refused
}

Event_Kind :: enum u8 {
    Connected,    // peer; at the accepting end, data is the claim
    Disconnected, // reason, code, delivered; what its streams brought can still be read
    Message,      // channel, data
    Opened,       // stream: the other end opened it
    Stream,       // stream: there is more to read, its end, or room to write
    Reset,        // stream, code: the other end aborted it, and it is gone
}

Event :: struct {
    kind: Event_Kind,
    channel: u8,
    reason: Disconnect_Reason,
    delivered: bool, // the other application could read all that this end accepted
    code: u32,
    connection: Connection,
    stream: Stream,
    peer: Key,
    data: []u8, // until the next update
}

Endpoint_Desc :: struct {
    transport: Transport,
    protocol: string,     // the application and its version, at most PROTOCOL_BYTES: both ends must have the same
    reserved: string,     // what datagrams of the application on the same socket start with, which none for this end does
    identity: Key_Pair,   // needed to accept, and to connect without an invitation
    authorize: Authorize, // who may connect; without it nobody
    coordinator: bool,    // introduces the peers connected to it to each other
    relay: Relay_Desc,    // and carries what they send when nothing gets through between them
    max_connections: int, // 64
    max_per_key: int,     // of those, how many who connects may have with the same key; 8
    max_per_address: int, // and with the same IP address, or IPv6 network; no limit
    max_streams: int,     // that each end of a connection may have open; 32
    // What a stream may always hold each way, whatever others do, and so the largest message with two times
    // MESSAGE_HEAD. A power of two from 4 KiB; 32 KiB.
    stream_bytes: int,
    // The most that one peer can make this end hold, all told. Streams that are read as fast as the path
    // brings them grow into what the others are not promised; 20 MiB, with which one alone reaches 8.
    peer_bytes: int,
    timeout: f64,         // seconds without an answer, or closing without progress, that end a connection; 12
    connect_timeout: f64, // 5
    keepalive: f64,       // seconds of silence after which a connection without streams asks for an answer; 10
    allocator: runtime.Allocator, // that of the context; when it has no memory the process ends
}

Endpoint_Stats :: struct {
    connections: int,
    invalid: u64,  // datagrams that were not authentic or made no sense
    deferred: u64, // handshakes put off for coming too fast
    relayed: u64,  // bytes passed on between peers
    relay_dropped: u64, // datagrams between peers over their limit
}

Connection_Stats :: struct {
    address: Address, // the other end's, or the coordinator's when relayed
    relayed: bool, // it goes by way of the coordinator, slowly, until a direct path is found
    rtt: f64,  // seconds
    rate: f64, // bytes per second the connection may send
    unacknowledged: int, // bytes written to streams that the other end has not confirmed
    bytes_sent, bytes_received, bytes_resent: u64,
    packets_sent, packets_received, packets_lost, packets_repeated: u64,
}

PROTOCOL_BYTES :: 64

@(private) BATCH :: 64
@(private) RECEIVE_LIMIT :: 256 // datagrams an update takes before it sends

@(private)
Slot :: struct {
    peer: ^Peer,
    generation: u32,
    expired: u32, // the last generation of which something was not read in time
}

@(private)
Invitation :: struct {
    secret: Key, // zero without one
    id: u32,     // of the last one there was
    seconds, expires: f64, // seconds counts from the next update
}

Endpoint :: struct {
    desc: Endpoint_Desc,
    memory, allocator: runtime.Allocator, // that of desc, and the one that ends the process without it
    now: f64,
    updates: u64,
    ids: map[u64]^Peer, // by the ConnID at this end
    partials: [PARTIALS]^Partial,
    invitation: Invitation,
    guard: Guard,
    relays: []Relay_Pair,
    relay_total: Bucket,
    relay_day: Relay_Day,
    slots: []Slot,
    events: [dynamic]Event,
    claims: [dynamic][]u8, // of the events
    stats: Endpoint_Stats,
    received: int, // datagrams, by the last update
    incoming: [][DATAGRAM_BYTES]u8,
    outgoing: [][DATAGRAM_BYTES]u8,
    batch: [BATCH]Datagram,
    batch_count: int,
}

// False: a field of desc is out of range. The endpoint must stay where it is.
endpoint_init :: proc(e: ^Endpoint, desc: Endpoint_Desc) -> bool {
    e^ = {desc = desc}
    d := &e.desc
    if d.max_connections == 0 { d.max_connections = 64 }
    if d.max_per_key == 0 { d.max_per_key = 8 }
    if d.max_streams == 0 { d.max_streams = 32 }
    if d.stream_bytes == 0 { d.stream_bytes = 32 << 10 }
    if d.peer_bytes == 0 { d.peer_bytes = 20 << 20 }
    if d.timeout == 0 { d.timeout = 12 }
    if d.connect_timeout == 0 { d.connect_timeout = 5 }
    if d.keepalive == 0 { d.keepalive = 10 }
    if d.transport.send == nil || len(d.protocol) > PROTOCOL_BYTES || d.max_connections < 0 || d.max_connections > 1 << 16 || d.max_per_key < 0 || d.max_per_address < 0 ||
       d.max_streams < 0 || d.max_streams > 1 << 16 || d.stream_bytes < 4 << 10 || d.stream_bytes > 1 << 28 ||
       !math.is_power_of_two(d.stream_bytes) || peer_pool(d) < 0 ||
       !(d.timeout > 0) || !(d.connect_timeout > 0) || !(d.keepalive > 0) ||
       d.authorize.check != nil && d.identity == {} || !relay_init(e) { return false }
    e.memory = d.allocator if d.allocator.procedure != nil else context.allocator
    e.allocator = {ending_allocator, &e.memory}
    crypto.rand_bytes(e.guard.secret[:])
    e.guard.mac = mac_key(d.identity.public)
    e.guard.tokens = HANDSHAKE_BURST
    e.slots = make([]Slot, d.max_connections, e.allocator)
    if d.relay.enabled { e.relays = make([]Relay_Pair, max(RELAY_PAIRS, d.max_connections/4), e.allocator) }
    e.incoming = make([][DATAGRAM_BYTES]u8, RECEIVE_LIMIT, e.allocator)
    e.outgoing = make([][DATAGRAM_BYTES]u8, BATCH, e.allocator)
    e.events.allocator, e.claims.allocator, e.ids.allocator = e.allocator, e.allocator, e.allocator
    return true
}

// The one rule for memory: an allocation that fails ends the process. What a peer can make this end hold
// has limits, so it is the program or the machine that ran out, and nothing here goes on half done.
@(private)
ending_allocator :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
    memory := (^runtime.Allocator)(data)
    bytes, err := memory.procedure(memory.data, mode, size, alignment, old, old_size, loc)
    if err == .Out_Of_Memory { panic("transport: out of memory", loc) }
    return bytes, err
}

// Gives up every connection at once: the other ends hear Closed. To end in order, disconnect them and
// update until their Disconnected events.
endpoint_destroy :: proc(e: ^Endpoint) {
    for slot in e.slots {
        if slot.peer == nil { continue }
        if slot.peer.state == .Connected || slot.peer.state == .Closing || slot.peer.close_due { close_send(slot.peer) }
        peer_free(slot.peer)
    }
    transport_flush(e)
    events_clear(e)
    for partial in e.partials { if partial != nil { partial_free(e, partial) } }
    delete(e.ids)
    delete(e.events)
    delete(e.claims)
    delete(e.slots, e.allocator)
    delete(e.relays, e.allocator)
    delete(e.relay_day.addresses)
    wipe(slice.to_bytes(e.incoming), e.allocator)
    wipe(slice.to_bytes(e.outgoing), e.allocator)
    crypto.zero_explicit(e, size_of(Endpoint))
}

// What the streams of a peer may grow into, after what each is promised both ways and the rest: about
// 270 KiB of what is in flight, messages that wait, and the bookkeeping of gaps and losses.
@(private)
peer_pool :: proc(d: ^Endpoint_Desc) -> int {
    OTHER :: 1 << 20
    return d.peer_bytes-OTHER-4*d.max_streams*d.stream_bytes
}

@(private)
events_clear :: proc(e: ^Endpoint) {
    clear(&e.events)
    for claim in e.claims { wipe(claim, e.allocator) }
    clear(&e.claims)
}

// Frees what held bytes of the applications, and leaves none behind.
@(private)
wipe :: proc(bytes: []u8, allocator: runtime.Allocator) {
    crypto.zero_explicit(raw_data(bytes), len(bytes))
    delete(bytes, allocator)
}

// One connection may come from whoever knows the secret and the public key of this endpoint, without a
// known identity. The invitation ends with it, after the seconds, or with the next call; zero only ends
// the one there is. The connection made with it goes on. The secret has to be random, as from key_pair:
// this end tries up to HANDSHAKE_RATE a second for whoever knows its public key, so six digits do not hold.
// There is no limit of wrong tries that would end the invitation, since anybody could use it up.
endpoint_invite :: proc(e: ^Endpoint, secret: Key, seconds := 300.0) {
    e.invitation = {secret = secret, id = max(e.invitation.id+1, 1), seconds = seconds}
}

// Receives, reports and sends. now is in seconds and does not go back.
endpoint_update :: proc(e: ^Endpoint, now: f64) -> []Event {
    e.now = max(e.now, now)
    e.updates += 1
    events_clear(e)
    if i := &e.invitation; i.secret != {} {
        if i.seconds > 0 { i.expires, i.seconds = e.now+i.seconds, 0 }
        if e.now >= i.expires { endpoint_invite(e, {}) }
    }
    received := 0
    for received < RECEIVE_LIMIT {
        batch: [BATCH]Datagram
        for &datagram, i in batch { datagram.bytes = e.incoming[received+i][:] }
        count := e.desc.transport.receive(e.desc.transport.data, batch[:])
        for datagram in batch[:count] { packet_receive(e, datagram.bytes, datagram.address) }
        received += count
        if count < len(batch) { break }
    }
    e.received = received
    e.stats.connections = 0
    partials_expire(e)
    for slot in e.slots {
        if slot.peer == nil || !peer_service(slot.peer) { continue }
        if slot.peer.state == .Connected || slot.peer.state == .Closing { e.stats.connections += 1 }
        peer_send(slot.peer)
    }
    transport_flush(e)
    return e.events[:]
}

// Seconds after the last update until the next one has something to do, unless a datagram comes
// first. Zero after writing something that may go now.
endpoint_due :: proc(e: ^Endpoint) -> f64 {
    if e.received == RECEIVE_LIMIT || e.batch_count > 0 { return 0 }
    due := e.now+e.desc.keepalive
    for slot in e.slots { if slot.peer != nil { due = min(due, peer_due(slot.peer)) } }
    return max(due-e.now, 0)
}

// The network of this computer is another one, or came back. Without this a connection notices by itself
// once it gets no answers, which takes a silent one up to Endpoint_Desc.keepalive. This asks on every
// connection at once, tells the coordinators the addresses again, and has the router map the port anew. If
// the addresses themselves changed, follow it with connection_advertise.
endpoint_network_changed :: proc(e: ^Endpoint, mapping: ^Port_Mapping = nil) {
    if mapping != nil { mapping_restart(mapping) }
    for slot in e.slots {
        p := slot.peer
        if p == nil || p.state != .Connected && p.state != .Closing { continue }
        p.ping, p.quiet, p.probes = true, QUIET, 0
        p.addresses_due ||= p.introduces
        reconnect_ask(p)
    }
}

// Closes a connection in order. No more can be written from now on; what was still goes, and once it is all
// acknowledged the other end hears of it. What that one has not sent by then is lost, so an application that wants
// it finishes its streams first. A Disconnected event brings the outcome.
endpoint_disconnect :: proc(e: ^Endpoint, c: Connection, code: u32 = 0) -> Error {
    p := peer_from(e, c)
    if p == nil || p.state != .Connected { return .Gone }
    p.code = code
    peer_leave(p)
    return nil
}

// Gives up a connection or an attempt at once, or what is left to read of one that ended. The handle is
// void and there is no event.
endpoint_abort :: proc(e: ^Endpoint, c: Connection, code: u32 = 0) -> Error {
    p := peer_from(e, c)
    if p == nil { return .Gone }
    if p.state == .Connected || p.state == .Closing {
        p.code = code
        peer_close(p)
        peer_end(p)
    }
    if !p.lingers { peer_free(p); return nil }
    // It stays to say so until the other end acknowledges it.
    p.void = true
    streams_drop(p)
    return nil
}

connection_stats :: proc(e: ^Endpoint, c: Connection) -> (stats: Connection_Stats, ok: bool) {
    p := peer_from(e, c)
    if p == nil { return }
    stats = p.stats
    stats.address, stats.rtt, stats.rate = p.address, p.rtt, pace(p)
    stats.relayed = p.address.kind == .Relay
    if stats.relayed { c := relay_coordinator(e, p.address); stats.address = c.address if c != nil else {} }
    for _, s in p.streams { stats.unacknowledged += int(s.out.to-s.out.from) }
    return stats, true
}

// Its place among the connections of the endpoint, under max_connections. Another one takes it once this ended.
connection_place :: proc(c: Connection) -> int { return int(u32(c)) }

@(private)
peer_handle :: proc(p: ^Peer) -> Connection { return Connection(u64(p.generation) << 32 | u64(p.index)) }

@(private)
peer_from :: proc(e: ^Endpoint, c: Connection) -> ^Peer {
    index := int(u32(c))
    if index >= len(e.slots) { return nil }
    p := e.slots[index].peer
    return p if p != nil && peer_handle(p) == c && p.state != .Confirming && !p.void else nil
}

// A peer with a handshake in a free slot. When none is free, one gives way that has ended with nothing
// left to read, or else the oldest that waits to be confirmed: copies of old Hellos must not keep
// the slots.
@(private)
peer_make :: proc(e: ^Endpoint) -> ^Peer {
    index, free := slice.linear_search_proc(e.slots, proc(s: Slot) -> bool { return s.peer == nil })
    if !free {
        for slot, i in e.slots {
            if slot.peer.state == .Ended && !peer_unread(slot.peer) { index, free = i, true; break }
            if slot.peer.state != .Confirming { continue }
            if !free || slot.peer.handshake.started < e.slots[index].peer.handshake.started { index, free = i, true }
        }
        if !free { return nil }
        peer_free(e.slots[index].peer)
    }
    slot := &e.slots[index]
    p := new(Peer, e.allocator)
    slot.generation += 1
    slot.peer = p
    p.endpoint, p.index, p.generation = e, u32(index), slot.generation
    p.late_oldest, p.late_next = NOTHING, NOTHING
    p.records.data.allocator, p.messages.allocator, p.ready.allocator, p.streams.allocator = e.allocator, e.allocator, e.allocator, e.allocator
    p.id, p.proven = id_make(e), true
    e.ids[p.id] = p
    p.handshake = new(Handshake, e.allocator)
    p.handshake.started = -1
    p.pool = peer_pool(&e.desc)
    return p
}

// A ConnID for this end to receive: a positive number of 64 bits that is not in use.
@(private)
id_make :: proc(e: ^Endpoint) -> u64 {
    for {
        bytes: [8]u8
        crypto.rand_bytes(bytes[:])
        bytes[7] &= 0x7f
        id := transmute(u64)bytes
        reserved := e.desc.reserved[:min(len(e.desc.reserved), len(bytes))]
        if id != 0 && id not_in e.ids && (reserved == "" || string(bytes[:len(reserved)]) != reserved) { return id }
    }
}

@(private)
packet_receive :: proc(e: ^Endpoint, bytes: []u8, from: Address) {
    packet := Packet(bytes[8]) if len(bytes) >= HEADER_BYTES else Packet(0)
    if len(bytes) > PACKET_BYTES && packet != .Relay { e.stats.invalid += 1; return }
    switch packet {
    case .Data: data_receive(e, bytes, from)
    case .Hello: hello_receive(e, bytes, from)
    case .Retry: retry_receive(e, bytes, from)
    case .Welcome: welcome_receive(e, bytes, from)
    case .Relay: relay_receive(e, bytes, from)
    case .Punch:
    case: e.stats.invalid += 1
    }
}

// The buffer the next datagram is written in.
@(private)
outgoing :: proc(e: ^Endpoint) -> []u8 { return e.outgoing[e.batch_count][:] }

@(private)
transport_send :: proc(e: ^Endpoint, to: Address, size: int) {
    to, size := to, size
    if to.kind == .Relay { to, size = relay_wrap(e, to, size) }
    if size == 0 { return }
    e.batch[e.batch_count] = {to, outgoing(e)[:size]}
    e.batch_count += 1
    if e.batch_count == BATCH { transport_flush(e) }
}

@(private)
transport_flush :: proc(e: ^Endpoint) {
    if e.batch_count > 0 { e.desc.transport.send(e.desc.transport.data, e.batch[:e.batch_count]) }
    e.batch_count = 0
}

@(private)
send_copy :: proc(e: ^Endpoint, to: Address, bytes: []u8) {
    transport_send(e, to, copy(outgoing(e), bytes))
}
