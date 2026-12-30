package eco

import "core:crypto"
import field "core:crypto/_fiat/field_curve25519"
import "core:crypto/hash"
import "core:crypto/hkdf"
import "core:crypto/hmac"
import "core:crypto/noise"
import "core:crypto/x25519"
import "deps:blake3"

// CPace, draft-irtf-cfrg-cpace-20 §§ 6 and 7.2, over X25519 with Elligator2 and BLAKE3, byte for byte as Nexus OS
// does it in os/eco/pace. Two that know the same short code get the same key. Who does not know it learns from an
// exchange only whether one guess was right, and nothing to try others on later: so eight characters are enough.
//
// The roles are fixed. The one that joins picks the salt of the session, and the key covers the static key of the
// other, which the pairing that comes next has to prove.
//
//     Find_Code   -> salt, point                      Found_Code   <- static key, point, confirmation

PACE_POINT_DOMAIN :: "CPace255"
PACE_KEY_DOMAIN :: "CPace255_ISK"
PACE_CONTEXT :: "Eco join v2"
PACE_CONFIRM :: "Eco join v2 responder"
PACE_PAD :: 45 // of zeros, so that the code fills a block of its own
FIND_SIZE :: HEADER_SIZE+32+32
FOUND_SIZE :: HEADER_SIZE+32+32+32

// Each part after its length, which is under 128 and so one byte of LEB128.
pace_hash :: proc(parts: ..[]byte) -> [32]byte {
    hasher: blake3.Hasher
    blake3.init(&hasher)
    for part in parts {
        size := [1]byte{byte(len(part))}
        blake3.update(&hasher, size[:])
        blake3.update(&hasher, part)
    }
    sum := blake3.final(&hasher)
    crypto.zero_explicit(&hasher, size_of(hasher))
    return sum
}

pace_session :: proc(sid: u64, salt: []byte) -> (session: [40]byte) {
    put_u64(session[:], sid)
    copy(session[8:], salt)
    return
}

// RFC 9380, Elligator2 with Z = 2, and only the coordinate of the curve of Montgomery. Nothing in it takes longer or
// looks elsewhere for one secret than for another.
pace_map :: proc(raw: [32]byte) -> (point: [32]byte) {
    raw := raw
    loose :: field.fe_relax_cast
    u, x, other, rhs, one, a: field.Tight_Field_Element
    field.fe_one(&one)
    a = {486662, 0, 0, 0, 0}
    field.fe_from_bytes(&u, &raw) // without the highest bit
    field.fe_carry_square(&u, loose(&u))
    field.fe_carry_add(&u, &u, &u)
    field.fe_carry_add(&u, &u, &one)
    field.fe_carry_inv(&u, loose(&u))
    field.fe_carry_mul(&x, loose(&u), loose(&a))
    field.fe_carry_opp(&x, &x)           // -A / (1 + 2 u^2)
    field.fe_carry_add(&other, &x, &a)
    field.fe_carry_opp(&other, &other)   // -A - x
    // x^3 + A x^2 + x is -x (x other - 1).
    field.fe_carry_mul(&rhs, loose(&x), loose(&other))
    field.fe_carry_sub(&rhs, &one, &rhs)
    field.fe_carry_mul(&rhs, loose(&rhs), loose(&x))
    square := field.fe_carry_sqrt_ratio_m1(&u, loose(&rhs), loose(&one))
    field.fe_cond_select(&x, &other, &x, square)
    field.fe_to_bytes(&point, &x)
    field.fe_clear_vec([]^field.Tight_Field_Element{&u, &x, &other, &rhs})
    crypto.zero_explicit(&raw, size_of(raw))
    return
}

pace_share :: proc(code: Invite_Code, sid: u64, salt: []byte, scalar: ^[32]byte) -> (share: [32]byte) {
    code, zeros := code, [PACE_PAD]byte{}
    session := pace_session(sid, salt)
    base := pace_map(pace_hash(transmute([]byte)string(PACE_POINT_DOMAIN), code[:], zeros[:], transmute([]byte)string(PACE_CONTEXT), session[:]))
    x25519.scalarmult(share[:], scalar[:], base[:])
    crypto.zero_explicit(&base, size_of(base))
    return
}

// find and found are the two datagrams, without the confirmation. Not ok: the point of the other is of small order,
// or this end's own.
pace_key :: proc(find, found: []byte, scalar: ^[32]byte, joins: bool) -> (key: [32]byte, ok: bool) {
    salt, a, own, b := find[HEADER_SIZE:][:32], find[HEADER_SIZE+32:][:32], found[HEADER_SIZE:][:32], found[HEADER_SIZE+32:][:32]
    shared: [32]byte
    defer crypto.zero_explicit(&shared, size_of(shared))
    x25519.scalarmult(shared[:], scalar[:], b if joins else a)
    if crypto.is_zero_constant_time(shared[:]) == 1 || crypto.compare_constant_time(a, b) == 1 { return }
    session := pace_session(get_u64(find[8:]), salt)
    return pace_hash(transmute([]byte)string(PACE_KEY_DOMAIN), session[:], shared[:], a, nil, b, own), true
}

pace_confirmation :: proc(key: ^[32]byte) -> (sum: [32]byte) {
    hmac.sum(.BLAKE2S, sum[:], transmute([]byte)string(PACE_CONFIRM), key[:])
    return
}

// The one that joins asks with this. scalar is new for each search.
find_write :: proc(code: Invite_Code, sid: u64, salt, scalar: ^[32]byte) -> (packet: [FIND_SIZE]byte) {
    write_header(packet[:], .Find_Code, sid, 0)
    copy(packet[HEADER_SIZE:], salt[:])
    share := pace_share(code, sid, salt[:], scalar)
    copy(packet[HEADER_SIZE+32:], share[:])
    return
}

// The answer of a computer to a search, also for a wrong code: only who made the search can tell. own is its key.
found_write :: proc(find: []byte, code: Invite_Code, own: [32]byte, scalar: ^[32]byte) -> (packet: [FOUND_SIZE]byte, key: [32]byte, ok: bool) {
    own, sid := own, get_u64(find[8:])
    write_header(packet[:], .Found_Code, sid, 0)
    copy(packet[HEADER_SIZE:], own[:])
    share := pace_share(code, sid, find[HEADER_SIZE:][:32], scalar)
    copy(packet[HEADER_SIZE+32:], share[:])
    key, ok = pace_key(find, packet[:], scalar, false)
    if !ok { return }
    confirmation := pace_confirmation(&key)
    copy(packet[HEADER_SIZE+64:], confirmation[:])
    return
}

// Not ok: it answers another search, or whoever sent it does not know the code.
found_read :: proc(packet, find: []byte, scalar: ^[32]byte) -> (peer, key: [32]byte, ok: bool) {
    if len(packet) != FOUND_SIZE { return }
    head: [HEADER_SIZE]byte
    write_header(head[:], .Found_Code, get_u64(find[8:]), 0)
    if string(packet[:HEADER_SIZE]) != string(head[:]) { return }
    key, ok = pace_key(find, packet, scalar, true)
    if !ok { return }
    confirmation := pace_confirmation(&key)
    if crypto.compare_constant_time(confirmation[:], packet[HEADER_SIZE+64:]) != 1 { return {}, {}, false }
    copy(peer[:], packet[HEADER_SIZE:])
    return peer, key, true
}

// Mixes the key of the code into a pairing before its first message, as MixKeyAndHash of Noise does with one that was
// known before, and then the prologue. The first message of XX goes in clear all the same: it has no secret.
pair_bind :: proc(hs: ^noise.Handshake_State, key, prologue: []byte) {
    state := &hs.symmetric_state
    name, chain: [32]byte
    hash.hash_string_to_buffer(.BLAKE2S, PAIR_SUITE, name[:])
    out: [96]byte
    defer crypto.zero_explicit(&out, size_of(out))
    hkdf.extract_and_expand(.BLAKE2S, name[:], key, nil, out[:])
    copy(chain[:], out[:32])
    for part in ([2][]byte{out[32:64], prologue}) {
        ctx: hash.Context
        hash.init(&ctx, .BLAKE2S)
        hash.update(&ctx, name[:])
        hash.update(&ctx, part)
        hash.final(&ctx, name[:])
    }
    copy(state._ck[:], chain[:])
    copy(state._h[:], name[:])
}
