package transport

import "core:crypto"
import "core:crypto/aegis"
import "core:crypto/ed25519"
import "core:crypto/hmac"
import "core:crypto/sha2"
import "core:crypto/x25519"
import "core:encoding/endian"

// A connection starts with one of two handshakes, a round trip each, against the key of the end that
// accepts, which the other knows beforehand. They are in noise.odin. The first message proves the opener's
// key or that it has the invitation, and carries a claim. The application judges them, and who is refused
// hears nothing. The message can be recorded and sent again, so the accepting end reports nothing and takes
// no data until a datagram under the keys of the connection shows that its sender holds them.
//
// Every datagram is then sealed with AEGIS-128L, on the AES instructions of the processor. There is a key
// per direction, of which the first half seals, and the number of the datagram is the nonce. Every
// REKEY_INTERVAL datagrams the key gives way to one derived from it.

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

@(private) TAG_BYTES :: aegis.TAG_SIZE_128
@(private) MAC_BYTES :: 16
@(private) COOKIE_BYTES :: 16
@(private) COOKIE_SECONDS :: 10 // a cookie serves for these and up to as many more
@(private) REKEY_INTERVAL :: u64(1) << 24
@(private) EPOCHS_MOST :: 16 // that a sender may be ahead after an outage

// The accepting end computes HANDSHAKE_RATE key exchanges a second.
@(private) HANDSHAKE_RATE :: 200.0
@(private) HANDSHAKE_BURST :: 40.0

// A Hello that leads to no connection costs its sender, whose address a cookie has proven: an address (an
// IPv6 /64) presents FAILED_BURST of them, then one every FAILED_INTERVAL. due is the time up to which it
// spent its allowance.
@(private) FAILED_WAYS :: 8
@(private) FAILED_SETS :: 64
@(private) FAILED_BURST :: 4
@(private) FAILED_INTERVAL :: 1.0
@(private) Failed :: struct { key: u64, due: f64 }

// Who was refused repeats its Hello until it gives up, and may be allowed meanwhile. Copies that come sooner are dropped
// unread, and cost nothing.
@(private) REFUSED :: 64
@(private) REFUSED_SECONDS :: 0.9

@(private)
Guard :: struct {
    secret: Key, // of cookies and of the table
    mac: Key,    // of the Hellos to this end, which whoever knows its public key can make
    tokens, token_time: f64,
    failed: [FAILED_SETS][FAILED_WAYS]Failed,
    refused: [REFUSED]struct { id: u64, until: f64 },
    refused_next: int,
}

@(private)
Cipher :: struct {
    key: Key,
    aead: aegis.Context,
    epoch: u64,
}

@(private)
Secure :: struct { send, receive, receive_old: Cipher, interval: u64 }

// A new identity.
key_pair :: proc() -> Key_Pair {
    private: Key
    defer crypto.zero_explicit(&private, KEY_BYTES)
    crypto.rand_bytes(private[:])
    return key_pair_from(private)
}

key_pair_from :: proc(private: Key) -> (pair: Key_Pair) {
    pair.private = private
    x25519.scalarmult_basepoint(pair.public[:], pair.private[:])
    return
}

@(private)
hmac_of :: proc(key: ^Key, text: string) -> (sum: Key) {
    hmac.sum(.BLAKE2S, sum[:], transmute([]u8)text, key[:])
    return
}

// Keyed by the accepting end's public key: it drops strays and whoever does not know that key.
@(private)
mac_key :: proc(public: Key) -> Key {
    public := public
    return hmac_of(&public, "nx-wan hello")
}

@(private)
mac_of :: proc(key: ^Key, bytes: []u8) -> (mac: [MAC_BYTES]u8) {
    sum: Key
    hmac.sum(.BLAKE2S, sum[:], bytes, key[:])
    copy(mac[:], sum[:])
    return
}

// An application that knows its users by Ed25519 keys puts this in front of its claim: the public key and
// its signature over the X25519 key of the endpoint, which the handshake proves. It holds for that key
// and protocol until the application says otherwise, so it is made once.
IDENTITY_BYTES :: ed25519.PUBLIC_KEY_SIZE+ed25519.SIGNATURE_SIZE

// private is the Ed25519 seed. False: it is not usable.
identity_sign :: proc(private, endpoint: Key, protocol: string) -> (identity: [IDENTITY_BYTES]u8, ok: bool) {
    private := private
    key: ed25519.Private_Key
    defer ed25519.private_key_clear(&key)
    defer crypto.zero_explicit(&private, KEY_BYTES)
    if !ed25519.private_key_set_bytes(&key, private[:]) { return }
    message := identity_message(endpoint, protocol)
    ed25519.private_key_public_bytes(&key, identity[:KEY_BYTES])
    ed25519.sign(&key, message[:], identity[KEY_BYTES:])
    return identity, true
}

// For Authorize.check and the Connected event: who vouches for peer, and the claim behind it. Not ok: nobody
// does. One that came with an invitation has proved no key that could be vouched for.
identity_verify :: proc(claim: []u8, peer: Key, protocol: string) -> (identity: Key, rest: []u8, ok: bool) {
    if len(claim) < IDENTITY_BYTES || peer == {} { return }
    key: ed25519.Public_Key
    if !ed25519.public_key_set_bytes(&key, claim[:KEY_BYTES]) { return }
    message := identity_message(peer, protocol)
    if !ed25519.verify(&key, message[:], claim[KEY_BYTES:IDENTITY_BYTES]) { return }
    copy(identity[:], claim)
    return identity, claim[IDENTITY_BYTES:], true
}

@(private)
identity_message :: proc(endpoint: Key, protocol: string) -> (message: [32+8+KEY_BYTES]u8) {
    endpoint := endpoint
    copy(message[:32], "eco transport identity 1")
    sum: [32]u8
    ctx: sha2.Context_256
    sha2.init_256(&ctx)
    sha2.update(&ctx, transmute([]u8)protocol)
    sha2.final(&ctx, sum[:])
    copy(message[32:40], sum[:])
    copy(message[40:], endpoint[:])
    return
}

@(private)
cipher_make :: proc(key: Key) -> (c: Cipher) {
    c.key = key
    aegis.init(&c.aead, c.key[:aegis.KEY_SIZE_128L])
    return
}

@(private)
cipher_next :: proc(c: ^Cipher) {
    c.key = hmac_of(&c.key, "nx-wan rekey")
    aegis.init(&c.aead, c.key[:aegis.KEY_SIZE_128L])
    c.epoch += 1
}

// The two keys that a handshake ends with, of which the first seals what the opener sends.
@(private)
secure_make :: proc(keys: [2]Key, opener: bool, interval := REKEY_INTERVAL) -> (s: Secure) {
    s.send, s.receive = cipher_make(keys[0 if opener else 1]), cipher_make(keys[1 if opener else 0])
    s.interval = interval
    return
}

@(private)
secure_seal :: proc(s: ^Secure, counter: u64, aad, body, tag: []u8) {
    for s.send.epoch < counter/s.interval { cipher_next(&s.send) }
    nonce: [aegis.IV_SIZE_128L]u8
    endian.unchecked_put_u64le(nonce[:], counter)
    aegis.seal(&s.send.aead, body, tag, nonce[:], aad, body)
}

// Opens in place. The key of a later epoch is kept once a datagram sealed with it was authentic.
@(private)
secure_open :: proc(s: ^Secure, counter: u64, aad, body, tag: []u8) -> bool {
    nonce: [aegis.IV_SIZE_128L]u8
    endian.unchecked_put_u64le(nonce[:], counter)
    epoch := counter/s.interval
    if epoch == s.receive.epoch { return aegis.open(&s.receive.aead, body, nonce[:], aad, body, tag) }
    if epoch < s.receive.epoch {
        return epoch+1 == s.receive.epoch && s.receive_old.epoch == epoch && aegis.open(&s.receive_old.aead, body, nonce[:], aad, body, tag)
    }
    if epoch > s.receive.epoch+EPOCHS_MOST { return false }
    last, next := s.receive, s.receive
    defer { crypto.zero_explicit(&last, size_of(Cipher)); crypto.zero_explicit(&next, size_of(Cipher)) }
    for next.epoch < epoch { last = next; cipher_next(&next) }
    if !aegis.open(&next.aead, body, nonce[:], aad, body, tag) { return false }
    s.receive_old, s.receive = last, next
    return true
}

// What an address has to return before anything is kept for it. slot is of time.
@(private)
cookie_of :: proc(g: ^Guard, address: Address, id, slot: u64) -> [COOKIE_BYTES]u8 {
    buffer: [2*size_of(u64)+ADDRESS_BYTES]u8
    w := Writer{buffer = buffer[:]}
    put_u64(&w, slot)
    put_u64(&w, id)
    if address.kind == .Relay { put_u8(&w, u8(address.kind)); ip := address.ip; put_bytes(&w, ip[:]); put_u16(&w, address.port) }
    else { put_address(&w, address) }
    return mac_of(&g.secret, buffer[:])
}

// The key of an address, and its record: its own, or the one of its set that frees soonest, so a crowd
// of guessers never shuts out a newcomer.
@(private)
failed_record :: proc(g: ^Guard, from: Address) -> (key: u64, record: ^Failed) {
    hash := cookie_of(g, address_network(from), 0, max(u64))
    key = endian.unchecked_get_u64le(hash[:])
    set := &g.failed[key%FAILED_SETS]
    record = &set[0]
    for &other in set {
        if other.key == key { return key, &other }
        if other.due < record.due { record = &other }
    }
    return
}

@(private)
failed_spent :: proc(g: ^Guard, from: Address, now: f64) -> bool {
    key, record := failed_record(g, from)
    return record.key == key && record.due-now > (FAILED_BURST-1)*FAILED_INTERVAL
}

@(private)
failed_charge :: proc(g: ^Guard, from: Address, now: f64) {
    key, record := failed_record(g, from)
    record^ = {key, (max(record.due, now) if record.key == key else now)+FAILED_INTERVAL}
}

@(private)
failed_refund :: proc(g: ^Guard, from: Address) {
    if key, record := failed_record(g, from); record.key == key { record.due -= FAILED_INTERVAL }
}

@(private)
refused_add :: proc(g: ^Guard, id: u64, now: f64) {
    g.refused[g.refused_next] = {id, now+REFUSED_SECONDS}
    g.refused_next = (g.refused_next+1)%REFUSED
}

@(private)
refused_before :: proc(g: ^Guard, id: u64, now: f64) -> bool {
    for r in g.refused { if r.id == id && now < r.until { return true } }
    return false
}

// Whether the accepting end computes one more key exchange now.
@(private)
handshake_allowed :: proc(g: ^Guard, now: f64) -> bool {
    g.tokens = min(g.tokens+(now-g.token_time)*HANDSHAKE_RATE, HANDSHAKE_BURST)
    g.token_time = now
    if g.tokens < 1 { return false }
    g.tokens -= 1
    return true
}
