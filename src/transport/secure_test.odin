package transport

import "core:crypto/mlkem"
import "core:encoding/endian"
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

    // Refused: the opener is never told of a connection, and hears it after one round trip.
    w.admitted = false
    desc.claim = claim[:CLAIM_BYTES]
    start := w.sim.now
    a: Connection
    a, err = endpoint_connect(client, desc)
    testing.expect_value(t, err, Error.None)
    testing.expect_value(t, message_send(client, a, 0, []u8{1}), Error.Gone)
    event, found := world_wait(&w, 1, .Disconnected)
    testing.expect(t, found && event.reason == .Unauthorized && w.sim.now-start < 0.045)
    for _ in 0..<500 {
        world_step(&w)
        testing.expect(t, len(server.events) == 0 && len(client.events) == 0, "nothing was connected")
    }
    testing.expect_value(t, w.asked, 1)
    testing.expect_value(t, w.peer, w.keys[1].public)
    testing.expect_value(t, w.claim, string(claim[:CLAIM_BYTES]))

    // Accepted: the opener hears it after another round trip, which the ML-KEM secret takes, and what it
    // sends then is taken.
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

@(test)
another_protocol_and_a_full_endpoint_say_so :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 3, {max_connections = 1, connect_timeout = 0.5})
    defer world_destroy(&w)
    endpoint_destroy(w.endpoints[2])
    world_endpoint(&w, 2, {protocol = "test 2", connect_timeout = 0.5})
    testing.expect_value(t, try_connect(&w, {peer = w.keys[0].public}, 2), Disconnect_Reason.Protocol)
    endpoint_destroy(w.endpoints[2])
    world_endpoint(&w, 2, {connect_timeout = 0.5})
    testing.expect_value(t, try_connect(&w, {peer = w.keys[0].public}, 1), Disconnect_Reason.None)
    testing.expect_value(t, try_connect(&w, {peer = w.keys[0].public}, 2), Disconnect_Reason.Full)
}

// The first datagram endpoint 1 sends to connect to endpoint 0, which never sees it.
@(private)
initiate_of :: proc(w: ^World, buffer: []u8, desc: Connect_Desc) -> []u8 {
    desc := desc
    desc.peer, desc.addresses = w.keys[0].public, {address_memory(0)}
    c, _ := endpoint_connect(w.endpoints[1], desc)
    h := peer_from(w.endpoints[1], c).handshake
    size := copy(buffer, h.message[:h.size])
    endpoint_abort(w.endpoints[1], c)
    return buffer[:size]
}

// Changes the stamp and cookie of an Initiate to endpoint e, as whoever knows its public key can.
@(private)
reseal :: proc(e: ^Endpoint, initiate: []u8, stamp, cookie: u64) {
    w := Writer{buffer = initiate, used = PROLOGUE_BYTES}
    put_u64(&w, stamp)
    put_u64(&w, cookie)
    remac(e, initiate)
}

@(private)
remac :: proc(e: ^Endpoint, bytes: []u8) {
    mac := mac_of(&e.guard.mac, bytes[:len(bytes)-MAC_BYTES])
    copy(bytes[len(bytes)-MAC_BYTES:], mac[:])
}

// As its sender would after a Retry to this address.
@(private)
prove :: proc(e: ^Endpoint, initiate: []u8, from: Address) {
    salt := endian.unchecked_get_u64le(initiate[1:])
    stamp := u64(e.now*1000)+1
    reseal(e, initiate, stamp, address_hash(&e.guard, from, salt, stamp))
}

// Hands a datagram to an endpoint as if it came from this address.
@(private)
forge :: proc(e: ^Endpoint, bytes: []u8, from: Address) {
    buffer: [PACKET_BYTES]u8
    packet_receive(e, buffer[:copy(buffer[:], bytes)], from)
}

// Copies of old Initiates make no connection, never get back more than they bring, and give their
// slots to who does answer.
@(test)
replayed_initiates_connect_nobody_and_keep_no_slot :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 3, {max_connections = 2})
    defer world_destroy(&w)
    buffers: [6][PACKET_BYTES]u8
    initiates: [6][]u8
    for &b, i in buffers { initiates[i] = initiate_of(&w, b[:], {}) }
    stranger := &w.sim.endpoints[2]
    Count :: struct { bytes: int }
    count: Count
    tap := Tap{inner = w.endpoints[0].desc.transport, data = &count, sends = proc(data: rawptr, datagram: ^Datagram) -> bool {
        (^Count)(data).bytes += len(datagram.bytes)
        return true
    }}
    w.endpoints[0].desc.transport = tap_transport(&tap)
    sent := 0
    for round in 0..<100 {
        initiate := initiates[round%len(initiates)]
        batch := [1]Datagram{{address_memory(0), initiate}}
        sim_send(stranger, batch[:])
        sent += len(initiate)
        world_step(&w)
        testing.expect(t, len(w.endpoints[0].events) == 0, "the application hears nothing")
        testing.expect(t, count.bytes <= sent, "it gets no more than it brings")
    }
    testing.expect(t, count.bytes > 0)
    testing.expect_value(t, try_connect(&w, {peer = w.keys[0].public}), Disconnect_Reason.None)
}

// A flood of Initiates from made-up addresses uses up the key exchanges. Whoever returns the cookie
// of a Retry still connects, and made-up addresses never see theirs.
@(test)
a_flood_of_initiates_leaves_room_for_who_returns_the_cookie :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 3)
    defer world_destroy(&w)
    world_conditions(&w, {latency = 0.01})
    w.endpoints[0].guard.tokens = 2
    buffer: [PACKET_BYTES]u8
    // Each from another address, as one alone is stopped before.
    for i in 0..<20 { forge(w.endpoints[0], initiate_of(&w, buffer[:], {}), address_ip4(9, 9, 9, u8(i+1), 5)) }
    busy := w.endpoints[0].guard.busy_until
    testing.expect(t, busy > w.sim.now, "it asks for cookies")
    c, _ := endpoint_connect(w.endpoints[1], {peer = w.keys[0].public, addresses = {address_memory(0)}})
    connected, retried := false, false
    for w.sim.now < busy && !connected {
        world_step(&w)
        if p := peer_from(w.endpoints[1], c); p != nil && p.handshake != nil { retried ||= p.handshake.retried != {} }
        _, connected = event_find(w.endpoints[0], .Connected)
    }
    testing.expect(t, connected && retried, "it connects with the cookie while the flood lasts")
}

// Wrong guesses of a secret cost their address, first without a cookie and then with one, and no other.
@(test)
wrong_secrets_cost_their_address :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 3)
    defer world_destroy(&w)
    secret := key_pair().private
    endpoint_invite(w.endpoints[0], secret)
    buffer: [PACKET_BYTES]u8
    server := w.endpoints[0]
    exchanges := server.guard.tokens
    for i in 0..<60 {
        guess := initiate_of(&w, buffer[:], {secret = key_pair().private})
        if i >= 30 { prove(server, guess, address_memory(2)) }
        batch := [1]Datagram{{address_memory(0), guess}}
        sim_send(&w.sim.endpoints[2], batch[:])
        world_step(&w, 0.0001)
        if i == 29 {
            testing.expect_value(t, w.sim.endpoints[0].line.stats.sent, 30-FAILED_BURST) // Retries
            testing.expect_value(t, server.stats.deferred, 0)
        }
    }
    spent := exchanges-server.guard.tokens
    testing.expectf(t, spent <= 2*FAILED_BURST+1, "%v key exchanges for sixty guesses", spent)
    testing.expect_value(t, server.stats.deferred, u64(30-FAILED_BURST))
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
        p.tail, p.largest_acked = p.counter, p.counter
        q.newest, q.last_arrival = p.counter-1, p.counter-1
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

// What an endpoint does with the parts of the ML-KEM exchange, which hook may change or drop.
@(private)
kem_connect :: proc(w: ^World, tap: ^Tap, from: int) -> (c: Connection) {
    tap.inner = w.endpoints[from].desc.transport
    w.endpoints[from].desc.transport = tap_transport(tap)
    c, _ = endpoint_connect(w.endpoints[1], {peer = w.keys[0].public, addresses = {address_memory(0)}})
    return
}

// Both ends send with keys that Noise alone does not give, the same at both, other in each direction and in
// each connection. Nothing of the application goes before, and nothing larger than a datagram may be.
@(test)
the_keys_take_a_secret_of_ml_kem :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 2)
    defer world_destroy(&w)
    world_conditions(&w, {latency = 0.02})
    Seen :: struct { w: ^World, noise: Secure, largest, kem, data: int }
    seen := Seen{w = &w}
    tap := Tap{data = &seen, sends = proc(data: rawptr, d: ^Datagram) -> bool {
        s := (^Seen)(data)
        s.largest = max(s.largest, len(d.bytes))
        if p := s.w.endpoints[1].slots[0].peer; Packet(d.bytes[0]) == .Kem && p != nil && p.handshake != nil {
            s.kem += 1
            s.noise = p.handshake.secure
        }
        if Packet(d.bytes[0]) == .Data { s.data += 1; ensure(s.kem == 2, "the exchange comes first") }
        return true
    }}
    a := kem_connect(&w, &tap, 1)
    event, found := world_wait(&w, 0, .Connected)
    testing.expect(t, found)
    p, q := peer_from(w.endpoints[1], a), peer_from(w.endpoints[0], event.connection)
    testing.expect(t, p.secure.send.key == q.secure.receive.key && p.secure.receive.key == q.secure.send.key)
    testing.expect(t, p.secure.send.key != p.secure.receive.key)
    testing.expect(t, p.secure.send.key != seen.noise.send.key && p.secure.receive.key != seen.noise.receive.key)
    testing.expect(t, p.handshake == nil && q.handshake == nil, "the keys of Noise and the seed are gone")
    testing.expect_value(t, seen.kem, 2)
    testing.expect(t, seen.largest <= PACKET_BYTES)
    b, _, _ := world_connect(t, &w)
    testing.expect(t, peer_from(w.endpoints[1], b).secure.send.key != p.secure.send.key)
}

// The two ends mix the same only when all of it is: the secret, the key and the ciphertext.
@(test)
the_mixed_keys_depend_on_every_byte_of_the_exchange :: proc(t: ^testing.T) {
    seed: [mlkem.DECAPSULATION_KEY_SEED_SIZE]u8
    for &b, i in seed { b = u8(i) }
    public: [KEM_PUBLIC]u8
    ciphertext: [KEM_CIPHERTEXT]u8
    ours, theirs: [mlkem.SHARED_SECRET_SIZE]u8
    kem_public(seed[:], public[:])
    testing.expect(t, mlkem.encaps(mlkem.Parameters.ML_KEM_768, public[:], theirs[:], ciphertext[:]))
    testing.expect(t, kem_open(seed[:], ciphertext[:], ours[:]) && ours == theirs)
    mix :: proc(secret, public, ciphertext: []u8, opener: bool) -> (keys: [2]Key, proof: [MAC_BYTES]u8) {
        s: Secure
        s.send.key, s.receive.key = 1, 2
        if !opener { s.send.key, s.receive.key = 2, 1 }
        proof = secure_mix(&s, secret, public, ciphertext, opener)
        return {s.send.key, s.receive.key}, proof
    }
    opener, proof := mix(ours[:], public[:], ciphertext[:], true)
    acceptor, same := mix(theirs[:], public[:], ciphertext[:], false)
    testing.expect(t, opener == {acceptor[1], acceptor[0]} && proof == same)
    for part in ([3][]u8{ours[:], public[:], ciphertext[:]}) {
        part[len(part)/2] ~= 1
        other, wrong := mix(ours[:], public[:], ciphertext[:], true)
        testing.expect(t, other[0] != opener[0] && other[1] != opener[1] && wrong != proof)
        part[len(part)/2] ~= 1
    }
    // ML-KEM says nothing about a ciphertext that was changed. The secret is another one.
    ciphertext[100] ~= 1
    testing.expect(t, kem_open(seed[:], ciphertext[:], ours[:]) && ours != theirs)
    // A key that is none is refused.
    for &b in public { b = 0xff }
    testing.expect(t, !mlkem.encaps(mlkem.Parameters.ML_KEM_768, public[:], theirs[:], ciphertext[:]))
}

// Parts of the exchange that were changed on the way count for nothing, and their copies connect. Those that
// somebody with the keys of Noise changed never do.
@(test)
a_tampered_ml_kem_exchange_is_refused :: proc(t: ^testing.T) {
    Case :: enum { Key_On_Path, Ciphertext_On_Path, Ciphertext, Proof, Key }
    for c in Case {
        w: World
        world_init(&w, 2, {connect_timeout = 1})
        defer world_destroy(&w)
        world_conditions(&w, {latency = 0.01})
        Tamper :: struct { w: ^World, c: Case, count: int }
        tamper := Tamper{&w, c, 0}
        tap := Tap{data = &tamper, sends = proc(data: rawptr, d: ^Datagram) -> bool {
            x := (^Tamper)(data)
            if Packet(d.bytes[0]) != .Kem { return true }
            x.count += 1
            at := KEM_HEADER+(KEM_CIPHERTEXT if x.c == .Proof else 200)
            switch x.c {
            case .Key_On_Path, .Ciphertext_On_Path: if x.count <= 2 { d.bytes[at] ~= 1 }
            case .Ciphertext, .Proof, .Key:
                // AEGIS opens and seals the same bytes again.
                sender := x.w.endpoints[1 if x.c == .Key else 0].slots[0].peer
                receiver := x.w.endpoints[0 if x.c == .Key else 1].slots[0].peer
                if sender == nil || receiver == nil { return true } // it gave up already
                part, end := u64(d.bytes[3]), len(d.bytes)-TAG_BYTES
                body, tag := d.bytes[KEM_HEADER:end], d.bytes[end:]
                ensure(secure_open(&receiver.handshake.secure, part, d.bytes[:KEM_HEADER], body, tag))
                if x.c == .Key { for &b in body[:3] { b = 0xff } } else { body[at-KEM_HEADER] ~= 1 }
                secure_seal(&sender.handshake.secure, part, d.bytes[:KEM_HEADER], body, tag)
            }
            return true
        }}
        a := kem_connect(&w, &tap, 1 if c == .Key || c == .Key_On_Path else 0)
        told, heard := false, false
        reason := Disconnect_Reason.None
        for _ in 0..<1500 {
            world_step(&w)
            for event in w.endpoints[1].events {
                told ||= event.kind == .Connected
                if event.kind == .Disconnected && event.connection == a { reason = event.reason }
            }
            _, connected := event_find(w.endpoints[0], .Connected)
            heard ||= connected
        }
        on_path := c == .Key_On_Path || c == .Ciphertext_On_Path
        testing.expectf(t, told == on_path && heard == on_path, "%v: %v %v", c, told, heard)
        testing.expect_value(t, reason, Disconnect_Reason.None if on_path else .Connect_Timeout)
        testing.expect(t, tamper.count > 2)
        if !on_path { testing.expect(t, w.endpoints[0].slots[0].peer == nil && w.endpoints[1].slots[0].peer == nil, "nothing stays") }
    }
}

// Lost, repeated and reordered parts make a connection late at worst.
@(test)
the_exchange_survives_a_bad_path :: proc(t: ^testing.T) {
    for seed in 1..=30 {
        w: World
        world_init(&w, 2, seed = u64(seed))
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
    testing.expect_value(t, try_connect(&w, there, 2), Disconnect_Reason.Unauthorized)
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
