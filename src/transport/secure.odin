package transport

import "core:crypto"
import "core:crypto/aegis"
import "core:crypto/ecdh"
import "core:crypto/hkdf"
import "core:crypto/hmac"
import "core:crypto/noise"
import "core:crypto/sha2"
import "core:crypto/siphash"
import "core:encoding/endian"

// A connection starts with one of two Noise handshakes against the key of the end that accepts,
// which the other knows beforehand:
//
//     IK       -> e, es, s, ss      <- e, ee, se    the opener proves its own key
//     NKpsk0   -> psk, e, es        <- e, ee        the opener proves it has the invitation
//
// The first message proves the opener's key or that it has the invitation, and carries a claim. The
// application judges them and the answer, which only that opener can read, brings the verdict: who is
// told of a connection has been accepted. The message can be recorded and sent again, so the
// accepting end reports nothing and takes no data until a datagram under the keys of the connection
// shows that its sender holds them.
//
// Every datagram is then sealed with AEGIS-128L, on the AES instructions of the processor. There is
// a key per direction and the counter of the datagram is the nonce. The key of a direction is the
// first block that the key Noise gives it encrypts, as in Noise's own Rekey, and is derived anew
// every REKEY_INTERVAL datagrams.

KEY_BYTES :: 32
Key :: [KEY_BYTES]u8
Key_Pair :: struct { private, public: Key }

CLAIM_BYTES :: 512

// Decides who connects: peer is the key the other end proved, zero for one that came with the
// invitation. It runs inside endpoint_update, for the handshake and again when the other end proves that
// it is no copy, so what was withdrawn meanwhile does not connect. It decides and changes nothing: what a
// claim can do once is spent at the Connected event.
Authorize :: struct {
    data: rawptr,
    check: proc(data: rawptr, peer: Key, claim: []u8) -> bool,
}

@(private) NOISE_IK :: "Noise_IK_25519_ChaChaPoly_SHA256"
@(private) NOISE_NK :: "Noise_NKpsk0_25519_ChaChaPoly_SHA256"
@(private) TRANSPORT_VERSION :: 2 // of everything both ends must agree on in this package
@(private) TAG_BYTES :: aegis.TAG_SIZE_128
@(private) MAC_BYTES :: 16
@(private) PROLOGUE_BYTES :: 17 // type, salt, protocol
@(private) PROOF_BYTES :: 16 // a stamp and the cookie made of it and an address
@(private) INITIATE_HEADER :: PROLOGUE_BYTES+PROOF_BYTES
@(private) SETUP_BYTES :: 10 // the slot of an end, and what it takes: bytes ahead in a stream and open streams
@(private) RESPONSE_BYTES :: 9+KEY_BYTES+1+SETUP_BYTES+ADDRESS_BYTES+TAG_BYTES
@(private) INITIATE_LEAST :: INITIATE_HEADER+KEY_BYTES+SETUP_BYTES+TAG_BYTES+MAC_BYTES
#assert(RESPONSE_BYTES <= INITIATE_LEAST) // a made-up sender gains nothing
@(private) COOKIE_SECONDS :: 10
@(private) REKEY_INTERVAL :: u64(1) << 24

// The accepting end computes HANDSHAKE_RATE key exchanges a second, and once it ran out asks for
// a cookie for BUSY_SECONDS: made-up addresses never return it.
@(private) HANDSHAKE_RATE :: 200.0
@(private) HANDSHAKE_BURST :: 40.0
@(private) BUSY_SECONDS :: 1.0

// An Initiate that leads to no connection costs its sender: an address (an IPv6 /64) presents FAILED_BURST
// of them, then one every FAILED_INTERVAL. due is the time up to which it spent its allowance. An
// address has one allowance with a cookie and another without, which others can spend in its name.
@(private) FAILED_WAYS :: 8
@(private) FAILED_SETS :: 64
@(private) FAILED_BURST :: 4
@(private) FAILED_INTERVAL :: 1.0
@(private) Failed :: struct { key: u64, due: f64 }

@(private)
Guard :: struct {
    secret: [16]u8, // of cookies and of the table
    mac: Key,       // of the Initiates to this end, which whoever knows its public key can make
    tokens, token_time, busy_until: f64,
    failed: [FAILED_SETS][FAILED_WAYS]Failed,
}

@(private)
Cipher :: struct {
    key: Key,
    aead: aegis.Context,
    epoch: u64,
}

@(private)
Secure :: struct { send, receive, receive_old: Cipher }

// A new identity.
key_pair :: proc() -> Key_Pair {
    private: Key
    defer crypto.zero_explicit(&private, KEY_BYTES)
    crypto.rand_bytes(private[:])
    return key_pair_from(private)
}

key_pair_from :: proc(private: Key) -> (pair: Key_Pair) {
    key: ecdh.Private_Key
    defer ecdh.private_key_clear(&key)
    pair.private = private
    ensure(ecdh.private_key_set_bytes(&key, .X25519, pair.private[:]))
    ecdh.private_key_public_bytes(&key, pair.public[:])
    return
}

// Keyed by the accepting end's public key: it drops strays and whoever does not know that key.
@(private)
mac_key :: proc(public: Key) -> (key: Key) {
    public := public
    hkdf.extract_and_expand(.SHA256, nil, public[:], transmute([]u8)string("eco transport mac"), key[:])
    return
}

@(private)
mac_of :: proc(key: ^Key, bytes: []u8) -> (mac: [MAC_BYTES]u8) {
    sum: [32]u8
    hmac.sum(.SHA256, sum[:], bytes, key[:])
    copy(mac[:], sum[:])
    return
}

@(private)
protocol_hash :: proc(protocol: string) -> u64 {
    sum: [32]u8
    ctx: sha2.Context_256
    sha2.init_256(&ctx)
    sha2.update(&ctx, []u8{TRANSPORT_VERSION})
    sha2.update(&ctx, transmute([]u8)protocol)
    sha2.final(&ctx, sum[:])
    return endian.unchecked_get_u64le(sum[:])
}

// Starts a handshake. The opener passes the peer's key, and the secret of an invitation or its own
// identity; the accepting end passes no peer. False when a key is not usable.
@(private)
noise_begin :: proc(hs: ^noise.Handshake_State, initiator: bool, header: []u8, own: ^Key_Pair, peer, secret: ^Key) -> bool {
    private: ecdh.Private_Key
    defer ecdh.private_key_clear(&private)
    public: ecdh.Public_Key
    invited := Packet(header[0]) == .Invited
    own_key: ^ecdh.Private_Key
    peer_key: ^ecdh.Public_Key
    if !initiator || !invited {
        if !ecdh.private_key_set_bytes(&private, .X25519, own.private[:]) { return false }
        own_key = &private
    }
    if initiator {
        if !ecdh.public_key_set_bytes(&public, .X25519, peer[:]) { return false }
        peer_key = &public
    }
    return noise.handshake_init(hs, initiator, header, own_key, peer_key, NOISE_NK if invited else NOISE_IK,
                                secret[:] if invited else nil) == .Ok
}

// The keys of a finished handshake. The state is wiped.
@(private)
noise_keys :: proc(hs: ^noise.Handshake_State, s: ^Secure, initiator: bool) -> bool {
    states: noise.Cipher_States
    defer noise.cipherstates_reset(&states)
    if noise.handshake_split(hs, &states) != .Ok { return false }
    noise.handshake_reset(hs)
    for opener in ([2]bool{true, false}) {
        states.initiator = opener // whose sending key seals
        block: [KEY_BYTES+noise.TAG_SIZE]u8
        zeros: Key
        defer crypto.zero_explicit(&block, len(block))
        if _, status := noise.seal_message(&states, nil, zeros[:], block[:]); status != .Ok { return false }
        cipher := &s.send if opener == initiator else &s.receive
        copy(cipher.key[:], block[:KEY_BYTES])
        aegis.init(&cipher.aead, cipher.key[:aegis.KEY_SIZE_128L])
    }
    return true
}

@(private)
cipher_next :: proc(c: ^Cipher) {
    next: Key
    hkdf.expand(.SHA256, c.key[:], transmute([]u8)string("eco transport rekey"), next[:])
    c.key = next
    crypto.zero_explicit(&next, KEY_BYTES)
    aegis.init(&c.aead, c.key[:aegis.KEY_SIZE_128L])
    c.epoch += 1
}

@(private)
secure_seal :: proc(s: ^Secure, counter: u64, aad, body, tag: []u8) {
    if s.send.epoch < counter/REKEY_INTERVAL { cipher_next(&s.send) }
    nonce: [aegis.IV_SIZE_128L]u8
    endian.unchecked_put_u64le(nonce[:], counter)
    aegis.seal(&s.send.aead, body, tag, nonce[:], aad, body)
}

// Opens in place. The key of a later epoch is kept once a datagram sealed with it was authentic.
@(private)
secure_open :: proc(s: ^Secure, counter: u64, aad, body, tag: []u8) -> bool {
    nonce: [aegis.IV_SIZE_128L]u8
    endian.unchecked_put_u64le(nonce[:], counter)
    switch epoch := counter/REKEY_INTERVAL; epoch {
    case s.receive.epoch: return aegis.open(&s.receive.aead, body, nonce[:], aad, body, tag)
    case s.receive.epoch+1:
        next := s.receive
        cipher_next(&next)
        if !aegis.open(&next.aead, body, nonce[:], aad, body, tag) { return false }
        s.receive_old, s.receive = s.receive, next
        return true
    case s.receive.epoch-1:
        return s.receive.epoch > 0 && aegis.open(&s.receive_old.aead, body, nonce[:], aad, body, tag)
    }
    return false
}

@(private)
address_hash :: proc(g: ^Guard, address: Address, salt: u64 = 0, stamp: u64 = 0) -> u64 {
    buffer: [ADDRESS_BYTES+16]u8
    w := Writer{buffer = buffer[:]}
    put_address(&w, address)
    put_u64(&w, salt)
    put_u64(&w, stamp)
    return siphash.sum_2_4(buffer[:], g.secret[:])
}

// The key of an address, and its record: its own, or the one of its set that frees soonest, so a crowd
// of guessers never shuts out a newcomer.
@(private)
failed_record :: proc(g: ^Guard, from: Address, proven: bool) -> (key: u64, record: ^Failed) {
    sender := from
    if sender.kind != .Memory { sender.port = 0 }
    if sender.kind == .IP6 { for &b in sender.ip[8:] { b = 0 } }
    key = address_hash(g, sender, u64(proven))
    set := &g.failed[key%FAILED_SETS]
    record = &set[0]
    for &other in set {
        if other.key == key { return key, &other }
        if other.due < record.due { record = &other }
    }
    return
}

@(private)
failed_spent :: proc(g: ^Guard, from: Address, now: f64, proven: bool) -> bool {
    key, record := failed_record(g, from, proven)
    return record.key == key && record.due-now > (FAILED_BURST-1)*FAILED_INTERVAL
}

@(private)
failed_charge :: proc(g: ^Guard, from: Address, now: f64, proven: bool) {
    key, record := failed_record(g, from, proven)
    record^ = {key, (max(record.due, now) if record.key == key else now)+FAILED_INTERVAL}
}

@(private)
failed_refund :: proc(g: ^Guard, from: Address, proven: bool) {
    if key, record := failed_record(g, from, proven); record.key == key { record.due -= FAILED_INTERVAL }
}

// Whether the accepting end computes one more key exchange now.
@(private)
handshake_allowed :: proc(g: ^Guard, now: f64) -> bool {
    g.tokens = min(g.tokens+(now-g.token_time)*HANDSHAKE_RATE, HANDSHAKE_BURST)
    g.token_time = now
    if g.tokens < 1 { g.busy_until = now+BUSY_SECONDS; return false }
    g.tokens -= 1
    return true
}

// The key the opener of an IK handshake proved.
@(private)
noise_peer :: proc(hs: ^noise.Handshake_State, key: ^Key) {
    ecdh.public_key_bytes(&hs.rs, key[:])
}
