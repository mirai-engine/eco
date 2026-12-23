package transport

import "core:crypto"
import "core:crypto/noise"
import "core:encoding/endian"
import "core:slice"

// The opener sends the same Initiate to every address it was given or a coordinator told it, each
// HANDSHAKE_INTERVAL, and the first Response that opens is the connection. The accepting end
// answers nothing to an Initiate it cannot open. While it is busy it answers a Retry with a cookie
// for the address, which the next Initiate brings back. Its connection waits, Confirming, for the
// first datagram under its keys, and repeats the Response to every copy of the Initiate until then.

@(private) HANDSHAKE_INTERVAL :: 0.2
@(private) CANDIDATES :: 16

@(private)
Handshake :: struct {
    started, next: f64, // started is negative until the first update
    claim: [CLAIM_BYTES]u8,
    claim_size: int,
    // Opener
    secret: Key,
    invited: bool,
    noise: noise.Handshake_State,
    coordinator: Connection,
    candidates: [CANDIDATES]Address,
    candidate_count: int,
    denied: Disconnect_Reason, // why one refused, should nobody accept
    introduced: bool, // the coordinator said where the peer is
    stamp, cookie: u64,
    retried: bool, // in this interval
    // The Initiate, or the Response at the accepting end; ephemeral is of the Initiate.
    message: [PACKET_BYTES]u8,
    size: int,
    ephemeral: Key,
}

Connect_Desc :: struct {
    peer: Key, // the key the other end must prove
    secret: Key, // of its invitation; zero to prove the identity of this endpoint instead
    claim: []u8, // for its authorize, at most CLAIM_BYTES
    addresses: []Address, // tried all at once
    coordinator: Connection, // asked to introduce the two, over a connection to it
}

@(private)
handshake_free :: proc(p: ^Peer) {
    if p.handshake == nil { return }
    crypto.zero_explicit(p.handshake, size_of(Handshake))
    free(p.handshake, p.endpoint.allocator)
    p.handshake = nil
}

// The connection can be used once a Connected event reports it. A Disconnected one says it failed.
endpoint_connect :: proc(e: ^Endpoint, desc: Connect_Desc) -> (Connection, Error) {
    peer := desc.peer
    if peer == {} || len(desc.claim) > CLAIM_BYTES || desc.secret == {} && e.desc.identity == {} { return 0, .Invalid }
    if desc.coordinator != 0 && peer_from(e, desc.coordinator) == nil { return 0, .Gone }
    p := peer_make(e)
    if p == nil { return 0, .Full }
    p.state, p.opened, p.key = .Connecting, true, peer
    h := p.handshake
    crypto.rand_bytes(([^]u8)(&p.salt)[:8])
    h.secret, h.invited, h.coordinator = desc.secret, desc.secret != {}, desc.coordinator
    h.claim_size = copy(h.claim[:], desc.claim)
    for address in desc.addresses { candidate_add(h, address) }
    if h.candidate_count == 0 && h.coordinator == 0 || !initiate_write(p) {
        peer_free(p)
        return 0, .Invalid
    }
    return peer_handle(p), nil
}

@(private)
candidate_add :: proc(h: ^Handshake, address: Address) {
    a := address_normalize(address)
    if a.kind == .None || h.candidate_count == CANDIDATES || slice.contains(h.candidates[:h.candidate_count], a) { return }
    h.candidates[h.candidate_count] = a
    h.candidate_count += 1
}

// A new Initiate, with the cookie there is and an ephemeral key of its own.
@(private)
initiate_write :: proc(p: ^Peer) -> bool {
    e, h := p.endpoint, p.handshake
    w := Writer{buffer = h.message[:]}
    put_u8(&w, u8(Packet.Invited if h.invited else Packet.Initiate))
    put_u64(&w, p.salt)
    put_u64(&w, e.protocol)
    put_u64(&w, h.stamp)
    put_u64(&w, h.cookie)
    noise.handshake_reset(&h.noise)
    if !noise_begin(&h.noise, true, h.message[:INITIATE_HEADER], &e.desc.identity, &p.key, &h.secret) { return false }
    payload: [SETUP_BYTES+CLAIM_BYTES]u8
    body := Writer{buffer = payload[:]}
    put_setup(&body, p)
    put_bytes(&body, h.claim[:h.claim_size])
    message, status := noise.handshake_write_message(&h.noise, payload[:body.used],
        h.message[w.used:][:KEY_BYTES+(0 if h.invited else KEY_BYTES+TAG_BYTES)+body.used+TAG_BYTES])
    if status != .Handshake_Pending { return false }
    w.used += len(message)
    key := mac_key(p.key)
    mac := mac_of(&key, h.message[:w.used])
    put_bytes(&w, mac[:])
    h.size = w.used
    return true
}

@(private)
put_setup :: proc(w: ^Writer, p: ^Peer) {
    e := p.endpoint
    put_u16(w, u16(p.index))
    put_u32(w, u32(e.desc.stream_bytes))
    put_u32(w, u32(e.desc.max_streams))
}

@(private)
take_setup :: proc(r: ^Reader, p: ^Peer) {
    p.remote = take_u16(r)
    p.limits = {window = u64(take_u32(r)), streams = min(take_u32(r), 1 << 20)}
}

@(private)
initiate_send :: proc(p: ^Peer) {
    h := p.handshake
    for address in h.candidates[:h.candidate_count] { send_copy(p.endpoint, address, h.message[:h.size]) }
}

@(private)
handshake_service :: proc(p: ^Peer) -> bool {
    e, h := p.endpoint, p.handshake
    if h.started < 0 { h.started, h.next = e.now, e.now }
    if e.now-h.started >= e.desc.connect_timeout {
        // The application never heard of one that did not prove itself.
        if p.state == .Confirming { peer_free(p); return false }
        peer_drop(p, h.denied if h.denied != .None else .No_Path if h.introduced else .Connect_Timeout)
        return false
    }
    if p.state == .Connecting && e.now >= h.next {
        h.next = e.now+HANDSHAKE_INTERVAL
        h.retried = false
        introduction_ask(p)
        initiate_send(p)
    }
    return true
}

@(private)
handshake_due :: proc(p: ^Peer) -> f64 {
    h := p.handshake
    if h.started < 0 { return 0 }
    end := h.started+p.endpoint.desc.connect_timeout
    return min(h.next, end) if p.state == .Connecting else end
}

@(private)
handshake_receive :: proc(e: ^Endpoint, packet: Packet, bytes: []u8, from: Address) {
    if packet == .Initiate || packet == .Invited {
        initiate_receive(e, bytes, from)
        return
    }
    if len(bytes) < 9 { e.stats.invalid += 1; return }
    salt := endian.unchecked_get_u64le(bytes[1:])
    for slot in e.slots {
        p := slot.peer
        if p == nil || p.state != .Connecting || p.salt != salt { continue }
        h := p.handshake
        if packet == .Response { response_receive(p, bytes, from); return }
        // Nothing proves these two: they only count from an address that was asked.
        if !slice.contains(h.candidates[:h.candidate_count], from) { break }
        r := Reader{rest = bytes[9:]}
        if packet == .Denied {
            if reason := take_u8(&r); !r.failed && reason <= u8(max(Disconnect_Reason)) { h.denied = Disconnect_Reason(reason) }
            return
        }
        stamp, cookie := take_u64(&r), take_u64(&r)
        if r.failed || h.retried { return }
        h.stamp, h.cookie, h.retried = stamp, cookie, true
        if initiate_write(p) { send_copy(e, from, h.message[:h.size]) }
        return
    }
    e.stats.invalid += 1
}

@(private)
response_receive :: proc(p: ^Peer, bytes: []u8, from: Address) {
    e, h := p.endpoint, p.handshake
    if len(bytes) != RESPONSE_BYTES { e.stats.invalid += 1; return }
    // A failed read spoils the state, and another Response may be the real one.
    state := h.noise
    defer noise.handshake_reset(&state)
    payload: [1+SETUP_BYTES+ADDRESS_BYTES]u8
    _, status := noise.handshake_read_message(&state, bytes[9:], payload[:])
    if status != .Handshake_Complete || !noise_keys(&state, &p.secure, true) { e.stats.invalid += 1; return }
    r := Reader{rest = payload[:]}
    if verdict := take_u8(&r); verdict != 0 {
        peer_drop(p, .Full if Disconnect_Reason(verdict) == .Full else .Unauthorized)
        return
    }
    take_setup(&r, p)
    p.observed = take_address(&r)
    p.address = from
    handshake_free(p)
    if !peer_connected(p, nil) { return }
    p.ping = true // the other end waits for a datagram under the keys
}

@(private)
retry_send :: proc(e: ^Endpoint, to: Address, salt: u64) {
    w := Writer{buffer = outgoing(e)}
    stamp := u64(e.now*1000)+1
    put_u8(&w, u8(Packet.Retry))
    put_u64(&w, salt)
    put_u64(&w, stamp)
    put_u64(&w, address_hash(&e.guard, to, salt, stamp))
    transport_send(e, to, w.used)
}

@(private)
denied_send :: proc(e: ^Endpoint, to: Address, salt: u64, reason: Disconnect_Reason) {
    w := Writer{buffer = outgoing(e)}
    put_u8(&w, u8(Packet.Denied))
    put_u64(&w, salt)
    put_u8(&w, u8(reason))
    transport_send(e, to, w.used)
}

@(private)
initiate_receive :: proc(e: ^Endpoint, bytes: []u8, from: Address) {
    g := &e.guard
    invited := Packet(bytes[0]) == .Invited
    least := INITIATE_LEAST if invited else INITIATE_LEAST+KEY_BYTES+TAG_BYTES
    if e.desc.authorize.check == nil || invited && e.secret == {} || len(bytes) < least || len(bytes) > least+CLAIM_BYTES {
        e.stats.invalid += 1
        return
    }
    body := bytes[:len(bytes)-MAC_BYTES]
    mac := mac_of(&g.mac, body)
    r := Reader{rest = bytes[1:]}
    salt, protocol, stamp, cookie := take_u64(&r), take_u64(&r), take_u64(&r), take_u64(&r)
    // Who does not know the public key of this end does not learn that it is here.
    if crypto.compare_constant_time(mac[:], bytes[len(body):]) != 1 { e.stats.invalid += 1; return }
    if protocol != e.protocol { denied_send(e, from, salt, .Protocol); return }
    ephemeral := (^Key)(&bytes[INITIATE_HEADER])^
    for slot in e.slots {
        p := slot.peer
        if p != nil && p.state == .Confirming && p.handshake.ephemeral == ephemeral {
            send_copy(e, from, p.handshake.message[:p.handshake.size])
            return
        }
    }
    now := u64(e.now*1000)+1
    returned := stamp != 0 && stamp <= now && now-stamp <= COOKIE_SECONDS*1000 && cookie == address_hash(g, from, salt, stamp)
    if e.now < g.busy_until && !returned { retry_send(e, from, salt); return }
    if !handshake_allowed(g, from, e.now) { e.stats.deferred += 1; return }

    state: noise.Handshake_State
    defer noise.handshake_reset(&state)
    payload: [SETUP_BYTES+CLAIM_BYTES]u8
    if !noise_begin(&state, false, bytes[:INITIATE_HEADER], &e.desc.identity, nil, &e.secret) { return }
    plain, status := noise.handshake_read_message(&state, body[INITIATE_HEADER:], payload[:])
    if status != .Handshake_Pending {
        // No answer tells a guesser that it guessed wrong.
        record := failed_record(g, from, e.now)
        record.due = max(record.due, e.now)+FAILED_INTERVAL
        e.stats.invalid += 1
        return
    }
    peer: Key
    if !invited { noise_peer(&state, &peer) }
    setup := Reader{rest = plain}
    claim := plain[SETUP_BYTES:]
    verdict := Disconnect_Reason.None
    p: ^Peer
    if a := e.desc.authorize; !a.check(a.data, peer, claim) {
        verdict = .Unauthorized
    } else {
        p = peer_make(e)
        if p == nil { verdict = .Full }
    }

    answer: [1+SETUP_BYTES+ADDRESS_BYTES]u8
    w := Writer{buffer = answer[:]}
    put_u8(&w, u8(verdict))
    if p != nil {
        put_setup(&w, p)
        put_address(&w, from)
    }
    message: [RESPONSE_BYTES]u8
    w = {buffer = message[:]}
    put_u8(&w, u8(Packet.Response))
    put_u64(&w, salt)
    _, status = noise.handshake_write_message(&state, answer[:], message[w.used:])
    if status != .Handshake_Complete || p != nil && !noise_keys(&state, &p.secure, false) {
        if p != nil { peer_free(p) }
        return
    }
    if p != nil {
        h := p.handshake
        p.state, p.address, p.salt, p.key = .Confirming, from, salt, peer
        take_setup(&setup, p)
        h.started, h.ephemeral = e.now, ephemeral
        h.claim_size = copy(h.claim[:], claim)
        h.size = copy(h.message[:], message[:])
    }
    send_copy(e, from, message[:])
}

// The other end holds the keys: it is who its handshake says, and not a copy of it. False without
// memory for it.
@(private)
handshake_confirm :: proc(p: ^Peer) -> bool {
    e, h := p.endpoint, p.handshake
    claim, _ := slice.clone(h.claim[:h.claim_size], e.allocator)
    append(&e.claims, claim)
    handshake_free(p)
    return peer_connected(p, claim)
}

@(private)
peer_connected :: proc(p: ^Peer, claim: []u8) -> bool {
    e := p.endpoint
    p.sent = new([SENT_WINDOW]Sent, e.allocator)
    if p.sent == nil { peer_free(p); return false }
    p.state, p.quiet = .Connected, QUIET
    p.last_receive, p.last_send, p.last_asked, p.token_time = e.now, e.now, e.now, e.now
    p.streams_allowed = u32(e.desc.max_streams)
    congestion_init(p)
    event_push(p, {kind = .Connected, peer = p.key, data = claim})
    return true
}

// An end that restarted has forgotten its connections, and it says nothing about a datagram it cannot
// open. The opener of a connection that gets no answers sends a Check, which names it. Both this and
// the answer, an Unknown, end in a MAC that takes the public key of the accepting end, so a stranger
// does not learn that anyone is there. Somebody on the path could forge an Unknown: it only ends a
// connection that stays silent.
@(private)
check_send :: proc(e: ^Endpoint, to: Address, packet: Packet, salt: u64, key: Key) {
    key := key
    w := Writer{buffer = outgoing(e)}
    put_u8(&w, u8(packet))
    put_u64(&w, salt)
    mac := mac_of(&key, w.buffer[:w.used])
    put_bytes(&w, mac[:])
    transport_send(e, to, w.used)
}

@(private)
check_receive :: proc(e: ^Endpoint, packet: Packet, bytes: []u8, from: Address) {
    if len(bytes) != 9+MAC_BYTES { e.stats.invalid += 1; return }
    salt := endian.unchecked_get_u64le(bytes[1:])
    named: ^Peer
    for slot in e.slots {
        if p := slot.peer; p != nil && p.salt == salt && p.opened == (packet == .Unknown) { named = p; break }
    }
    if packet == .Unknown && named == nil { return }
    key := e.guard.mac if packet == .Check else mac_key(named.key)
    mac := mac_of(&key, bytes[:9])
    if crypto.compare_constant_time(mac[:], bytes[9:]) != 1 { e.stats.invalid += 1; return }
    if packet == .Check {
        if e.desc.authorize.check != nil && (named == nil || named.state == .Ended && !named.lingers) { check_send(e, from, .Unknown, salt, key) }
        return
    }
    #partial switch named.state {
    case .Ended: named.lingers = false
    case .Connected, .Closing:
        if named.forgotten <= named.last_receive { named.forgotten, named.ping = e.now, true }
    }
}
