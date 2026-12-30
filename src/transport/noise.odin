package transport

import "core:crypto"
import "core:crypto/chacha20poly1305"
import "core:crypto/hash"
import "core:crypto/hkdf"
import "core:crypto/mlkem"
import "core:crypto/x25519"
import "core:encoding/endian"

// The two handshakes of NX-WAN, a round trip each:
//
//     IKhfs        -> e, es, e1, s, ss, payload    <- e, ee, ekem1, se, payload    the opener proves its own key
//     NKhfs+psk0   -> psk, e, es, e1, payload      <- e, ee, ekem1, payload        it proves it has the invitation
//
// They are IK and NKpsk0 of Noise with the two tokens of its hybrid extension: e1 is an ML-KEM-768 key for
// this once and ekem1 the secret sealed for it. The keys come from both secrets, so who records it all has to
// break X25519 and ML-KEM to read anything. core:crypto/noise does not have them.

@(private) NOISE_IK :: "Noise_IKhfs_25519+MLKEM768_ChaChaPoly_BLAKE2s"
@(private) NOISE_NK :: "Noise_NKhfs+psk0_25519+MLKEM768_ChaChaPoly_BLAKE2s"
@(private) PROLOGUE :: "nx-wan 1"
@(private) KEM_PUBLIC :: 1184
@(private) KEM_CIPHERTEXT :: 1088
@(private) KEM_SEED :: mlkem.DECAPSULATION_KEY_SEED_SIZE

@(private)
Noise :: struct {
    hash, chain, key: Key,
    count: u64,
}

@(private)
noise_begin :: proc(invited: bool, id: u64, protocol: string, acceptor: Key) -> (s: Noise) {
    hash.hash_string_to_buffer(.BLAKE2S, NOISE_NK if invited else NOISE_IK, s.hash[:])
    s.chain = s.hash
    prologue: [len(PROLOGUE)+8+PROTOCOL_BYTES]u8
    copy(prologue[:], PROLOGUE)
    endian.unchecked_put_u64le(prologue[len(PROLOGUE):], id)
    size := len(PROLOGUE)+8+copy(prologue[len(PROLOGUE)+8:], protocol)
    noise_mix(&s, prologue[:size])
    acceptor := acceptor
    noise_mix(&s, acceptor[:])
    return
}

@(private)
noise_mix :: proc(s: ^Noise, bytes: []u8) {
    ctx: hash.Context
    hash.init(&ctx, .BLAKE2S)
    hash.update(&ctx, s.hash[:])
    hash.update(&ctx, bytes)
    hash.final(&ctx, s.hash[:])
}

@(private)
noise_key :: proc(s: ^Noise, secret: []u8) {
    out: [2]Key
    defer crypto.zero_explicit(&out, size_of(out))
    hkdf.extract_and_expand(.BLAKE2S, s.chain[:], secret, nil, ([^]u8)(&out)[:size_of(out)])
    s.chain, s.key, s.count = out[0], out[1], 0
}

@(private)
noise_key_and_hash :: proc(s: ^Noise, secret: []u8) {
    out: [3]Key
    defer crypto.zero_explicit(&out, size_of(out))
    hkdf.extract_and_expand(.BLAKE2S, s.chain[:], secret, nil, ([^]u8)(&out)[:size_of(out)])
    s.chain, s.key, s.count = out[0], out[2], 0
    noise_mix(s, out[1][:])
}

// False: the point is of small order.
@(private)
noise_exchange :: proc(s: ^Noise, secret, point: ^Key) -> bool {
    shared: Key
    defer crypto.zero_explicit(&shared, KEY_BYTES)
    x25519.scalarmult(shared[:], secret[:], point[:])
    if crypto.is_zero_constant_time(shared[:]) == 1 { return false }
    noise_key(s, shared[:])
    return true
}

// The token e. With a secret known before, it goes into the key too, as Noise wants for psk.
@(private)
noise_point :: proc(s: ^Noise, point: ^Key, invited: bool) {
    noise_mix(s, point[:])
    if invited { noise_key(s, point[:]) }
}

@(private)
noise_nonce :: proc(s: ^Noise) -> (iv: [chacha20poly1305.IV_SIZE]u8) {
    endian.unchecked_put_u64le(iv[4:], s.count)
    s.count += 1
    return
}

@(private)
noise_seal :: proc(s: ^Noise, w: ^Writer, plain: []u8) {
    out := w.buffer[w.used:][:len(plain)+TAG_BYTES]
    ctx: chacha20poly1305.Context
    defer chacha20poly1305.reset(&ctx)
    chacha20poly1305.init(&ctx, s.key[:])
    iv := noise_nonce(s)
    chacha20poly1305.seal(&ctx, out[:len(plain)], out[len(plain):], iv[:], s.hash[:], plain)
    noise_mix(s, out)
    w.used += len(out)
}

// Into out, which has as many bytes as were sealed.
@(private)
noise_open :: proc(s: ^Noise, sealed, out: []u8) -> bool {
    if len(sealed) != len(out)+TAG_BYTES { return false }
    ctx: chacha20poly1305.Context
    defer chacha20poly1305.reset(&ctx)
    chacha20poly1305.init(&ctx, s.key[:])
    iv := noise_nonce(s)
    if !chacha20poly1305.open(&ctx, out, iv[:], s.hash[:], sealed[:len(out)], sealed[len(out):]) { return false }
    noise_mix(s, sealed)
    return true
}

// The keys of what the opener sends and of what the other end does.
@(private)
noise_split :: proc(s: ^Noise) -> [2]Key {
    noise_key(s, nil)
    return {s.chain, s.key}
}

// The encapsulation key of the opener comes from a seed, which is all it keeps until the answer.
@(private)
kem_public :: proc(seed, public: []u8) {
    key: mlkem.Decapsulation_Key
    defer mlkem.decapsulation_key_clear(&key)
    ensure(mlkem.decapsulation_key_set_bytes(&key, .ML_KEM_768, seed))
    mlkem.decapsulation_key_encaps_bytes(&key, public)
}

@(private)
kem_open :: proc(seed, ciphertext, secret: []u8) -> bool {
    key: mlkem.Decapsulation_Key
    defer mlkem.decapsulation_key_clear(&key)
    return mlkem.decapsulation_key_set_bytes(&key, .ML_KEM_768, seed) && mlkem.decaps(&key, ciphertext, secret)
}

@(private) HELLO_LEAST :: KEY_BYTES+KEM_PUBLIC+TAG_BYTES+SETUP_BYTES+TAG_BYTES // with an invitation
@(private) HELLO_MOST :: HELLO_LEAST+KEY_BYTES+TAG_BYTES+CLAIM_BYTES
@(private) SETUP_BYTES :: 8 // open streams and bytes ahead in each that an end takes
@(private) ANSWER_BYTES :: 8+SETUP_BYTES // and by which number it knows the connection
@(private) WELCOME_BYTES :: KEY_BYTES+KEM_CIPHERTEXT+TAG_BYTES+ANSWER_BYTES+TAG_BYTES
#assert(HEADER_BYTES+WELCOME_BYTES <= PACKET_BYTES)

// secret is that of the invitation, or nil to prove own. False: the key of the other end is not usable.
@(private)
hello_write :: proc(s: ^Noise, w: ^Writer, own, ephemeral: ^Key_Pair, seed: []u8, peer, secret: ^Key, payload: []u8) -> bool {
    if secret != nil { noise_key_and_hash(s, secret[:]) }
    noise_point(s, &ephemeral.public, secret != nil)
    noise_exchange(s, &ephemeral.private, peer) or_return
    put_bytes(w, ephemeral.public[:])
    public: [KEM_PUBLIC]u8
    kem_public(seed, public[:])
    noise_seal(s, w, public[:])
    if secret == nil {
        noise_seal(s, w, own.public[:])
        noise_exchange(s, &own.private, peer) or_return
    }
    noise_seal(s, w, payload)
    return true
}

@(private)
Hello :: struct {
    ephemeral, peer: Key, // peer is zero with an invitation, which proves none
    kem: [KEM_PUBLIC]u8,
    payload: [SETUP_BYTES+CLAIM_BYTES]u8,
    payload_size: int,
}

@(private)
hello_read :: proc(s: ^Noise, bytes: []u8, own: ^Key_Pair, secret: ^Key, hello: ^Hello) -> bool {
    least := HELLO_LEAST if secret != nil else HELLO_LEAST+KEY_BYTES+TAG_BYTES
    if len(bytes) < least || len(bytes) > least+CLAIM_BYTES { return false }
    r := Reader{rest = bytes}
    copy(hello.ephemeral[:], take_bytes(&r, KEY_BYTES))
    if secret != nil { noise_key_and_hash(s, secret[:]) }
    noise_point(s, &hello.ephemeral, secret != nil)
    noise_exchange(s, &own.private, &hello.ephemeral) or_return
    noise_open(s, take_bytes(&r, KEM_PUBLIC+TAG_BYTES), hello.kem[:]) or_return
    if secret == nil {
        noise_open(s, take_bytes(&r, KEY_BYTES+TAG_BYTES), hello.peer[:]) or_return
        noise_exchange(s, &own.private, &hello.peer) or_return
    }
    hello.payload_size = len(r.rest)-TAG_BYTES
    return noise_open(s, r.rest, hello.payload[:hello.payload_size])
}

// shared and ciphertext are what ML-KEM made for the key of the Hello.
@(private)
welcome_write :: proc(s: ^Noise, w: ^Writer, ephemeral: ^Key_Pair, hello: ^Hello, invited: bool, shared, ciphertext, answer: []u8) -> bool {
    noise_point(s, &ephemeral.public, invited)
    noise_exchange(s, &ephemeral.private, &hello.ephemeral) or_return
    put_bytes(w, ephemeral.public[:])
    noise_seal(s, w, ciphertext)
    noise_key(s, shared)
    if !invited { noise_exchange(s, &ephemeral.private, &hello.peer) or_return }
    noise_seal(s, w, answer)
    return true
}

// A failed read spoils the state: it goes on a copy.
@(private)
welcome_read :: proc(s: ^Noise, bytes: []u8, own, ephemeral: ^Key_Pair, seed: []u8, invited: bool, answer: ^[ANSWER_BYTES]u8) -> bool {
    if len(bytes) != WELCOME_BYTES { return false }
    r := Reader{rest = bytes}
    theirs: Key
    copy(theirs[:], take_bytes(&r, KEY_BYTES))
    noise_point(s, &theirs, invited)
    noise_exchange(s, &ephemeral.private, &theirs) or_return
    ciphertext: [KEM_CIPHERTEXT]u8
    noise_open(s, take_bytes(&r, KEM_CIPHERTEXT+TAG_BYTES), ciphertext[:]) or_return
    shared: [mlkem.SHARED_SECRET_SIZE]u8
    defer crypto.zero_explicit(&shared, len(shared))
    if !kem_open(seed, ciphertext[:], shared[:]) { return false }
    noise_key(s, shared[:])
    if !invited { noise_exchange(s, &own.private, &theirs) or_return }
    return noise_open(s, r.rest, answer[:])
}
