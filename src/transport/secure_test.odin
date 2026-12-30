package transport

import "core:testing"

@(test)
the_accepting_end_judges_a_proven_key_and_its_claim_before_it_takes_anything :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 2)
    defer world_destroy(&w)
    world_conditions(&w, {latency = 0.02})
    server, client := w.endpoints[0], w.endpoints[1]
    claim: [CLAIM_BYTES+1]u8
    for &b, i in claim { b = u8(i) }
    desc := Connect_Desc{peer = w.keys[0].public, claim = claim[:], addresses = {address_memory(0)}}
    _, err := endpoint_connect(client, desc)
    testing.expect_value(t, err, Error.Invalid)

    // Refused: the opener hears nothing, however often it asks, and the application is asked once a second.
    w.admitted = false
    desc.claim = claim[:CLAIM_BYTES]
    start := w.sim.now
    a: Connection
    a, err = endpoint_connect(client, desc)
    testing.expect_value(t, err, Error.None)
    testing.expect_value(t, message_send(client, a, 0, []u8{1}), Error.Gone)
    event, found := world_wait(&w, 1, .Disconnected)
    testing.expect(t, found && event.reason == .Connect_Timeout && w.sim.now-start > 4.9)
    for _ in 0..<500 {
        world_step(&w)
        testing.expect(t, len(server.events) == 0 && len(client.events) == 0, "nothing was connected")
    }
    testing.expect(t, w.asked >= 4 && w.asked <= 6)
    testing.expect_value(t, w.peer, w.keys[1].public)
    testing.expect_value(t, w.claim, string(claim[:CLAIM_BYTES]))

    // It may be allowed while it asks.
    a, err = endpoint_connect(client, desc)
    for _ in 0..<1200 { world_step(&w) }
    w.admitted = true
    event, found = world_wait(&w, 1, .Connected, 2)
    testing.expect(t, found && event.connection == a)
    endpoint_abort(client, a)
    for _ in 0..<100 { world_step(&w) }

    // Accepted: the opener hears it after two round trips, one of them for the cookie, and what it sends then is
    // taken.
    w.admitted = true
    start = w.sim.now
    a, err = endpoint_connect(client, desc)
    testing.expect_value(t, err, Error.None)
    event, found = world_wait(&w, 1, .Connected)
    testing.expect(t, found && event.peer == w.keys[0].public && w.sim.now-start < 0.087)
    testing.expect_value(t, message_send(client, a, 0, []u8{1}), Error.None)
    event, found = world_wait(&w, 0, .Connected)
    testing.expect(t, found && event.peer == w.keys[1].public && string(event.data) == string(claim[:CLAIM_BYTES]))
    event, found = world_wait(&w, 0, .Message)
    testing.expect(t, found && w.sim.now-start < 0.108, "half a round trip after the opener knew")
}

// Whether a connect ends in a connection, and why not.
@(private)
try_connect :: proc(w: ^World, desc: Connect_Desc, from := 1) -> Disconnect_Reason {
    desc := desc
    if desc.addresses == nil && desc.coordinator == 0 { desc.addresses = {address_memory(0)} }
    c, _ := endpoint_connect(w.endpoints[from], desc)
    for _ in 0..<6000 {
        world_step(w)
        for event in w.endpoints[from].events {
            if event.connection != c { continue }
            if event.kind == .Connected { for _ in 0..<50 { world_step(w) }; return .None }
            if event.kind == .Disconnected { return event.reason }
        }
    }
    return .Timeout
}

@(test)
only_the_right_key_and_a_live_invitation_connect :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 3, {connect_timeout = 1})
    defer world_destroy(&w)
    world_conditions(&w, {latency = 0.01})
    secret, wrong := key_pair().private, key_pair().private
    server := w.keys[0].public
    testing.expect_value(t, try_connect(&w, {peer = w.keys[2].public}), Disconnect_Reason.Connect_Timeout)
    testing.expect_value(t, w.sim.endpoints[0].line.stats.sent, 0)
    testing.expect_value(t, try_connect(&w, {peer = w.keys[2].public, addresses = {address_memory(2)}}), Disconnect_Reason.None)
    testing.expect_value(t, try_connect(&w, {peer = server, addresses = {address_memory(9)}}), Disconnect_Reason.Connect_Timeout)
    w.asked = 0
    testing.expect_value(t, try_connect(&w, {peer = server, secret = secret}), Disconnect_Reason.Connect_Timeout)
    testing.expect_value(t, w.asked, 0)
    endpoint_invite(w.endpoints[0], secret)
    testing.expect_value(t, try_connect(&w, {peer = server, secret = wrong}), Disconnect_Reason.Connect_Timeout)
    testing.expect_value(t, try_connect(&w, {peer = w.keys[2].public}), Disconnect_Reason.Connect_Timeout)
    testing.expect_value(t, w.asked, 0)
    testing.expect_value(t, try_connect(&w, {peer = server, secret = secret, claim = {5}}, 2), Disconnect_Reason.None)
    testing.expect_value(t, w.asked, 2) // for the handshake, and when it was no copy
    testing.expect(t, w.peer == {} && w.claim == "\x05", "an invitation proves no key")
    testing.expect_value(t, try_connect(&w, {peer = server, secret = secret}), Disconnect_Reason.Connect_Timeout)
    testing.expect_value(t, try_connect(&w, {peer = server}), Disconnect_Reason.None)
}

// Who speaks another protocol, or finds no room, hears what who has a wrong key does.
@(test)
another_protocol_and_a_full_endpoint_are_silent :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 3, {max_connections = 1, connect_timeout = 0.5})
    defer world_destroy(&w)
    endpoint_destroy(w.endpoints[2])
    world_endpoint(&w, 2, {protocol = "test 2", connect_timeout = 0.5})
    testing.expect_value(t, try_connect(&w, {peer = w.keys[0].public}, 2), Disconnect_Reason.Connect_Timeout)
    testing.expect_value(t, w.asked, 0)
    endpoint_destroy(w.endpoints[2])
    world_endpoint(&w, 2, {connect_timeout = 0.5})
    testing.expect_value(t, try_connect(&w, {peer = w.keys[0].public}, 1), Disconnect_Reason.None)
    testing.expect_value(t, try_connect(&w, {peer = w.keys[0].public}, 2), Disconnect_Reason.Connect_Timeout)
    e: Endpoint
    long: [PROTOCOL_BYTES+1]u8
    testing.expect(t, !endpoint_init(&e, {transport = sim_transport(&w.sim, 0), protocol = string(long[:])}))
}

// A Hello of endpoint 1 for endpoint 0, which never sees it, in its parts and with no cookie.
@(private)
Recorded :: struct {
    id: u64,
    parts: [PARTS_MOST]struct { bytes: [PACKET_BYTES]u8, size: int },
    count: int,
}

@(private)
hello_of :: proc(w: ^World, desc: Connect_Desc) -> (hello: Recorded) {
    desc, e := desc, w.endpoints[1]
    desc.peer, desc.addresses = w.keys[0].public, {address_memory(0)}
    c, _ := endpoint_connect(e, desc)
    p := peer_from(e, c)
    ensure(e.batch_count == 0)
    p.handshake.candidates[0].cookie = {0 = 1}
    hello_send(p, &p.handshake.candidates[0])
    hello.id, hello.count = p.id, e.batch_count
    for d, i in e.batch[:e.batch_count] {
        part := &hello.parts[i]
        part.size = copy(part.bytes[:], d.bytes)
        for &b in part.bytes[HEADER_BYTES:HELLO_HEADER] { b = 0 }
        remac(w.endpoints[0], part.bytes[:part.size])
    }
    e.batch_count = 0
    endpoint_abort(e, c)
    return
}

@(private)
remac :: proc(e: ^Endpoint, bytes: []u8) {
    mac := mac_of(&e.guard.mac, bytes[:len(bytes)-MAC_BYTES])
    copy(bytes[len(bytes)-MAC_BYTES:], mac[:])
}

// As its sender would after a Retry to this address.
@(private)
prove :: proc(e: ^Endpoint, hello: ^Recorded, from: Address) {
    cookie := cookie_of(&e.guard, from, hello.id, u64(e.now/COOKIE_SECONDS)+1)
    for &part in hello.parts[:hello.count] {
        copy(part.bytes[HEADER_BYTES:], cookie[:])
        remac(e, part.bytes[:part.size])
    }
}

// Hands a datagram to an endpoint as if it came from this address.
@(private)
forge :: proc(e: ^Endpoint, bytes: []u8, from: Address) {
    buffer: [PACKET_BYTES]u8
    packet_receive(e, buffer[:copy(buffer[:], bytes)], from)
}

@(private)
forge_hello :: proc(e: ^Endpoint, hello: ^Recorded, from: Address) {
    for &part in hello.parts[:hello.count] { forge(e, part.bytes[:part.size], from) }
}

// Copies of old Hellos make no connection, never get back more than they bring, and give their
// slots to who does answer.
@(test)
replayed_hellos_connect_nobody_and_keep_no_slot :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 3, {max_connections = 2})
    defer world_destroy(&w)
    server := w.endpoints[0]
    world_step(&w)
    hellos: [6]Recorded
    for &h, i in hellos { h = hello_of(&w, {}); if i%2 == 0 { prove(server, &h, address_memory(2)) } }
    spent: Spent
    tap: Tap
    spent_tap(&tap, &spent, server)
    sent := 0
    for round in 0..<100 {
        hello := &hellos[round%len(hellos)]
        for &part in hello.parts[:hello.count] { sent += part.size }
        forge_hello(server, hello, address_memory(2))
        world_step(&w)
        testing.expect(t, len(server.events) == 0, "the application hears nothing")
        testing.expect(t, spent.all <= sent, "it gets no more than it brings")
    }
    testing.expect(t, spent.all > 0)
    testing.expect_value(t, try_connect(&w, {peer = w.keys[0].public}), Disconnect_Reason.None)
}

// Hellos from made-up addresses never bring back their cookies: they cost no key exchange, and nothing is kept.
@(test)
a_flood_of_made_up_addresses_costs_no_exchange :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 2)
    defer world_destroy(&w)
    server := w.endpoints[0]
    world_step(&w)
    tokens := server.guard.tokens
    hello := hello_of(&w, {})
    stolen := hello
    prove(server, &stolen, address_ip4(9, 9, 9, 9, 5))
    for i in 0..<200 {
        forge_hello(server, &hello, address_ip4(9, 9, 9, u8(i+1), 5))
        // A cookie serves only the address and the ConnID that it was made for.
        forge_hello(server, &stolen, address_ip4(9, 9, 8, u8(i+1), 5))
    }
    testing.expect(t, server.guard.tokens == tokens && server.partials == {} && w.asked == 0)
    // And not for long.
    w.sim.now += 2*COOKIE_SECONDS
    world_step(&w)
    forge_hello(server, &stolen, address_ip4(9, 9, 9, 9, 5))
    testing.expect_value(t, w.asked, 0)
    prove(server, &stolen, address_ip4(9, 9, 9, 9, 5))
    forge_hello(server, &stolen, address_ip4(9, 9, 9, 9, 5))
    testing.expect_value(t, w.asked, 1)
}

// Wrong guesses of a secret cost their address and no other.
@(test)
wrong_secrets_cost_their_address :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 3)
    defer world_destroy(&w)
    secret := key_pair().private
    endpoint_invite(w.endpoints[0], secret)
    server := w.endpoints[0]
    world_step(&w)
    exchanges := server.guard.tokens
    for _ in 0..<30 {
        guess := hello_of(&w, {secret = key_pair().private})
        prove(server, &guess, address_memory(2))
        forge_hello(server, &guess, address_memory(2))
    }
    testing.expect_value(t, exchanges-server.guard.tokens, FAILED_BURST)
    testing.expect_value(t, server.stats.deferred, u64(2*(30-FAILED_BURST)))
    testing.expect_value(t, try_connect(&w, {peer = w.keys[0].public, secret = secret}), Disconnect_Reason.None)
}

// Changed, repeated or cut datagrams of a connection are dropped, and the rest go on.
@(test)
tampered_datagrams_are_dropped :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 2)
    defer world_destroy(&w)
    a, _, _ := world_connect(t, &w)
    Tamper :: struct { count: int, last: [PACKET_BYTES]u8, size: int, inner: Transport }
    tamper := Tamper{inner = w.endpoints[1].desc.transport}
    tap := Tap{inner = tamper.inner, data = &tamper, sends = proc(data: rawptr, datagram: ^Datagram) -> bool {
        x := (^Tamper)(data)
        x.count += 1
        switch x.count%4 {
        case 0: datagram.bytes[x.count*7%len(datagram.bytes)] ~= 1
        case 1: datagram.bytes = datagram.bytes[:len(datagram.bytes)-1]
        case 2:
            again := [2]Datagram{datagram^, datagram^}
            x.inner.send(x.inner.data, again[:])
            return false
        }
        return true
    }}
    w.endpoints[1].desc.transport = tap_transport(&tap)
    s, _ := stream_open(w.endpoints[1], a)
    data, buffer: [50_000]u8
    for &b, i in data { b = pattern(0, i) }
    stream_write(w.endpoints[1], s, data[:])
    stream_finish(w.endpoints[1], s)
    got, ended := 0, false
    for w.sim.now < 60 && !ended {
        world_step(&w)
        for event in w.endpoints[0].events {
            if event.kind != .Stream { continue }
            n: int
            n, ended, _ = stream_read(w.endpoints[0], event.stream, buffer[got:])
            got += n
        }
    }
    testing.expect(t, ended && got == len(data) && buffer == data)
    testing.expect(t, w.endpoints[0].stats.invalid > 10)
}

// The keys change every REKEY_INTERVAL datagrams at both ends, across which late datagrams still open.
@(test)
the_keys_change_without_a_gap :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 2)
    defer world_destroy(&w)
    a, b, _ := world_connect(t, &w)
    for _ in 0..<100 { world_step(&w) }
    // Both ends as after most of an interval, twice.
    for round in u64(1)..=2 {
        p, q := peer_from(w.endpoints[1], a), peer_from(w.endpoints[0], b)
        world_conditions(&w, {})
        for _ in 0..<100 { world_step(&w) }
        jump := round*REKEY_INTERVAL-50-p.counter
        p.counter += jump
        p.tail, p.kept, p.largest_acked = p.counter, p.counter, p.counter
        q.newest = p.counter-1
        q.ack_known = p.counter
        q.bits = max(u64)
        key := p.secure.send.key
        world_conditions(&w, {latency = 0.01, jitter = 0.005})
        got := 0
        for i in 0..<200 {
            if i < 100 { message_send(w.endpoints[1], a, 0, []u8{u8(i)}) }
            world_step(&w)
            for event in w.endpoints[0].events { if event.kind == .Message { got += 1 } }
        }
        testing.expect_value(t, got, 100)
        testing.expect(t, p.secure.send.key != key && p.secure.send.epoch == round && q.secure.receive.epoch == round)
        testing.expect_value(t, w.endpoints[0].stats.invalid, 0)
    }
}

// A changed byte anywhere in a Hello, though its seal is right, or in a Welcome, connects nobody. The parts of one
// that is not changed come in any order.
@(test)
a_tampered_handshake_is_refused :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 2)
    defer world_destroy(&w)
    server, client := w.endpoints[0], w.endpoints[1]
    world_step(&w)
    hello := hello_of(&w, {claim = {1, 2, 3}})
    // The ephemeral key, the one of ML-KEM, the key of the opener, and the claim.
    for at in ([][2]int{{0, HELLO_HEADER}, {0, 400}, {1, 200}, {1, 400}, {1, hello.parts[1].size-MAC_BYTES-1}, {0, 7}}) {
        changed := hello
        for &part in changed.parts[:changed.count] { if at[1] == 7 { part.bytes[0] ~= 1 } }
        if at[1] != 7 { changed.parts[at[0]].bytes[at[1]] ~= 1 } else { changed.id ~= 1 }
        server.guard.failed = {}
        prove(server, &changed, address_memory(1))
        forge_hello(server, &changed, address_memory(1))
        testing.expectf(t, w.asked == 0 && peer_count(server) == 0, "%v", at)
    }
    prove(server, &hello, address_memory(1))
    for i in 0..<hello.count { part := &hello.parts[hello.count-1-i]; forge(server, part.bytes[:part.size], address_memory(1)) }
    testing.expect(t, w.asked == 1 && w.claim == "\x01\x02\x03")
    server.batch_count = 0

    c, _ := endpoint_connect(client, {peer = w.keys[0].public, addresses = {address_memory(0)}})
    Kept :: struct { bytes: [PACKET_BYTES]u8, size: int }
    kept: Kept
    tap := Tap{inner = client.desc.transport, data = &kept, receives = proc(data: rawptr, d: ^Datagram) -> bool {
        k := (^Kept)(data)
        if Packet(d.bytes[8]) == .Welcome { k.size = copy(k.bytes[:], d.bytes); return false }
        return true
    }}
    client.desc.transport = tap_transport(&tap)
    for _ in 0..<50 { world_step(&w) }
    testing.expect_value(t, kept.size, HEADER_BYTES+WELCOME_BYTES)
    for at in ([]int{HEADER_BYTES, 200, HEADER_BYTES+KEY_BYTES+KEM_CIPHERTEXT, kept.size-20, kept.size-1}) {
        changed := kept
        changed.bytes[at] ~= 1
        forge(client, changed.bytes[:changed.size], address_memory(0))
        testing.expect_value(t, peer_from(client, c).state, Peer_State.Connecting)
    }
    forge(client, kept.bytes[:kept.size], address_memory(0))
    testing.expect_value(t, peer_from(client, c).state, Peer_State.Connected)
}

// Lost, repeated and reordered parts make a connection late at worst.
@(test)
the_exchange_survives_a_bad_path :: proc(t: ^testing.T) {
    for seed in 1..=30 {
        w: World
        world_init(&w, 2, {connect_timeout = 10}, seed = u64(seed))
        defer world_destroy(&w)
        world_conditions(&w, {latency = 0.02, jitter = 0.015, loss = 0.3, duplicate = 0.3})
        a, b, ok := world_connect(t, &w)
        if !ok { continue }
        world_conditions(&w, {latency = 0.02})
        message_send(w.endpoints[1], a, 0, {1})
        message_send(w.endpoints[0], b, 0, {2})
        _, there := world_wait(&w, 0, .Message, 1)
        testing.expect(t, there)
    }
}

// An Ed25519 key vouches for the X25519 key of an endpoint: the other end learns it from the claim, and the
// same claim from another endpoint, for another protocol, changed or cut is worth nothing.
@(test)
an_identity_vouches_for_one_endpoint :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 3, {connect_timeout = 0.5})
    defer world_destroy(&w)
    signer := key_pair().private
    claim: [IDENTITY_BYTES+3]u8
    identity, signed := identity_sign(signer, w.keys[1].public, "test 1")
    testing.expect(t, signed)
    copy(claim[:], identity[:])
    copy(claim[IDENTITY_BYTES:], "abc")
    Gate :: struct { known, identity: Key, rest: string }
    gate: Gate
    copy(gate.known[:], identity[:])
    w.endpoints[0].desc.authorize = {&gate, proc(data: rawptr, peer: Key, claim: []u8) -> bool {
        g := (^Gate)(data)
        identity, rest, ok := identity_verify(claim, peer, "test 1")
        return ok && identity == g.known && string(rest) == "abc"
    }}
    there := Connect_Desc{peer = w.keys[0].public, claim = claim[:]}
    testing.expect_value(t, try_connect(&w, there, 1), Disconnect_Reason.None)
    testing.expect_value(t, try_connect(&w, there, 2), Disconnect_Reason.Connect_Timeout)
    own := w.keys[1].public
    _, _, ok := identity_verify(claim[:], own, "test 2")
    testing.expect(t, !ok, "another protocol")
    _, _, ok = identity_verify(claim[:], {}, "test 1")
    testing.expect(t, !ok, "an invitation proves no key")
    _, _, ok = identity_verify(claim[:IDENTITY_BYTES-1], own, "test 1")
    testing.expect(t, !ok)
    for i in 0..<IDENTITY_BYTES {
        claim[i] ~= 1
        _, _, ok = identity_verify(claim[:], own, "test 1")
        testing.expectf(t, !ok, "byte %d changed", i)
        claim[i] ~= 1
    }
    _, rest, fine := identity_verify(claim[:], own, "test 1")
    testing.expect(t, fine && string(rest) == "abc")
}
