package transport

import "core:crypto"
import "core:crypto/mlkem"
import "core:encoding/endian"
import "core:slice"

// The opener sends the same Hello to every address it was given or a coordinator told it, and the first Welcome that
// opens is the connection. A Hello does not fit in a datagram and goes in parts. Each ends in a seal that takes the
// public key of the accepting end, so who does not know that key does not learn that anyone is there.
//
// The first part goes alone and without a cookie. The accepting end keeps nothing of it and answers a Retry with a
// cookie for that address, which goes back in all the parts. Only then does the accepting end put them together and
// compute with keys. The cookie is no part of what the two agree on, so a forged Retry spoils nothing but its own
// address. Who is not allowed hears nothing.
//
// The accepting end repeats its Welcome to every copy of the Hello from the same address. The opener is connected
// when it opens one, and the accepting end when it opens the first datagram under the keys: a Hello may be a copy.

@(private) HANDSHAKE_INTERVAL :: 0.25
@(private) HANDSHAKE_SLOWER :: 1.0 // from the fifth try on
@(private) CANDIDATES :: 16
@(private) HELLO_HEADER :: HEADER_BYTES+COOKIE_BYTES
@(private) PART_BYTES :: PACKET_BYTES-HELLO_HEADER-MAC_BYTES
@(private) PARTS_MOST :: 3
@(private) PARTIALS :: 64
@(private) PARTIAL_SECONDS :: 3.0
#assert(HELLO_MOST <= PARTS_MOST*PART_BYTES)

// Where the other end may be. Each has a cookie of its own, so one that lies stands in the way of no other.
@(private)
Candidate :: struct {
    address: Address,
    cookie: [COOKIE_BYTES]u8, // zero before the first Retry
}

@(private)
Handshake :: struct {
    started, next: f64, // started is negative until the first update
    claim: [CLAIM_BYTES]u8,
    claim_size: int,
    // Opener
    secret: Key,
    invited: bool,
    noise: Noise,
    ephemeral: Key_Pair,
    seed: [KEM_SEED]u8,
    mac: Key,
    tries: int,
    relay_at: f64, // when it may go by the relay
    candidates: [CANDIDATES]Candidate,
    candidate_count: int,
    nearby: u16,
    given: int, // of the candidates, those the application named; a coordinator named the rest
    introduced: bool, // the coordinator said where the peer is
    asked: bool, // the coordinator, which was connected
    // The Hello without its cookies, or the Welcome.
    message: [max(HELLO_MOST, HEADER_BYTES+WELCOME_BYTES)]u8,
    size: int,
    invitation: u32, // at the accepting end, the one it came with, zero for a key
}

// The parts of a Hello that came with a good cookie.
@(private)
Partial :: struct {
    id: u64,
    address: Address,
    since: f64,
    invited: bool,
    count: int,
    here: bit_set[0..<PARTS_MOST; u8],
    sizes: [PARTS_MOST]int,
    parts: [PARTS_MOST][PART_BYTES]u8,
}

Connect_Desc :: struct {
    peer: Key, // the key the other end must prove
    secret: Key, // of its invitation; zero to prove the identity of this endpoint instead
    claim: []u8, // for its authorize, at most CLAIM_BYTES
    addresses: []Address, // tried all at once
    // The application also sends what goes to them to every address of the network. Then a peer that answers from one
    // there, with this port, is asked too. Zero for none.
    nearby: u16,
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
    if desc.peer == {} || len(desc.claim) > CLAIM_BYTES || desc.secret == {} && e.desc.identity == {} { return 0, .Invalid }
    if desc.coordinator != 0 && peer_from(e, desc.coordinator) == nil { return 0, .Gone }
    p := peer_make(e)
    if p == nil { return 0, .Full }
    p.state, p.opened, p.key = .Connecting, true, desc.peer
    h := p.handshake
    h.secret, h.invited, h.nearby, p.coordinator = desc.secret, desc.secret != {}, desc.nearby, desc.coordinator
    h.claim_size = copy(h.claim[:], desc.claim)
    h.mac = mac_key(p.key)
    for address in desc.addresses { candidate_add(h, address) }
    h.given = h.candidate_count
    if h.candidate_count == 0 && p.coordinator == 0 || !hello_make(p) {
        peer_free(p)
        return 0, .Invalid
    }
    return peer_handle(p), nil
}

@(private)
candidate_add :: proc(h: ^Handshake, address: Address) {
    a := address_normalize(address)
    if a.kind == .None || h.candidate_count == CANDIDATES || candidate_find(h, a) != nil { return }
    h.candidates[h.candidate_count] = {address = a}
    h.candidate_count += 1
}

@(private)
candidate_find :: proc(h: ^Handshake, address: Address) -> ^Candidate {
    for &c in h.candidates[:h.candidate_count] { if c.address == address { return &c } }
    return nil
}

@(private)
hello_make :: proc(p: ^Peer) -> bool {
    e, h := p.endpoint, p.handshake
    h.ephemeral = key_pair()
    crypto.rand_bytes(h.seed[:])
    payload: [SETUP_BYTES+CLAIM_BYTES]u8
    body := Writer{buffer = payload[:]}
    put_setup(&body, e)
    put_bytes(&body, h.claim[:h.claim_size])
    h.noise = noise_begin(h.invited, p.id, e.desc.protocol, p.key)
    w := Writer{buffer = h.message[:]}
    if !hello_write(&h.noise, &w, &e.desc.identity, &h.ephemeral, h.seed[:], &p.key, &h.secret if h.invited else nil, payload[:body.used]) { return false }
    h.size = w.used
    return true
}

@(private)
put_setup :: proc(w: ^Writer, e: ^Endpoint) {
    put_u32(w, u32(e.desc.max_streams))
    put_u32(w, u32(stream_window(&e.desc)))
}

@(private)
take_setup :: proc(r: ^Reader) -> (limits: Limits) {
    limits.streams, limits.window = min(take_u32(r), 1 << 20), u64(take_u32(r))
    return
}

// Without a cookie the first part is enough, as the answer is only a cookie.
@(private)
hello_send :: proc(p: ^Peer, c: ^Candidate) {
    e, h := p.endpoint, p.handshake
    if c.address.kind == .Relay && e.now < h.relay_at { return }
    count := (h.size+PART_BYTES-1)/PART_BYTES
    size := (h.size+count-1)/count
    for part in 0..<(count if c.cookie != {} else 1) {
        w := Writer{buffer = outgoing(e)[:PACKET_BYTES]}
        header_write(w.buffer, p.id, .Hello, u64(part) | u64(count) << 8 | u64(h.invited) << 16)
        w.used = HEADER_BYTES
        put_bytes(&w, c.cookie[:])
        put_bytes(&w, h.message[part*size:min((part+1)*size, h.size)])
        mac := mac_of(&h.mac, w.buffer[:w.used])
        put_bytes(&w, mac[:])
        transport_send(e, c.address, w.used)
    }
}

@(private)
handshake_service :: proc(p: ^Peer) -> bool {
    e, h := p.endpoint, p.handshake
    if h.started < 0 { h.started, h.next = e.now, e.now }
    if e.now-h.started >= e.desc.connect_timeout {
        // The application never heard of one that did not prove itself.
        if p.state == .Confirming { peer_free(p) }
        else { peer_drop(p, .No_Path if h.introduced else .Absent if h.asked else .Connect_Timeout) }
        return false
    }
    if p.opened && e.now >= h.next {
        h.tries += 1
        h.next = e.now+(HANDSHAKE_INTERVAL if h.tries < 5 else HANDSHAKE_SLOWER)
        introduction_ask(p)
        for &c in h.candidates[:h.candidate_count] { hello_send(p, &c) }
    }
    return true
}

@(private)
handshake_due :: proc(p: ^Peer) -> f64 {
    h := p.handshake
    if h.started < 0 { return 0 }
    end := h.started+p.endpoint.desc.connect_timeout
    if !p.opened { return end }
    return min(h.next, end)
}

// Nothing proves a Retry: it only counts from an address that was asked, or may have been.
@(private)
retry_receive :: proc(e: ^Endpoint, bytes: []u8, from: Address) {
    p := e.ids[endian.unchecked_get_u64le(bytes)]
    c := candidate_find(p.handshake, from) if p != nil && p.state == .Connecting else nil
    if c == nil && p != nil && p.state == .Connecting && p.handshake.nearby != 0 && from.port == p.handshake.nearby && address_private(from) {
        candidate_add(p.handshake, from)
        c = candidate_find(p.handshake, from)
    }
    if c == nil || len(bytes) != HELLO_HEADER { e.stats.invalid += 1; return }
    first := c.cookie == {}
    copy(c.cookie[:], bytes[HEADER_BYTES:])
    // Later ones wait their turn, so nobody makes this end send at their pace.
    if first { hello_send(p, c) }
}

@(private)
welcome_receive :: proc(e: ^Endpoint, bytes: []u8, from: Address) {
    p := e.ids[endian.unchecked_get_u64le(bytes)]
    if p == nil || p.state != .Connecting { return } // or a copy of the one that counted
    h := p.handshake
    // A failed read spoils the state, and another Welcome may be the real one.
    state := h.noise
    defer crypto.zero_explicit(&state, size_of(state))
    answer: [ANSWER_BYTES]u8
    if !welcome_read(&state, bytes[HEADER_BYTES:], &e.desc.identity, &h.ephemeral, h.seed[:], h.invited, &answer) { e.stats.invalid += 1; return }
    r := Reader{rest = answer[:]}
    remote := take_u64(&r)
    if remote == 0 || remote >> 63 != 0 { e.stats.invalid += 1; return }
    p.remote, p.limits = remote, take_setup(&r)
    p.secure = secure_make(noise_split(&state), true)
    asked := candidate_find(h, from) != nil
    p.address = from
    peer_begin(p)
    if !asked { p.proven, p.token, p.moved, p.challenge_due, p.path_received = false, token_make(), e.now, true, len(bytes) }
    peer_connected(p, nil)
    p.ping = true // the other end waits for a datagram under the keys
}

@(private)
partial_free :: proc(e: ^Endpoint, partial: ^Partial) {
    crypto.zero_explicit(partial, size_of(Partial))
    free(partial, e.allocator)
}

@(private)
partials_expire :: proc(e: ^Endpoint) {
    for &partial in e.partials {
        if partial != nil && e.now-partial.since >= PARTIAL_SECONDS { partial_free(e, partial); partial = nil }
    }
}

// Where the parts of this Hello go. When there is no place the oldest gives way.
@(private)
partial_place :: proc(e: ^Endpoint, id: u64) -> ^^Partial {
    place := &e.partials[0]
    for &partial in e.partials {
        if partial != nil && partial.id == id { return &partial }
        if partial == nil { if place^ != nil { place = &partial } }
        else if place^ != nil && partial.since < place^.since { place = &partial }
    }
    if place^ != nil { partial_free(e, place^); place^ = nil }
    return place
}

@(private)
hello_receive :: proc(e: ^Endpoint, bytes: []u8, from: Address) {
    g := &e.guard
    if e.desc.authorize.check == nil || len(bytes) < HELLO_HEADER+TAG_BYTES+MAC_BYTES { e.stats.invalid += 1; return }
    id, number := endian.unchecked_get_u64le(bytes), endian.unchecked_get_u64le(bytes[8:]) >> 8
    part, count, how := int(number & 0xff), int(number >> 8 & 0xff), number >> 16
    if id == 0 || id >> 63 != 0 || count < 1 || count > PARTS_MOST || part >= count || how > 1 { e.stats.invalid += 1; return }
    invited := how == 1
    end := len(bytes)-MAC_BYTES
    mac := mac_of(&g.mac, bytes[:end])
    if crypto.compare_constant_time(mac[:], bytes[end:]) != 1 || invited && e.invitation.secret == {} { e.stats.invalid += 1; return }
    slot := u64(e.now/COOKIE_SECONDS)+1
    good, last := cookie_of(g, from, id, slot), cookie_of(g, from, id, slot-1)
    given := bytes[HEADER_BYTES:HELLO_HEADER]
    if crypto.compare_constant_time(good[:], given) != 1 && crypto.compare_constant_time(last[:], given) != 1 {
        // Of who did not prove its address nothing stays here.
        if part != 0 { return }
        w := Writer{buffer = outgoing(e)}
        header_write(w.buffer, id, .Retry)
        w.used = HEADER_BYTES
        put_bytes(&w, good[:])
        #assert(HELLO_HEADER < HELLO_HEADER+TAG_BYTES+MAC_BYTES)
        transport_send(e, from, w.used)
        return
    }
    for s in e.slots {
        p := s.peer
        if p == nil || p.opened || p.remote != id { continue }
        // The Welcome was lost.
        if p.state == .Confirming && p.address == from && part == 0 {
            p.handshake.started = e.now
            send_copy(e, from, p.handshake.message[:p.handshake.size])
        }
        return
    }
    if refused_before(g, id, e.now) { return }
    if failed_spent(g, from, e.now) { e.stats.deferred += 1; return }
    place := partial_place(e, id)
    if place^ == nil { place^ = new_clone(Partial{id = id, address = from, since = e.now, invited = invited, count = count}, e.allocator) }
    partial := place^
    if partial.address != from || partial.count != count || partial.invited != invited { return }
    partial.here += {part}
    partial.sizes[part] = copy(partial.parts[part][:], bytes[HELLO_HEADER:end])
    if card(partial.here) < count { return }
    defer { partial_free(e, partial); place^ = nil }
    if !handshake_allowed(g, e.now) { e.stats.deferred += 1; return }
    // Every exchange costs its address, and who then proves to be no copy gets it back.
    failed_charge(g, from, e.now)
    whole: [PARTS_MOST*PART_BYTES]u8 = ---
    size := 0
    for i in 0..<count { size += copy(whole[size:], partial.parts[i][:partial.sizes[i]]) }
    hello_answer(e, id, whole[:size], from, invited)
}

@(private)
hello_answer :: proc(e: ^Endpoint, id: u64, bytes: []u8, from: Address, invited: bool) {
    state := noise_begin(invited, id, e.desc.protocol, e.desc.identity.public)
    hello: Hello
    defer { crypto.zero_explicit(&state, size_of(state)); crypto.zero_explicit(&hello, size_of(hello)) }
    shared: [mlkem.SHARED_SECRET_SIZE]u8
    defer crypto.zero_explicit(&shared, len(shared))
    ciphertext: [KEM_CIPHERTEXT]u8
    if !hello_read(&state, bytes, &e.desc.identity, &e.invitation.secret if invited else nil, &hello) ||
       !mlkem.encaps(mlkem.Parameters.ML_KEM_768, hello.kem[:], shared[:], ciphertext[:]) {
        // No answer tells a guesser that it guessed wrong.
        e.stats.invalid += 1
        return
    }
    setup := Reader{rest = hello.payload[:hello.payload_size]}
    limits := take_setup(&setup)
    claim := setup.rest
    p: ^Peer
    if a := e.desc.authorize; a.check(a.data, hello.peer, claim) && key_has_room(e, hello.peer) && address_has_room(e, from) { p = peer_make(e) }
    if p == nil { refused_add(&e.guard, id, e.now); return }

    answer: [ANSWER_BYTES]u8
    w := Writer{buffer = answer[:]}
    put_u64(&w, p.id)
    put_setup(&w, e)
    h := p.handshake
    p.state, p.address, p.remote, p.key, p.limits = .Confirming, from, id, hello.peer, limits
    h.started, h.invitation = e.now, e.invitation.id if invited else 0
    h.claim_size = copy(h.claim[:], claim)
    ephemeral := key_pair()
    defer crypto.zero_explicit(&ephemeral, size_of(ephemeral))
    header_write(h.message[:], id, .Welcome)
    w = {buffer = h.message[:], used = HEADER_BYTES}
    if !welcome_write(&state, &w, &ephemeral, &hello, invited, shared[:], ciphertext[:], answer[:]) { peer_free(p); return }
    p.secure = secure_make(noise_split(&state), false)
    h.size = w.used
    send_copy(e, from, h.message[:h.size])
}

// The first datagram under the keys came: the other end is who its handshake says, and not a copy of it. What allowed
// it may have been withdrawn since, and an invitation brings one connection. False: it is gone, and nobody heard of it.
@(private)
handshake_complete :: proc(p: ^Peer) -> bool {
    e, h := p.endpoint, p.handshake
    claim := h.claim[:h.claim_size]
    failed_refund(&e.guard, p.address)
    a := e.desc.authorize
    if h.invitation != 0 && (h.invitation != e.invitation.id || e.invitation.secret == {}) || !a.check(a.data, p.key, claim) ||
       !key_has_room(e, p.key) || !address_has_room(e, p.address) {
        refused_add(&e.guard, p.remote, e.now)
        peer_free(p)
        return false
    }
    if h.invitation != 0 { endpoint_invite(e, {}) }
    kept := slice.clone(claim, e.allocator)
    append(&e.claims, kept)
    peer_begin(p)
    peer_connected(p, kept)
    return true
}

// Whether one more connection may come with this key. Those of an invitation have none, and each was
// invited.
@(private)
key_has_room :: proc(e: ^Endpoint, key: Key) -> bool {
    if key == {} { return true }
    count := 0
    for slot in e.slots {
        p := slot.peer
        if p == nil || p.opened || p.key != key || p.state == .Confirming || p.state == .Ended && !peer_unread(p) { continue }
        count += 1
    }
    return count < e.desc.max_per_key
}

// The same for the address it comes from.
@(private)
address_has_room :: proc(e: ^Endpoint, from: Address) -> bool {
    if e.desc.max_per_address == 0 { return true }
    count := 0
    for slot in e.slots {
        p := slot.peer
        if p == nil || p.opened || p.state == .Confirming || address_network(p.address) != address_network(from) { continue }
        count += 1
    }
    return count < e.desc.max_per_address
}

// From here on it can send and receive.
@(private)
peer_begin :: proc(p: ^Peer) {
    e := p.endpoint
    p.sent = new([SENT_WINDOW]Sent, e.allocator)
    p.counter, p.tail, p.kept = 1, 1, 1
    p.last_receive, p.last_send, p.last_asked, p.token_time, p.direct = e.now, e.now, e.now, e.now, e.now
    p.streams_allowed = u32(e.desc.max_streams)
    p.skip = skip_next(1)
    congestion_init(p)
}

@(private)
peer_connected :: proc(p: ^Peer, claim: []u8) {
    event_push(p, {kind = .Connected, peer = p.key, data = claim})
    p.state, p.quiet, p.upgrade_at = .Connected, QUIET, p.endpoint.now+RELAY_FIRST_UPGRADE
    handshake_free(p)
}
