package eco

import "core:crypto/ecdh"
import "core:crypto/noise"
import "core:encoding/hex"
import "core:testing"

// The vectors that Nexus OS checks in os/eco/core/pair.test.nx, which an independent client of OpenSSL, hashlib and
// libblake3 made. The keys are repeated bytes: 1 and 2 the ephemeral and the static one of who asks, 3 and 4 those of
// the other computer, and 5 and 6 their nonces.
NEXUS_HOST :: "ac01b2209e86354fb853237b5de0f4fab13c7fcbf433a61c019369617fecf10b"
NEXUS_GUEST :: "ce8d3ad1ccb633ec7b70c17814a5c76ecd029685050d344745ba05870e587d59"
NEXUS_FIRST :: "45434f340100000011223344556677880000000000000000a4e09292b651c278b9772c569f5fa9bb13d906b46ab68c9df9dc2b4409f8a209080c5c20" +
    "62f05d74c1f17d94b6ee68e0f760026abd9c31e9e826c0bf719d4db3"
NEXUS_REPLY :: "45434f3402000000112233445566778800000000000000005dfedd3b6bd47f6fa28ee15d969d5bb0ea53774d488bdaf9df1c6e0124b3ef22fe694bce" +
    "9ee4948d6b549f0241137697744f686bfb76e0f0cef27625f26ee55651f1f5ac55996c840aa6f9c7f254078b4c122ad1c3843b79b6cdfcc22518242a" +
    "1c16d505ea3d12b7d371eccd6c3795a3e8dddac3dea46d5640de0ba37feb659d68c7be0c3d"
NEXUS_FINAL :: "45434f34010000001122334455667788010000000000000024c1fca651e2ed6b0cfb252384122d4d8653cf6555ae2e4fbb8cbb20c43f259b29aab041" +
    "47a1cc96b44261c7d577b41ec97a9ee84759555a73f49f1703436944cccff1e4ed529302397f57b5e41e2159897dbc872df5cc81c15a6697fa2db1fa" +
    "3a2737d11b4a4126af"
NEXUS_WAITS :: "45434f340200000011223344556677880100000000000000fdd0e53b02b3e0da4907726654038aabbd"
NEXUS_YES :: "45434f340200000011223344556677880200000000000000bf711fb29b04905f3a4ed5cb79928a4f00"
NEXUS_NO :: "45434f340200000011223344556677880200000000000000bc0c820cbf53fddbc89fa398d749bbe7b0"

// A whole one with the code ABCDEFGH, by os/eco/client and os/eco/core of Nexus OS with the same keys, 5 for the salt and
// 7 and 8 for the scalars. "both:47001:asus" pairs with "Nexus".
CODE_FIND :: "45434f34060000001122334455667788000000000000000005050505050505050505050505050505050505050505050505050505050505058556fe1a" +
    "3ee27db3c5afc3ab54df512b0baf70905247e04ae84a40f798f0d96a"
CODE_FOUND :: "45434f340700000011223344556677880000000000000000ac01b2209e86354fb853237b5de0f4fab13c7fcbf433a61c019369617fecf10b62c4363b" +
    "008eacf31d789d6f35f2e360feec809d0dce530c7cf203dffbbb1162f93488e8e4672a0cc8f2ae46dd85f92d4d3123ece7e564d1eef0b1fa3d5e184f"
CODE_FIRST :: "45434f340800000011223344556677880000000000000000a4e09292b651c278b9772c569f5fa9bb13d906b46ab68c9df9dc2b4409f8a209080c5c20" +
    "62f05d74c1f17d94b6ee68e0f760026abd9c31e9e826c0bf719d4db3"
CODE_REPLY :: "45434f3402000000112233445566778800000000000000005dfedd3b6bd47f6fa28ee15d969d5bb0ea53774d488bdaf9df1c6e0124b3ef22ee009cf7" +
    "59323b5bfa3975a02471480f3b163f8cfde3a3455b0ef3cf379112cf177ecd0db01874cdcb874f65e19929764b3e353e4602ef97dfa7ccf5bd029c15" +
    "5e6950ae6d9c846acbf402996c3f5d633b003a947232ee3341b619dd3e795b6af57a04c4d0"
CODE_FINAL :: "45434f340800000011223344556677880100000000000000f2497705b952fe1113d7c074ba47401149f4b07e7f8e4a6cc245c09e1f9d8a2401e95dc5" +
    "701ed78ea8980851c68b656b5f8b202bc9eaa51c96e4484640d02e38b7563eff363b8ce4091491bae173ab5fbbf8646e74fcb67295c47510505fc40a" +
    "2a4a6de10325e1c9dcf12e147f281d"
CODE_WAITS :: "45434f340200000011223344556677880100000000000000c8cae7de633fd26ce09fda77909cf34002"
CODE_BOTH :: "45434f34020000001122334455667788020000000000000058a413148d8619620e94208cc282a3a735"

filled :: proc(value: byte) -> (bytes: [32]byte) { for &b in bytes { b = value }; return }

filled_key :: proc(value: byte) -> (key: ecdh.Private_Key) {
    bytes := filled(value)
    ensure(ecdh.private_key_set_bytes(&key, .X25519, bytes[:]))
    return
}

unhex :: proc(text: string) -> []byte {
    bytes, ok := hex.decode(transmute([]byte)text, context.temp_allocator)
    ensure(ok == nil)
    return bytes
}

hex_text :: proc(bytes: []byte) -> string { return string(hex.encode(bytes, context.temp_allocator)) }

@(test)
the_exchange_of_a_code_is_that_of_nexus :: proc(t: ^testing.T) {
    code, _ := parse_invite("ABCDEFGH")
    sid := get_u64(unhex("1122334455667788"))
    salt, guest, host := filled(5), filled(7), filled(8)
    find := find_write(code, sid, &salt, &guest)
    testing.expect_value(t, hex_text(find[HEADER_SIZE+32:]), "8556fe1a3ee27db3c5afc3ab54df512b0baf70905247e04ae84a40f798f0d96a")
    own: [32]byte
    copy(own[:], unhex(NEXUS_HOST))
    found, key, ok := found_write(find[:], code, own, &host)
    testing.expect(t, ok)
    testing.expect_value(t, hex_text(found[HEADER_SIZE+32:][:32]), "62c4363b008eacf31d789d6f35f2e360feec809d0dce530c7cf203dffbbb1162")
    testing.expect_value(t, hex_text(key[:]), "2d71aa87dfb25976ff62e6c3931414f998bd677756d6e0c6d23c3df028458aa5")
    testing.expect(t, find[4] == 6 && found[4] == 7, "the kinds of Eco 5")
    peer, same, read := found_read(found[:], find[:], &guest)
    testing.expect(t, read && peer == own && same == key)
}

// With a wrong code the answer looks the same, and who asked can only tell that this guess was wrong. A recording of
// both datagrams confirms no other guess: that takes the scalar of who asked, which it does not have.
@(test)
a_wrong_code_gives_one_guess :: proc(t: ^testing.T) {
    right, _ := parse_invite("AAAAAAAA")
    wrong, _ := parse_invite("AAAAAAAB")
    own := filled(9)
    salt, scalar, host, other := filled(1), filled(2), filled(3), filled(4)
    find := find_write(wrong, 42, &salt, &scalar)
    found, key, ok := found_write(find[:], right, own, &host)
    testing.expect(t, ok && len(found) == FOUND_SIZE)
    _, _, read := found_read(found[:], find[:], &scalar)
    testing.expect(t, !read)
    // The right code afterwards, with the same scalar and without: the other point is still made of the first guess.
    again := find_write(right, 42, &salt, &scalar)
    _, late, _ := found_read(found[:], again[:], &scalar)
    testing.expect(t, late != key)
    find = find_write(right, 42, &salt, &scalar)
    found, key, _ = found_write(find[:], right, own, &host)
    _, _, read = found_read(found[:], find[:], &other)
    testing.expect(t, !read, "a recording is not enough, though it has the right code")
    _, _, read = found_read(found[:], find[:], &scalar)
    testing.expect(t, read)
    // Nothing of it can be changed: the session, the salt, the key of the computer, the points and the confirmation.
    for at in ([]int{8, HEADER_SIZE, HEADER_SIZE+31, HEADER_SIZE+32, HEADER_SIZE+64, FOUND_SIZE-1}) {
        changed := found
        changed[at] ~= 1
        _, _, read = found_read(changed[:], find[:], &scalar)
        testing.expectf(t, !read, "byte %d of the answer", at)
    }
    for at in ([]int{8, HEADER_SIZE, HEADER_SIZE+32}) {
        changed := find
        changed[at] ~= 1
        _, _, read = found_read(found[:], changed[:], &scalar)
        testing.expectf(t, !read, "byte %d of the search", at)
    }
    // Two searches for the same code have nothing in common.
    more := filled(6)
    testing.expect(t, string(find[HEADER_SIZE+32:]) != string(pace_share_text(right, 42, &more, &scalar)))
}

pace_share_text :: proc(code: Invite_Code, sid: u64, salt, scalar: ^[32]byte) -> []byte {
    share := pace_share(code, sid, salt[:], scalar)
    out := make([]byte, 32, context.temp_allocator)
    copy(out, share[:])
    return out
}

@(test)
points_of_small_order_are_refused :: proc(t: ^testing.T) {
    code, _ := parse_invite("ABCDEFGH")
    own, scalar := filled(4), filled(8)
    for n in ([]byte{0, 1, 128, 129}) {
        find: [FIND_SIZE]byte
        write_header(find[:], .Find_Code, 7, 0)
        find[HEADER_SIZE+32], find[HEADER_SIZE+63] = n & 1, n & 128
        _, _, ok := found_write(find[:], code, own, &scalar)
        testing.expectf(t, !ok, "%d", n)
    }
}

// A whole pairing by address makes the datagrams of Nexus, and shows the same digits.
@(test)
a_pairing_by_address_is_that_of_nexus :: proc(t: ^testing.T) {
    first, reply, final := unhex(NEXUS_FIRST), unhex(NEXUS_REPLY), unhex(NEXUS_FINAL)
    s_i, e_i, s_r, e_r := filled_key(2), filled_key(1), filled_key(4), filled_key(3)
    n_i, n_r := filled(5), filled(6)
    guest, host: noise.Handshake_State
    defer { noise.handshake_reset(&guest); noise.handshake_reset(&host) }
    testing.expect(t, noise.handshake_init(&guest, true, first[:16], &s_i, nil, PAIR_SUITE, _e = &e_i) == .Ok)
    testing.expect(t, noise.handshake_init(&host, false, first[:16], &s_r, nil, PAIR_SUITE, _e = &e_r) == .Ok)
    out: [PAIR_REPLY_MAX]byte
    p1, _ := pair_write_first(&guest, n_i[:], out[:])
    testing.expect_value(t, hex_text(p1), NEXUS_FIRST[2*HEADER_SIZE:])
    commit: [32]byte
    testing.expect(t, pair_read_first(&host, first[HEADER_SIZE:], &commit))
    p2, _ := pair_write_nonce(&host, n_r[:], transmute([]byte)string("Nexus"), out[:])
    testing.expect_value(t, hex_text(p2), NEXUS_REPLY[2*HEADER_SIZE:])
    nonce: [32]byte
    name: [PAIR_LABEL_MAX]byte
    size, ok := pair_read_nonce(&guest, reply[HEADER_SIZE:], .Handshake_Pending, &nonce, name[:])
    testing.expect(t, ok && string(name[:size]) == "Nexus")
    // Its client does not clean the name as this one would, and the other end does.
    said: [PAIR_NONCE+9]byte
    copy(said[:], n_i[:])
    copy(said[PAIR_NONCE:], "asus lab!")
    p3, _ := noise.handshake_write_message(&guest, said[:], out[:])
    testing.expect_value(t, hex_text(p3), NEXUS_FINAL[2*HEADER_SIZE:])
    check: Pair_Check
    size, check = pair_read_final(&host, final[HEADER_SIZE:], commit[:], &nonce, name[:])
    testing.expect(t, check == .Ok && string(name[:size]) == "asuslab")
    peer: [32]byte
    ecdh.public_key_bytes(&host.rs, peer[:])
    testing.expect_value(t, hex_text(peer[:]), NEXUS_GUEST)
    code_i, code_r := pair_session_code(&guest, n_i[:], n_r[:]), pair_session_code(&host, n_i[:], n_r[:])
    testing.expect(t, string(code_i[:]) == "7886-7422" && code_i == code_r)
    // What the owner decided, as Nexus says it.
    cipher: noise.Cipher_States
    defer noise.cipherstates_reset(&cipher)
    testing.expect(t, noise.handshake_split(&guest, &cipher) == .Ok)
    for entry in ([]struct { text: string, status: Pair_Status }{{NEXUS_WAITS, .Pending}, {NEXUS_YES, .Approved}, {NEXUS_NO, .Denied}}) {
        packet, plain := unhex(entry.text), [1]byte{}
        header, valid := parse_header(packet)
        testing.expect(t, valid && noise.cipherstates_set_n(&cipher, false, header.nonce) == .Ok)
        _, opened := noise.open_message(&cipher, packet[:HEADER_SIZE], packet[HEADER_SIZE:], plain[:])
        testing.expect(t, opened == .Ok && Pair_Status(plain[0]) == entry.status)
    }
}

// The pairing that follows takes the key of the code, and nobody has digits to compare.
@(test)
a_pairing_with_a_code_is_that_of_nexus :: proc(t: ^testing.T) {
    code, _ := parse_invite("abcd efgh")
    salt, scalar, answers := filled(5), filled(7), filled(8)
    s_i, e_i, s_r, e_r := filled_key(2), filled_key(1), filled_key(4), filled_key(3)
    n_i, n_r := filled(5), filled(6)
    own: [32]byte
    ecdh.private_key_public_bytes(&s_r, own[:])
    find := find_write(code, get_u64(unhex("1122334455667788")), &salt, &scalar)
    testing.expect_value(t, hex_text(find[:]), CODE_FIND)
    found, key, _ := found_write(find[:], code, own, &answers)
    testing.expect_value(t, hex_text(found[:]), CODE_FOUND)
    first, reply, final := unhex(CODE_FIRST), unhex(CODE_REPLY), unhex(CODE_FINAL)
    guest, host: noise.Handshake_State
    defer { noise.handshake_reset(&guest); noise.handshake_reset(&host) }
    for hs, i in ([]^noise.Handshake_State{&guest, &host}) {
        testing.expect(t, noise.handshake_init(hs, i == 0, first[:16], &s_i if i == 0 else &s_r, nil, PAIR_SUITE, _e = &e_i if i == 0 else &e_r) == .Ok)
        pair_bind(hs, key[:], first[:16])
    }
    out: [PAIR_REPLY_MAX]byte
    p1, _ := pair_write_first(&guest, n_i[:], out[:])
    testing.expect_value(t, hex_text(p1), CODE_FIRST[2*HEADER_SIZE:])
    commit, nonce: [32]byte
    testing.expect(t, pair_read_first(&host, first[HEADER_SIZE:], &commit))
    p2, _ := pair_write_nonce(&host, n_r[:], transmute([]byte)string("Nexus"), out[:])
    testing.expect_value(t, hex_text(p2), CODE_REPLY[2*HEADER_SIZE:])
    name: [PAIR_LABEL_MAX]byte
    _, ok := pair_read_nonce(&guest, reply[HEADER_SIZE:], .Handshake_Pending, &nonce, name[:])
    testing.expect(t, ok)
    p3, _ := pair_write_nonce(&guest, n_i[:], transmute([]byte)string("both:47001:asus"), out[:])
    testing.expect_value(t, hex_text(p3), CODE_FINAL[2*HEADER_SIZE:])
    size, check := pair_read_final(&host, final[HEADER_SIZE:], commit[:], &nonce, name[:])
    testing.expect(t, check == .Ok && return_port(string(name[:size])) == 47001)
    cipher: noise.Cipher_States
    defer noise.cipherstates_reset(&cipher)
    testing.expect(t, noise.handshake_split(&guest, &cipher) == .Ok)
    for entry in ([]struct { text: string, status: Pair_Status }{{CODE_WAITS, .Pending}, {CODE_BOTH, .Both}}) {
        packet, plain := unhex(entry.text), [1]byte{}
        header, valid := parse_header(packet)
        testing.expect(t, valid && noise.cipherstates_set_n(&cipher, false, header.nonce) == .Ok)
        _, opened := noise.open_message(&cipher, packet[:HEADER_SIZE], packet[HEADER_SIZE:], plain[:])
        testing.expect(t, opened == .Ok && Pair_Status(plain[0]) == entry.status)
    }
    // Without the key of the code, or with another, nothing of the other end can be read.
    for wrong in ([]bool{false, true}) {
        stranger: noise.Handshake_State
        defer noise.handshake_reset(&stranger)
        testing.expect(t, noise.handshake_init(&stranger, true, first[:16], &s_i, nil, PAIR_SUITE, _e = &e_i) == .Ok)
        if wrong { other := filled(1); pair_bind(&stranger, other[:], first[:16]) }
        _, _ = pair_write_first(&stranger, n_i[:], out[:])
        _, ok = pair_read_nonce(&stranger, reply[HEADER_SIZE:], .Handshake_Pending, &nonce, name[:])
        testing.expect(t, !ok)
    }
}
