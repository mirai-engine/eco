package transport

import "core:crypto"
import "core:crypto/mlkem"
import "core:crypto/noise"
import "core:encoding/endian"
import "core:slice"

// The opener sends the same Initiate to every address it was given or a coordinator told it, each
// HANDSHAKE_INTERVAL, and the first Response that opens is the connection. The accepting end
// answers nothing to an Initiate it cannot open. When it needs to know that an address is real it
// answers a Retry with a cookie for it, which goes back in a copy of the same Initiate. Its connection
// waits, Confirming, and repeats the Response to every copy of the Initiate from that address until the
// opener has it.
//
// The opener then waits too, Confirming, and sends its ML-KEM key each HANDSHAKE_INTERVAL. Only who has the
// keys of Noise can, so the accepting end now knows that it is no copy, decides for good, and answers. With
// the answer the opener is connected, and the accepting end with the first datagram under the mixed keys.
// To an address that it never asked and a Response came from the opener first sends a cookie, which has to
// come back: the key takes many times the bytes of a Response.
//
// The keys of Noise seal only these. Each part has a nonce of its own, and every copy of it is the same.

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
    seed: [mlkem.DECAPSULATION_KEY_SEED_SIZE]u8,
    relay_at: f64, // when it may go by the relay
    unasked: bool, // the Response came from an address that has yet to be proven
    candidates: [CANDIDATES]Address,
    candidate_count: int,
    given: int, // of the candidates, those the application named; a coordinator named the rest
    denied: Disconnect_Reason, // why one refused, should nobody accept
    introduced: bool, // the coordinator said where the peer is
    retried: bit_set[0..<CANDIDATES], // in this interval
    secure: Secure, // the keys of Noise
    // The Initiate and then the ML-KEM key; at the accepting end the Response, that key as it comes, and the
    // answer to it. ephemeral is of the Initiate.
    message: [PACKET_BYTES]u8,
    size: int,
    ephemeral: Key,
    // Accepting end
    invitation: u32, // the one it came with, zero for a key
    proven: bool, // the allowance that this one took from
    halves: bit_set[0..<2; u8], // of the key, that came
    agreed: bool, // the answer went: only the first datagram is missing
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
    // The slot is part of it, so that an answer finds the attempt without a search.
    crypto.rand_bytes(([^]u8)(&p.salt)[:8])
    p.salt = p.salt &~ 0xffff | u64(p.index)
    h.secret, h.invited, p.coordinator = desc.secret, desc.secret != {}, desc.coordinator
    h.claim_size = copy(h.claim[:], desc.claim)
    for address in desc.addresses { candidate_add(h, address) }
    h.given = h.candidate_count
    if h.candidate_count == 0 && p.coordinator == 0 || !initiate_write(p) {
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

// The Initiate, still without a cookie.
//
// The handshake covers what is before the stamp and the cookie, and they are covered by the MAC alone.
// So a Retry changes neither the ephemeral key nor the ciphertext, which would let a forged one make
// the answer to the Initiate before it useless. That is sound: the cookie is no part of what the two
// ends agree on. It says to the accepting end, which made it, that this address got its Retry, and who
// changes it, which takes the public key, only makes it wrong. Every copy is the same handshake
// message, so no key and nonce seal two texts.
@(private)
initiate_write :: proc(p: ^Peer) -> bool {
    e, h := p.endpoint, p.handshake
    w := Writer{buffer = h.message[:]}
    put_u8(&w, u8(Packet.Invited if h.invited else Packet.Initiate))
    put_u64(&w, p.salt)
    put_u64(&w, e.protocol)
    w.used = INITIATE_HEADER
    if !noise_begin(&h.noise, true, h.message[:PROLOGUE_BYTES], &e.desc.identity, &p.key, &h.secret) { return false }
    payload: [SETUP_BYTES+CLAIM_BYTES]u8
    body := Writer{buffer = payload[:]}
    put_setup(&body, p)
    put_bytes(&body, h.claim[:h.claim_size])
    message, status := noise.handshake_write_message(&h.noise, payload[:body.used],
        h.message[w.used:][:KEY_BYTES+(0 if h.invited else KEY_BYTES+TAG_BYTES)+body.used+TAG_BYTES])
    if status != .Handshake_Pending { return false }
    h.size = w.used+len(message)+MAC_BYTES
    initiate_seal(p, 0, 0)
    return true
}

@(private)
initiate_seal :: proc(p: ^Peer, stamp, cookie: u64) {
    message := p.handshake.message[:p.handshake.size]
    w := Writer{buffer = message, used = PROLOGUE_BYTES}
    put_u64(&w, stamp)
    put_u64(&w, cookie)
    key := mac_key(p.key)
    w.used = len(message)-MAC_BYTES
    mac := mac_of(&key, message[:w.used])
    put_bytes(&w, mac[:])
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
    for address in h.candidates[:h.candidate_count] {
        if address.kind != .Relay || p.endpoint.now >= h.relay_at { send_copy(p.endpoint, address, h.message[:h.size]) }
    }
}

@(private)
handshake_service :: proc(p: ^Peer) -> bool {
    e, h := p.endpoint, p.handshake
    if h.started < 0 { h.started, h.next = e.now, e.now }
    if e.now-h.started >= e.desc.connect_timeout {
        // The application never heard of one that did not prove itself.
        if p.state == .Confirming && !p.opened { peer_free(p); return false }
        peer_drop(p, h.denied if h.denied != .None else .No_Path if h.introduced else .Connect_Timeout)
        return false
    }
    if p.opened && e.now >= h.next {
        h.next = e.now+HANDSHAKE_INTERVAL
        if p.state == .Confirming { kem_send(p); return true }
        h.retried = {}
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
    return min(h.next, end) if p.opened else end
}

@(private)
handshake_receive :: proc(e: ^Endpoint, packet: Packet, bytes: []u8, from: Address) {
    if packet == .Initiate || packet == .Invited {
        initiate_receive(e, bytes, from)
        return
    }
    if len(bytes) < 9 { e.stats.invalid += 1; return }
    p := peer_salted(e, endian.unchecked_get_u64le(bytes[1:]))
    if p == nil || p.state != .Connecting { e.stats.invalid += 1; return }
    if packet == .Response { response_receive(p, bytes, from); return }
    h := p.handshake
    // Nothing proves these two: they only count from an address that was asked, and each candidate has
    // its own answer, so one that lies stands in the way of no other.
    asked, found := slice.linear_search(h.candidates[:h.candidate_count], from)
    if !found { e.stats.invalid += 1; return }
    r := Reader{rest = bytes[9:]}
    if packet == .Denied {
        if len(r.rest) == 0 { h.denied = .Protocol } else { e.stats.invalid += 1 }
        return
    }
    stamp, cookie := take_u64(&r), take_u64(&r)
    if r.failed || asked in h.retried { return }
    h.retried += {asked}
    initiate_seal(p, stamp, cookie)
    send_copy(e, from, h.message[:h.size])
    initiate_seal(p, 0, 0)
}

// The connection or attempt this end opened with this salt.
@(private)
peer_salted :: proc(e: ^Endpoint, salt: u64) -> ^Peer {
    index := int(salt & 0xffff)
    p := e.slots[index].peer if index < len(e.slots) else nil
    return p if p != nil && p.opened && p.salt == salt else nil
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
    if status != .Handshake_Complete || !noise_keys(&state, &h.secure, true) { e.stats.invalid += 1; return }
    r := Reader{rest = payload[:]}
    if verdict := take_u8(&r); verdict != 0 {
        peer_drop(p, .Full if Disconnect_Reason(verdict) == .Full else .Unauthorized)
        return
    }
    take_setup(&r, p)
    p.observed = take_address(&r)
    p.address = from
    h.unasked = !slice.contains(h.candidates[:h.candidate_count], from)
    crypto.rand_bytes(h.seed[:])
    kem_public(h.seed[:], h.message[:KEM_PUBLIC])
    p.state, h.next = .Confirming, e.now
}

// Writes one part under the keys of Noise and returns its size.
@(private)
kem_seal :: proc(p: ^Peer, out: []u8, part: u8, body: []u8) -> int {
    w := Writer{buffer = out}
    put_u8(&w, u8(Packet.Kem))
    put_u16(&w, p.remote)
    put_u8(&w, part)
    put_bytes(&w, body)
    secure_seal(&p.handshake.secure, u64(part), out[:KEM_HEADER], out[KEM_HEADER:w.used], out[w.used:][:TAG_BYTES])
    return w.used+TAG_BYTES
}

@(private)
kem_cookie :: proc(p: ^Peer) -> [8]u8 { return transmute([8]u8)u64le(address_hash(&p.endpoint.guard, p.address, ~p.salt)) }

@(private)
kem_send :: proc(p: ^Peer) {
    e, h := p.endpoint, p.handshake
    if h.unasked {
        cookie := kem_cookie(p)
        transport_send(e, p.address, kem_seal(p, outgoing(e), KEM_PROBE, cookie[:]))
        return
    }
    for part in 0..<2 { transport_send(e, p.address, kem_seal(p, outgoing(e), u8(part), h.message[part*KEM_HALF:][:KEM_HALF])) }
}

@(private)
kem_receive :: proc(e: ^Endpoint, bytes: []u8, from: Address) {
    index := int(bytes[1]) | int(bytes[2]) << 8 if len(bytes) > KEM_HEADER+TAG_BYTES else len(e.slots)
    p := e.slots[index].peer if index < len(e.slots) else nil
    if p == nil || p.state != .Confirming { e.stats.invalid += 1; return }
    h, part, end := p.handshake, bytes[3], len(bytes)-TAG_BYTES
    body := bytes[KEM_HEADER:end]
    if part > KEM_PROBE || !secure_open(&h.secure, u64(part), bytes[:KEM_HEADER], body, bytes[end:]) { e.stats.invalid += 1; return }
    if p.opened {
        cookie := kem_cookie(p)
        if part == KEM_PROBE && h.unasked && string(body) == string(cookie[:]) { h.unasked, h.next = false, e.now }
        if part == 0 && !h.unasked && len(body) == KEM_CIPHERTEXT+MAC_BYTES { kem_finish(p, body) }
        return
    }
    if part == KEM_PROBE {
        if len(body) == size_of(u64) { transport_send(e, from, kem_seal(p, outgoing(e), KEM_PROBE, body)) }
        return
    }
    if len(body) != KEM_HALF { e.stats.invalid += 1; return }
    if !h.agreed {
        h.size = 0 // the opener has the Response
        copy(h.message[int(part)*KEM_HALF:], body)
        h.halves += {int(part)}
        if card(h.halves) < 2 || !kem_answer(p) { return }
    } else if part == 0 { return } // both halves come again, and one answer goes
    send_copy(e, from, h.message[:h.size])
}

// The whole key is there. False: the peer is gone.
@(private)
kem_answer :: proc(p: ^Peer) -> bool {
    h := p.handshake
    secret: [mlkem.SHARED_SECRET_SIZE]u8
    defer crypto.zero_explicit(&secret, len(secret))
    answer: [KEM_CIPHERTEXT+MAC_BYTES]u8
    public, ciphertext := h.message[:KEM_PUBLIC], answer[:KEM_CIPHERTEXT]
    if !mlkem.encaps(mlkem.Parameters.ML_KEM_768, public, secret[:], ciphertext) { peer_free(p); return false }
    handshake_confirm(p) or_return
    p.secure = h.secure
    proof := secure_mix(&p.secure, secret[:], public, ciphertext, false)
    copy(answer[KEM_CIPHERTEXT:], proof[:])
    h.size = kem_seal(p, h.message[:], 0, answer[:])
    h.agreed = true
    return true
}

// ML-KEM makes a secret of any ciphertext, so one that is not what the other end meant shows in the proof.
// It changes nothing, and the attempt goes on.
@(private)
kem_finish :: proc(p: ^Peer, answer: []u8) {
    h := p.handshake
    secret: [mlkem.SHARED_SECRET_SIZE]u8
    mixed := h.secure
    defer { crypto.zero_explicit(&secret, len(secret)); crypto.zero_explicit(&mixed, size_of(Secure)) }
    ciphertext := answer[:KEM_CIPHERTEXT]
    if !kem_open(h.seed[:], ciphertext, secret[:]) { return }
    proof := secure_mix(&mixed, secret[:], h.message[:KEM_PUBLIC], ciphertext, true)
    if crypto.compare_constant_time(proof[:], answer[KEM_CIPHERTEXT:]) != 1 { p.endpoint.stats.invalid += 1; return }
    p.secure = mixed
    peer_begin(p)
    peer_connected(p, nil)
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

// It speaks another protocol.
@(private)
denied_send :: proc(e: ^Endpoint, to: Address, salt: u64) {
    w := Writer{buffer = outgoing(e)}
    put_u8(&w, u8(Packet.Denied))
    put_u64(&w, salt)
    transport_send(e, to, w.used)
}

@(private)
initiate_receive :: proc(e: ^Endpoint, bytes: []u8, from: Address) {
    g := &e.guard
    invited := Packet(bytes[0]) == .Invited
    least := INITIATE_LEAST if invited else INITIATE_LEAST+KEY_BYTES+TAG_BYTES
    if e.desc.authorize.check == nil || invited && e.invitation.secret == {} || len(bytes) < least || len(bytes) > least+CLAIM_BYTES {
        e.stats.invalid += 1
        return
    }
    body := bytes[:len(bytes)-MAC_BYTES]
    mac := mac_of(&g.mac, body)
    r := Reader{rest = bytes[1:]}
    salt, protocol, stamp, cookie := take_u64(&r), take_u64(&r), take_u64(&r), take_u64(&r)
    // Who does not know the public key of this end does not learn that it is here.
    if crypto.compare_constant_time(mac[:], bytes[len(body):]) != 1 { e.stats.invalid += 1; return }
    if protocol != e.protocol { denied_send(e, from, salt); return }
    now := u64(e.now*1000)+1
    proven := stamp != 0 && stamp <= now && now-stamp <= COOKIE_SECONDS*1000 && cookie == address_hash(g, from, salt, stamp)
    // Anybody can write any address in a datagram, so what comes without a cookie is held against its
    // address only until it returns one.
    spent := failed_spent(g, from, e.now, proven)
    if spent && proven { e.stats.deferred += 1; return }
    if !proven && (spent || e.now < g.busy_until) { retry_send(e, from, salt); return }
    ephemeral := (^Key)(&bytes[INITIATE_HEADER])^
    for slot in e.slots {
        p := slot.peer
        if p == nil || p.state != .Confirming || p.opened || p.handshake.ephemeral != ephemeral { continue }
        if p.address == from { if p.handshake.halves == {} { send_copy(e, from, p.handshake.message[:p.handshake.size]) }; return }
        // Each address has keys of its own, so whoever uses them got the Response there. A copy from
        // another one costs a slot only when it is real.
        if !proven { retry_send(e, from, salt); return }
    }
    if !handshake_allowed(g, e.now) { e.stats.deferred += 1; return }
    // Every exchange costs its address, and who then proves to be no copy gets it back.
    failed_charge(g, from, e.now, proven)

    state: noise.Handshake_State
    defer noise.handshake_reset(&state)
    payload: [SETUP_BYTES+CLAIM_BYTES]u8
    defer crypto.zero_explicit(&payload, size_of(payload))
    if !noise_begin(&state, false, bytes[:PROLOGUE_BYTES], &e.desc.identity, nil, &e.invitation.secret) { return }
    plain, status := noise.handshake_read_message(&state, body[INITIATE_HEADER:], payload[:])
    if status != .Handshake_Pending {
        // No answer tells a guesser that it guessed wrong.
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
        p = peer_make(e) if key_has_room(e, peer) && address_has_room(e, from) else nil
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
    if status != .Handshake_Complete || p != nil && !noise_keys(&state, &p.handshake.secure, false) {
        if p != nil { peer_free(p) }
        return
    }
    if p != nil {
        h := p.handshake
        p.state, p.address, p.salt, p.key = .Confirming, from, salt, peer
        take_setup(&setup, p)
        h.started, h.ephemeral = e.now, ephemeral
        h.invitation = e.invitation.id if invited else 0
        h.proven = proven
        h.claim_size = copy(h.claim[:], claim)
        h.size = copy(h.message[:], message[:])
    }
    send_copy(e, from, message[:])
}

// The other end holds the keys: it is who its handshake says, and not a copy of it. What allowed it may
// have been withdrawn since, and an invitation brings one connection. False: it is gone, and nobody
// heard of it.
@(private)
handshake_confirm :: proc(p: ^Peer) -> bool {
    e, h := p.endpoint, p.handshake
    claim := h.claim[:h.claim_size]
    failed_refund(&e.guard, p.address, h.proven)
    a := e.desc.authorize
    if h.invitation != 0 && h.invitation != e.invitation.id || !a.check(a.data, p.key, claim) || !key_has_room(e, p.key) || !address_has_room(e, p.address) {
        peer_free(p)
        return false
    }
    if h.invitation != 0 { endpoint_invite(e, {}) }
    return true
}

// The first datagram under the mixed keys came.
@(private)
handshake_complete :: proc(p: ^Peer) {
    e, h := p.endpoint, p.handshake
    kept := slice.clone(h.claim[:h.claim_size], e.allocator)
    append(&e.claims, kept)
    peer_begin(p)
    peer_connected(p, kept)
}

// Whether one more connection may come with this key. Those of an invitation have none, and each was
// invited.
@(private)
key_has_room :: proc(e: ^Endpoint, key: Key) -> bool {
    if key == {} { return true }
    count := 0
    for slot in e.slots {
        p := slot.peer
        if p == nil || p.opened || p.key != key || p.state == .Confirming && !p.handshake.agreed || p.state == .Ended && !peer_unread(p) { continue }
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
        if p == nil || p.opened || p.state == .Confirming && !p.handshake.agreed || address_network(p.address) != address_network(from) { continue }
        count += 1
    }
    return count < e.desc.max_per_address
}

// From here on it can send and receive.
@(private)
peer_begin :: proc(p: ^Peer) {
    e := p.endpoint
    p.sent = new([SENT_WINDOW]Sent, e.allocator)
    p.last_receive, p.last_send, p.last_asked, p.token_time = e.now, e.now, e.now, e.now
    p.streams_allowed = u32(e.desc.max_streams)
    p.skip = skip_next(0)
    congestion_init(p)
}

@(private)
peer_connected :: proc(p: ^Peer, claim: []u8) {
    event_push(p, {kind = .Connected, peer = p.key, data = claim})
    p.state, p.quiet, p.upgrade_at = .Connected, QUIET, p.endpoint.now+RELAY_FIRST_UPGRADE
    handshake_free(p)
}

// An end that restarted has forgotten its connections, and it says nothing about a datagram it cannot
// open. The opener of a connection that gets no answers sends a Check, which names it and the slot it
// had there. Both this and the answer, an Unknown, end in a MAC that takes the public key of the
// accepting end, so a stranger does not learn that anyone is there. The Unknown returns the nonce of
// the Check, so only somebody on the path can forge one, and it only ends a connection that stays
// silent.
@(private) CHECK_BYTES :: 1+8+8+2+MAC_BYTES
@(private) UNKNOWN_BYTES :: 1+8+8+MAC_BYTES

@(private)
check_send :: proc(e: ^Endpoint, to: Address, packet: Packet, salt, nonce: u64, key: Key, slot: u16 = 0) {
    key := key
    w := Writer{buffer = outgoing(e)}
    put_u8(&w, u8(packet))
    put_u64(&w, salt)
    put_u64(&w, nonce)
    if packet == .Check { put_u16(&w, slot) }
    mac := mac_of(&key, w.buffer[:w.used])
    put_bytes(&w, mac[:])
    transport_send(e, to, w.used)
}

@(private)
check_receive :: proc(e: ^Endpoint, packet: Packet, bytes: []u8, from: Address) {
    if len(bytes) != (CHECK_BYTES if packet == .Check else UNKNOWN_BYTES) { e.stats.invalid += 1; return }
    r := Reader{rest = bytes[1:]}
    salt, nonce := take_u64(&r), take_u64(&r)
    named := peer_salted(e, salt)
    if packet == .Unknown && (named == nil || named.probes < CHECK_PROBES || named.check != nonce || named.address != from) { e.stats.invalid += 1; return }
    key := e.guard.mac if packet == .Check else mac_key(named.key)
    body := bytes[:len(bytes)-MAC_BYTES]
    mac := mac_of(&key, body)
    if crypto.compare_constant_time(mac[:], bytes[len(body):]) != 1 { e.stats.invalid += 1; return }
    if packet == .Check {
        index := int(take_u16(&r))
        p := e.slots[index].peer if index < len(e.slots) else nil
        known := p != nil && !p.opened && p.salt == salt && (p.state != .Ended || p.lingers)
        if e.desc.authorize.check != nil && !known { check_send(e, from, .Unknown, salt, nonce, key) }
        return
    }
    #partial switch named.state {
    case .Ended: named.lingers = false
    case .Connected, .Closing:
        if named.forgotten <= named.last_receive { named.forgotten, named.ping = e.now, true }
    }
}
