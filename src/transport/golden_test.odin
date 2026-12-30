package transport

import "core:crypto/_mlkem"
import "core:encoding/endian"
import "core:encoding/hex"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:testing"

// golden.txt has two sessions of NX-WAN, byte by byte, with the secrets of both ends. It is the one of Nexus OS, where
// os/net/nxwan makes the same bytes.

@(private) GOLDEN :: #load("golden.txt", string)

@(private)
golden :: proc(parts: ..string) -> string {
    name := strings.concatenate(parts, context.temp_allocator)
    text := GOLDEN
    for line in strings.split_lines_iterator(&text) {
        if strings.has_prefix(line, name) && strings.has_prefix(line[len(name):], " = ") { return line[len(name)+3:] }
    }
    return ""
}

@(private)
golden_bytes :: proc(parts: ..string) -> []u8 {
    bytes, ok := hex.decode(transmute([]u8)golden(..parts), context.temp_allocator)
    ensure(ok == nil)
    return bytes
}

@(private)
golden_key :: proc(parts: ..string) -> (key: Key) { copy(key[:], golden_bytes(..parts)); return }

@(private)
golden_id :: proc(parts: ..string) -> u64 { return endian.unchecked_get_u64le(golden_bytes(..parts)) }

@(private)
golden_same :: proc(t: ^testing.T, what: string, got, want: []u8, loc := #caller_location) {
    testing.expectf(t, len(want) > 0 && slice.equal(got, want), "%s: not the bytes of golden.txt", what, loc = loc)
}

@(test)
a_handshake_makes_the_bytes_of_golden_txt :: proc(t: ^testing.T) {
    for p in ([]string{"ik.", "nk."}) {
        invited := p == "nk."
        label := golden(p, "label")
        own, acceptor := key_pair_from(golden_key(p, "opener.secret")), key_pair_from(golden_key(p, "acceptor.secret"))
        golden_same(t, "the public key of the opener", own.public[:], golden_bytes(p, "opener.public"))
        golden_same(t, "the public key of the acceptor", acceptor.public[:], golden_bytes(p, "acceptor.public"))
        secret := golden_key(p, "invitation") if invited else Key{}
        id, theirs := golden_id(p, "opener.id"), golden_id(p, "acceptor.id")
        setup: [SETUP_BYTES]u8 // 1024 streams, 64 KiB ahead in each
        endian.unchecked_put_u32le(setup[:], 1024)
        endian.unchecked_put_u32le(setup[4:], 65536)

        // The opener
        ephemeral := key_pair_from(golden_key(p, "opener.ephemeral"))
        seed := slice.concatenate([][]u8{golden_bytes(p, "opener.kem.d"), golden_bytes(p, "opener.kem.z")}, context.temp_allocator)
        state := noise_begin(invited, id, label, acceptor.public)
        message: [HELLO_MOST]u8
        w := Writer{buffer = message[:]}
        payload := slice.concatenate([][]u8{setup[:], golden_bytes(p, "claim")}, context.temp_allocator)
        testing.expect(t, hello_write(&state, &w, &own, &ephemeral, seed, &acceptor.public, &secret if invited else nil, payload))

        // The acceptor
        there := noise_begin(invited, id, label, acceptor.public)
        hello: Hello
        testing.expect(t, hello_read(&there, message[:w.used], &acceptor, &secret if invited else nil, &hello))
        testing.expect(t, slice.equal(hello.payload[:hello.payload_size], payload) && hello.peer == ({} if invited else own.public))
        kem: _mlkem.Encapsulation_Key
        testing.expect(t, _mlkem.encapsulation_key_set_bytes(&kem, _mlkem.K_768, hello.kem[:]))
        shared: Key
        ciphertext: [KEM_CIPHERTEXT]u8
        _mlkem.kem_encaps_internal(shared[:], ciphertext[:], &kem, golden_bytes(p, "acceptor.kem.m"))
        answer: [ANSWER_BYTES]u8
        endian.unchecked_put_u64le(answer[:], theirs)
        copy(answer[8:], setup[:])
        second := key_pair_from(golden_key(p, "acceptor.ephemeral"))
        welcome: [HEADER_BYTES+WELCOME_BYTES]u8
        header_write(welcome[:], id, .Welcome)
        back := Writer{buffer = welcome[:], used = HEADER_BYTES}
        testing.expect(t, welcome_write(&there, &back, &second, &hello, invited, shared[:], ciphertext[:], answer[:]))
        read: [ANSWER_BYTES]u8
        testing.expect(t, welcome_read(&state, welcome[HEADER_BYTES:], &own, &ephemeral, seed, invited, &read) && read == answer)
        keys, same := noise_split(&state), noise_split(&there)
        testing.expect_value(t, keys, same)
        golden_same(t, "the key of the opener", keys[0][:], golden_bytes(p, "key.opener"))
        golden_same(t, "the key of the acceptor", keys[1][:], golden_bytes(p, "key.acceptor"))

        // The datagrams, with an endpoint that sends the Hello as it does any other.
        world: World
        world_init(&world, 1)
        defer world_destroy(&world)
        e := world.endpoints[0]
        opener := peer_make(e)
        delete_key(&e.ids, opener.id)
        opener.id, opener.state, opener.opened = id, .Connecting, true
        e.ids[id] = opener
        h := opener.handshake
        h.invited, h.mac, h.size = invited, mac_key(acceptor.public), copy(h.message[:], message[:w.used])
        candidate_add(h, address_memory(0))
        ends := [2]Secure{secure_make(keys, true), secure_make(keys, false)}
        for i := 0; ; i += 1 {
            name := fmt.tprintf("%swire.%d.", p, i)
            want := golden_bytes(name, "bytes")
            if len(want) == 0 { testing.expect(t, i > 5); break }
            to_acceptor := golden(name, "to") == "acceptor"
            #partial switch Packet(want[8]) {
            case .Hello:
                part := int(want[9])
                if part == 0 { e.batch_count = 0; hello_send(opener, &h.candidates[0]) }
                testing.expect(t, part < e.batch_count)
                golden_same(t, name, e.batch[part].bytes, want)
            case .Retry: copy(h.candidates[0].cookie[:], want[HEADER_BYTES:])
            case .Welcome: golden_same(t, name, welcome[:], want)
            case .Data:
                out := slice.clone(want, context.temp_allocator)
                body, tag := out[HEADER_BYTES:len(out)-TAG_BYTES], out[len(out)-TAG_BYTES:]
                number := endian.unchecked_get_u64le(want[8:]) >> 8
                testing.expect(t, secure_open(&ends[1 if to_acceptor else 0], number, out[:HEADER_BYTES], body, tag), name)
                golden_same(t, name, body, golden_bytes(name, "plain"))
                header_write(out, theirs if to_acceptor else id, .Data, number)
                secure_seal(&ends[0 if to_acceptor else 1], number, out[:HEADER_BYTES], body, tag)
                golden_same(t, name, out, want)
            case: testing.expect(t, false, name)
            }
        }
        e.batch_count = 0
    }
}

@(test)
the_frames_of_golden_txt_are_understood :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 1)
    defer world_destroy(&w)
    e := w.endpoints[0]
    ends: [2]^Peer // the opener, and the acceptor
    for &p, i in ends {
        p = peer_make(e)
        p.opened, p.remote, p.address = i == 0, 1, address_memory(0)
        p.secure = secure_make({golden_key("ik.key.opener"), golden_key("ik.key.acceptor")}, i == 0)
        delete_key(&e.ids, p.id)
        p.id = golden_id("ik.opener.id" if i == 0 else "ik.acceptor.id")
        e.ids[p.id] = p
        peer_begin(p)
        peer_connected(p, nil)
        // As if it had sent what the other end acknowledges.
        for &sent in p.sent { sent.state = .Quiet }
        p.counter, p.tail, p.kept, p.limits = 100, 100, 100, {streams = 1024, window = 65536}
    }
    stream, _ := stream_open(e, peer_handle(ends[0]))
    stream, _ = stream_open(e, peer_handle(ends[0]))
    clear(&e.events)
    for i in 5..<24 {
        name := fmt.tprintf("ik.wire.%d.", i)
        p := ends[1 if golden(name, "to") == "acceptor" else 0]
        before := p.stats.packets_received
        packet_receive(e, golden_bytes(name, "bytes"), address_memory(0))
        testing.expect_value(t, p.stats.packets_received, before+1)
        testing.expectf(t, p.state == .Connected || i >= 22, "%s", name)
    }
    messages, opened := 0, 0
    first, closed: Event
    for event in e.events {
        #partial switch event.kind {
        case .Message: messages += 1
        case .Opened: opened += 1; if opened == 1 { first = event }
        case .Disconnected: closed = event
        }
    }
    testing.expect_value(t, messages, 2)
    testing.expect_value(t, opened, 2)
    testing.expect(t, closed.reason == .Closed && closed.code == 9)
    buffer: [4096]u8
    hola, whole, _, _ := stream_read_message(e, first.stream, buffer[:])
    testing.expect(t, whole && string(hola) == "hola")
    // Those that no session has.
    for name in ([]string{"grant", "streams", "introduce", "introduced", "agree"}) {
        p := ends[1]
        p.state = .Connected
        testing.expect(t, body_receive(p, golden_bytes("frame.", name), p.newest+1, address_memory(0)), name)
    }
}

@(test)
the_other_datagrams_and_the_keys_of_later_epochs_are_those_of_golden_txt :: proc(t: ^testing.T) {
    relayed: [HEADER_BYTES]u8
    header_write(relayed[:], 0x1122334455667788, .Relay)
    golden_same(t, "relay", slice.concatenate([][]u8{relayed[:], golden_bytes("relay.inner")}, context.temp_allocator), golden_bytes("relay.bytes"))
    header_write(relayed[:], 0, .Punch)
    golden_same(t, "punch", relayed[:], golden_bytes("punch.bytes"))
    first := golden_key("rekey.0.key")
    ends := [2]Secure{secure_make({first, first}, true, 512), secure_make({first, first}, false, 512)}
    for epoch in 0..<3 {
        name := fmt.tprintf("rekey.%d.", epoch)
        want := golden_bytes(name, "bytes")
        out := slice.clone(want, context.temp_allocator)
        end := len(out)-TAG_BYTES
        number := endian.unchecked_get_u64le(want[8:]) >> 8
        testing.expect(t, secure_open(&ends[1], number, out[:HEADER_BYTES], out[HEADER_BYTES:end], out[end:]), name)
        secure_seal(&ends[0], number, out[:HEADER_BYTES], out[HEADER_BYTES:end], out[end:])
        golden_same(t, name, out, want)
        golden_same(t, name, ends[0].send.key[:], golden_bytes(name, "key"))
    }
}
