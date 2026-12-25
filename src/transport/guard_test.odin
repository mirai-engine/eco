package transport

import "core:container/queue"
import "core:testing"

// What somebody can do who knows the public key of an endpoint, or was named as an address of it.

// The bytes an endpoint sends, all and to one address.
@(private)
Spent :: struct { to: Address, all, there, datagrams: int }

@(private)
spent_tap :: proc(tap: ^Tap, spent: ^Spent, e: ^Endpoint) {
    tap^ = {inner = e.desc.transport, data = spent, sends = proc(data: rawptr, d: ^Datagram) -> bool {
        s := (^Spent)(data)
        s.all += len(d.bytes)
        s.datagrams += 1
        if d.address == s.to { s.there += len(d.bytes) }
        return true
    }}
    e.desc.transport = tap_transport(tap)
}

// Wrong Initiates with the address of a client in them: they spend what is allowed to who shows no
// cookie, and the client is asked for one. They bring nobody more than they cost, and one without the
// public key brings nothing.
@(test)
nobody_spends_the_allowance_of_another_address :: proc(t: ^testing.T) {
    for rate in ([]int{20, 100, 1000}) {
        w: World
        world_init(&w, 2)
        defer world_destroy(&w)
        world_conditions(&w, {latency = 0.02, jitter = 0.005})
        buffer: [PACKET_BYTES]u8
        wrong := initiate_of(&w, buffer[:], {})
        wrong[60] ~= 1
        server := w.endpoints[0]
        spent: Spent
        tap: Tap
        spent_tap(&tap, &spent, server)
        for _ in 0..<20 { forge(server, wrong, address_memory(1)) }
        world_step(&w)
        testing.expect_value(t, spent.all, 0)
        remac(server, wrong)
        cost, owed := 0, 6.0
        for ; owed >= 1; owed -= 1 { forge(server, wrong, address_memory(1)); cost += len(wrong) }
        c, _ := endpoint_connect(w.endpoints[1], {peer = w.keys[0].public, addresses = {address_memory(0)}})
        connected := false
        start := w.sim.now
        // The client pays for its own.
        paid: Spent
        pays: Tap
        spent_tap(&pays, &paid, w.endpoints[1])
        for w.sim.now-start < 1 && !connected {
            for owed += f64(rate)*STEP; owed >= 1; owed -= 1 { forge(server, wrong, address_memory(1)); cost += len(wrong) }
            world_step(&w)
            event, found := event_find(w.endpoints[1], .Connected)
            connected = found && event.connection == c
        }
        testing.expectf(t, connected, "%d a second keep a client out", rate)
        testing.expectf(t, spent.all < cost+paid.all, "%d bytes for %d", spent.all, cost+paid.all)
    }
}

// One address with a cookie and a key that is refused repeats its Initiate: it pays for each, and the
// others connect.
@(test)
a_refused_key_leaves_room_for_others :: proc(t: ^testing.T) {
    Gate :: struct { good: Key, checks: int }
    w: World
    world_init(&w, 3)
    defer world_destroy(&w)
    world_conditions(&w, {latency = 0.02, jitter = 0.005})
    server := w.endpoints[0]
    gate := Gate{good = w.keys[2].public}
    server.desc.authorize = {&gate, proc(data: rawptr, peer: Key, claim: []u8) -> bool {
        g := (^Gate)(data)
        g.checks += 1
        return peer == g.good
    }}
    buffer: [PACKET_BYTES]u8
    world_step(&w)
    refused := initiate_of(&w, buffer[:], {})
    prove(server, refused, address_memory(1))
    c: Connection
    connected := false
    for step in 0..<1500 {
        if step == 300 { c, _ = endpoint_connect(w.endpoints[2], {peer = w.keys[0].public, addresses = {address_memory(0)}}) }
        for _ in 0..<20 { forge(server, refused, address_memory(1)) }
        world_step(&w)
        event, found := event_find(w.endpoints[2], .Connected)
        connected ||= found && event.connection == c
    }
    testing.expect(t, connected)
    testing.expectf(t, gate.checks <= FAILED_BURST+2+2, "judged %d times", gate.checks)
}

// The same with a recorded Initiate that the server would accept: it never proves to be more than a copy. Of
// real clients behind one address, twelve at once connect, and each time it is asked again.
@(test)
an_accepted_copy_pays_too_and_real_clients_do_not :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 3, {max_per_key = 64})
    defer world_destroy(&w)
    world_conditions(&w, {latency = 0.02})
    server := w.endpoints[0]
    buffer: [PACKET_BYTES]u8
    world_step(&w)
    recorded := initiate_of(&w, buffer[:], {})
    for _ in 0..<1000 {
        for i in 0..<20 {
            // Another cookie each time, and another slot as soon as it would be free.
            if i == 0 { for slot in server.slots { if slot.peer != nil && slot.peer.state == .Confirming { peer_free(slot.peer) } } }
            prove(server, recorded, address_memory(1))
            forge(server, recorded, address_memory(1))
        }
        world_step(&w)
    }
    testing.expectf(t, w.asked <= FAILED_BURST+2, "%d exchanges for a copy", w.asked)
    connected := 0
    for _ in 0..<12 { endpoint_connect(w.endpoints[2], {peer = w.keys[0].public, addresses = {address_memory(0)}}) }
    for _ in 0..<1500 { world_step(&w); for event in w.endpoints[2].events { if event.kind == .Connected { connected += 1 } } }
    testing.expect_value(t, connected, 12)
}

// An address that is no peer answers each Initiate with a Retry of its own making before the peer can,
// also when the peer asks for a cookie itself.
@(test)
a_forged_retry_does_not_stop_a_connect :: proc(t: ^testing.T) {
    for busy in ([2]bool{false, true}) {
        w: World
        world_init(&w, 3)
        defer world_destroy(&w)
        world_conditions(&w, {latency = 0.02})
        w.sim.endpoints[2].line.conditions.latency = 0.001
        if busy { w.endpoints[0].guard.busy_until = 1e9 }
        liar := &w.endpoints[2].desc.transport
        inner := liar^
        tap := Tap{inner = inner, data = &inner, receives = proc(data: rawptr, d: ^Datagram) -> bool {
            inner := (^Transport)(data)
            if Packet(d.bytes[0]) == .Initiate {
                retry: [9+PROOF_BYTES]u8
                retry[0], retry[9] = u8(Packet.Retry), 1
                copy(retry[1:], d.bytes[1:9])
                inner.send(inner.data, []Datagram{{d.address, retry[:]}})
            }
            return false
        }}
        liar^ = tap_transport(&tap)
        endpoint_connect(w.endpoints[1], {peer = w.keys[0].public, addresses = {address_memory(2), address_memory(0)}})
        _, found := world_wait(&w, 1, .Connected, 0.15)
        testing.expect(t, found, "it takes two round trips, or three with a cookie")
    }
}

// Two have the secret, and one connects. The other never hears that it did.
@(test)
an_invitation_brings_one_connection :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 3, {connect_timeout = 1})
    defer world_destroy(&w)
    world_conditions(&w, {latency = 0.02, jitter = 0.01})
    secret := key_pair().private
    server := w.endpoints[0]
    endpoint_invite(server, secret)
    for i in 1..=2 { endpoint_connect(w.endpoints[i], {peer = w.keys[0].public, secret = secret, claim = {u8(i)}, addresses = {address_memory(0)}}) }
    heard, told, failed := 0, 0, 0
    winner, first: u8
    for _ in 0..<2000 {
        world_step(&w)
        for event in server.events { if event.kind == .Connected { heard += 1; winner = event.data[0] } }
        for i in 1..=2 {
            for event in w.endpoints[i].events {
                if event.kind == .Connected { told += 1; first = u8(i) }
                if event.kind == .Disconnected { failed += 1; testing.expect_value(t, event.reason, Disconnect_Reason.Connect_Timeout) }
            }
        }
    }
    testing.expect_value(t, heard, 1)
    testing.expect_value(t, first, winner)
    testing.expect_value(t, told, 1)
    testing.expect_value(t, failed, 1)
    testing.expect_value(t, try_connect(&w, {peer = w.keys[0].public, secret = secret}), Disconnect_Reason.Connect_Timeout)
}

// Between the handshake and the proof that it is no copy the application may have changed its mind.
@(test)
what_was_withdrawn_does_not_connect :: proc(t: ^testing.T) {
    Case :: enum { Key, Invitation, Other_Invitation, Expired }
    for c in Case {
        w: World
        world_init(&w, 2)
        defer world_destroy(&w)
        world_conditions(&w, {latency = 0.02})
        secret := key_pair().private
        server := w.endpoints[0]
        if c != .Key { endpoint_invite(server, secret, 0.035 if c == .Expired else 300) }
        endpoint_connect(w.endpoints[1], {peer = w.keys[0].public, secret = secret if c != .Key else {}, addresses = {address_memory(0)}})
        for _ in 0..<25 { world_step(&w) }
        testing.expect_value(t, w.asked, 1)
        switch c {
        case .Key: w.admitted = false
        case .Invitation: endpoint_invite(server, {})
        case .Other_Invitation: endpoint_invite(server, key_pair().private)
        case .Expired:
        }
        told, ended := false, Disconnect_Reason.None
        for _ in 0..<6000 {
            world_step(&w)
            testing.expect(t, len(server.events) == 0, "nobody connects")
            for event in w.endpoints[1].events {
                told ||= event.kind == .Connected
                if event.kind == .Disconnected { ended = event.reason }
            }
        }
        testing.expect(t, !told, "nor does the other end believe so")
        testing.expect_value(t, ended, Disconnect_Reason.Connect_Timeout)
        testing.expect(t, server.slots[0].peer == nil)
    }
    // It counts from the next update, however long after the last one.
    w: World
    world_init(&w, 2)
    defer world_destroy(&w)
    secret := key_pair().private
    endpoint_invite(w.endpoints[0], secret, 1)
    world_step(&w, 5000)
    for _ in 0..<900 { world_step(&w) }
    testing.expect_value(t, try_connect(&w, {peer = w.keys[0].public, secret = secret}), Disconnect_Reason.None)
}

// The Response comes from an address the opener never asked, as from a computer with several: it connects
// once an Echo came from there, and somebody who only wrote that address gets nothing more.
@(test)
a_response_from_elsewhere_has_to_be_proven :: proc(t: ^testing.T) {
    for real in ([2]bool{true, false}) {
        w: World
        world_init(&w, 2, {connect_timeout = 1}, spare = 1)
        defer world_destroy(&w)
        world_conditions(&w, {latency = 0.02})
        // The server listens at 0 and sends from 2.
        Two :: struct { hears, speaks: Transport }
        two := Two{sim_transport(&w.sim, 0), sim_transport(&w.sim, 2)}
        server, client := w.endpoints[0], w.endpoints[1]
        server.desc.transport = {&two, proc(data: rawptr, batch: []Datagram) { s := (^Two)(data).speaks; s.send(s.data, batch) },
            proc(data: rawptr, batch: []Datagram) -> int {
                x := (^Two)(data)
                count := x.hears.receive(x.hears.data, batch)
                if x.speaks.data != nil { count += x.speaks.receive(x.speaks.data, batch[count:]) }
                return count
            }}
        if !real {
            // What goes to 2 arrives nowhere.
            two.speaks.receive = proc(data: rawptr, batch: []Datagram) -> int { return 0 }
        }
        spent := Spent{to = address_memory(2)}
        tap: Tap
        spent_tap(&tap, &spent, client)
        c, _ := endpoint_connect(client, {peer = w.keys[0].public, addresses = {address_memory(0)}})
        event, found := world_wait(&w, 1, .Connected, 2)
        testing.expect_value(t, found, real)
        if real {
            stats, _ := connection_stats(client, c)
            testing.expect(t, event.connection == c && stats.address == address_memory(2))
        } else {
            testing.expectf(t, spent.there < 6*RESPONSE_BYTES, "%d bytes to who was named", spent.there)
        }
    }
}

// Somebody who sees the datagrams of a client sends copies from an address of their own, which arrive
// first. The connection stays where it is.
@(test)
copies_from_elsewhere_move_nothing :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 3)
    defer world_destroy(&w)
    world_conditions(&w, {latency = 0.02})
    a, b, _ := world_connect(t, &w)
    server, client := w.endpoints[0], w.endpoints[1]
    for _ in 0..<200 { world_step(&w) }
    Copier :: struct { fast: ^Sim_Endpoint, now: ^f64, relays: bool, client: ^Sim_Endpoint }
    copier := Copier{&w.sim.endpoints[2], &w.sim.now, false, &w.sim.endpoints[0]}
    w.sim.endpoints[2].line.conditions = {latency = 0.001}
    tap := Tap{inner = client.desc.transport, data = &copier, sends = proc(data: rawptr, d: ^Datagram) -> bool {
        c := (^Copier)(data)
        line_push(&c.fast.line, c.now^, address_memory(0), d.bytes)
        return true
    }}
    client.desc.transport = tap_transport(&tap)
    // Its second try also brings the answers of the server to the client, as if they came from there.
    back := Tap{inner = server.desc.transport, data = &copier, sends = proc(data: rawptr, d: ^Datagram) -> bool {
        c := (^Copier)(data)
        if c.relays && d.address == address_memory(2) { line_push(&c.client.line, c.now^, address_memory(1), d.bytes) }
        return true
    }}
    server.desc.transport = tap_transport(&back)
    for i in 0..<30_000 {
        copier.relays = i > 15_000
        if i%500 == 0 { message_send(client, a, 0, []u8{1}) }
        world_step(&w)
        for e in w.endpoints { if !testing.expect(t, !connection_ended(e)) { return } }
        stats, _ := connection_stats(server, b)
        if !testing.expect_value(t, stats.address, address_memory(1)) { return }
    }
}

// A peer writes the address of somebody else in its datagrams: there arrives less than three times what
// it sent in that name, whatever waits to go.
@(test)
a_forged_address_gets_little :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 3)
    defer world_destroy(&w)
    world_conditions(&w, {latency = 0.02})
    a, b, _ := world_connect(t, &w)
    server, client := w.endpoints[0], w.endpoints[1]
    s, _ := stream_open(server, b)
    data := make([]u8, 256 << 10)
    defer delete(data)
    spent := Spent{to = address_memory(2)}
    tap: Tap
    spent_tap(&tap, &spent, server)
    forged := 0
    p := peer_from(client, a)
    for step in 0..<3000 {
        stream_write(server, s, data)
        world_step(&w)
        for event in client.events { if event.kind == .Stream || event.kind == .Opened { stream_read(client, event.stream, data) } }
        if step%10 == 0 {
            out: [PACKET_BYTES]u8
            size := hostile_datagram(p, out[:], {u8(Frame.Ping)} if step%20 == 0 else {})
            forge(server, out[:size], address_memory(2))
            forged += size
        }
    }
    testing.expectf(t, spent.there > 0 && spent.there <= 3*forged, "%d bytes for %d", spent.there, forged)
    stats, _ := connection_stats(server, b)
    testing.expect_value(t, stats.address, address_memory(1))
}

// The same before there is a connection: the first copy of its Initiate names somebody else. Whoever then
// uses the keys has to have got them at the address that the connection takes.
@(test)
who_was_named_in_a_handshake_gets_nothing_more :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 3)
    defer world_destroy(&w)
    server, client := w.endpoints[0], w.endpoints[1]
    spent := Spent{to = address_memory(2)}
    tap: Tap
    spent_tap(&tap, &spent, server)
    c, _ := endpoint_connect(client, {peer = w.keys[0].public, addresses = {address_memory(0)}})
    h := peer_from(client, c).handshake
    forge(server, h.message[:h.size], address_memory(2))
    event, found := world_wait(&w, 0, .Connected)
    testing.expect(t, found)
    s, _ := stream_open(server, event.connection)
    data := make([]u8, 256 << 10)
    defer delete(data)
    for _ in 0..<500 { stream_write(server, s, data); world_step(&w) }
    testing.expect_value(t, spent.there, RESPONSE_BYTES)
    stats, _ := connection_stats(server, event.connection)
    testing.expect(t, stats.address == address_memory(1) && stats.bytes_sent > 16 << 10)
}

// A datagram under the keys of a peer with these frames, and no acknowledgement or the one given.
@(private)
hostile_datagram :: proc(p: ^Peer, out: []u8, frames: []u8, ack: []u8 = nil) -> int {
    out[0], out[1], out[2], out[3], out[4] = u8(Packet.Data), u8(p.counter), u8(p.counter >> 8), u8(p.remote), u8(p.remote >> 8)
    w := Writer{buffer = out[DATA_HEADER:PACKET_BYTES-TAG_BYTES]}
    put_u8(&w, u8(ack != nil))
    put_bytes(&w, ack)
    put_bytes(&w, frames)
    end := DATA_HEADER+w.used
    secure_seal(&p.secure, p.counter, out[:DATA_HEADER], out[DATA_HEADER:end], out[end:][:TAG_BYTES])
    if p.sent != nil { p.sent[p.counter%SENT_WINDOW] = {first = p.records_from+u64(queue.len(p.records)), state = .Quiet} }
    p.counter += 1
    return end+TAG_BYTES
}

// A peer that says all has arrived without looking is found out before it has made the other end send much.
@(test)
who_acknowledges_blindly_is_found_out :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 2)
    defer world_destroy(&w)
    a, b, _ := world_connect(t, &w)
    server := w.endpoints[0]
    p, q := peer_from(w.endpoints[1], a), peer_from(server, b)
    s, _ := stream_open(server, b)
    data := make([]u8, 256 << 10)
    defer delete(data)
    server.desc.transport.send = proc(data: rawptr, batch: []Datagram) {}
    reason := Disconnect_Reason.None
    for step in 0..<20_000 {
        stream_write(server, s, data)
        w.sim.now += STEP
        endpoint_update(server, w.sim.now)
        if step%5 > 0 { continue }
        bytes, frames: [32]u8
        ack, more := Writer{buffer = bytes[:]}, Writer{buffer = frames[:]}
        behind := min(q.counter-1, 1000)
        put_u16(&ack, u16(q.counter-1))
        put_u32(&ack, 0)
        put_u16(&ack, u16(1+number_size(behind)))
        put_u8(&ack, 1)
        put_number(&ack, behind)
        put_u8(&more, u8(Frame.Window))
        put_number(&more, u64(s.id))
        put_number(&more, 1 << 40)
        out: [PACKET_BYTES]u8
        forge(server, out[:hostile_datagram(p, out[:], frames[:more.used], bytes[:ack.used])], address_memory(1))
        if event, found := event_find(server, .Disconnected); found { reason = event.reason; break }
    }
    testing.expect_value(t, reason, Disconnect_Reason.Protocol_Error)
    testing.expectf(t, q.counter < 2*SENT_WINDOW, "after %d datagrams", q.counter)
}

// Who saw the handshake but not the Checks says again and again that the connection is forgotten, while
// the path is away for a moment. One from the path but another address does no better.
@(test)
a_forged_unknown_ends_nothing_in_an_outage :: proc(t: ^testing.T) {
    for knows_nonce in ([2]bool{false, true}) {
        w: World
        world_init(&w, 3)
        defer world_destroy(&w)
        world_conditions(&w, {latency = 0.02})
        a, _, _ := world_connect(t, &w)
        client := w.endpoints[1]
        p := peer_from(client, a)
        from := address_memory(2 if knows_nonce else 0)
        for _ in 0..<300 { world_step(&w) }
        for i in 0..<4000 {
            if i == 1000 { message_send(client, a, 0, {1}); world_conditions(&w, {loss = 1}) }
            if i == 2000 { world_conditions(&w, {latency = 0.02}) }
            if i%50 == 0 {
                bytes: [UNKNOWN_BYTES]u8
                writer := Writer{buffer = bytes[:]}
                put_u8(&writer, u8(Packet.Unknown))
                put_u64(&writer, p.salt)
                put_u64(&writer, p.check if knows_nonce else 0)
                remac(w.endpoints[0], bytes[:])
                forge(client, bytes[:], from)
            }
            world_step(&w)
            if !testing.expect(t, !connection_ended(client)) { return }
        }
    }
}

// One key fills no endpoint, and what ended does not count.
@(test)
one_key_has_so_many_connections :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 3, {max_connections = 8, max_per_key = 3})
    defer world_destroy(&w)
    there := Connect_Desc{peer = w.keys[0].public}
    for _ in 0..<10 {
        a, _, _ := world_connect(t, &w)
        endpoint_disconnect(w.endpoints[1], a)
        for _ in 0..<10 { world_step(&w) }
    }
    for _ in 0..<3 { testing.expect_value(t, try_connect(&w, there), Disconnect_Reason.None) }
    testing.expect_value(t, try_connect(&w, there), Disconnect_Reason.Full)
    testing.expect_value(t, try_connect(&w, there, 2), Disconnect_Reason.None)
}

// Nor does one address, however many keys it has.
@(test)
one_address_has_so_many_connections :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 3, {max_connections = 8, max_per_address = 3})
    defer world_destroy(&w)
    there := Connect_Desc{peer = w.keys[0].public}
    for i in 0..<3 { w.endpoints[1].desc.identity = key_pair(); testing.expect_value(t, try_connect(&w, there), Disconnect_Reason.None) }
    w.endpoints[1].desc.identity = key_pair()
    testing.expect_value(t, try_connect(&w, there), Disconnect_Reason.Full)
    testing.expect_value(t, try_connect(&w, there, 2), Disconnect_Reason.None)
    a, b := address_ip4(10, 0, 0, 1, 5), address_ip4(10, 0, 0, 1, 6)
    testing.expect(t, address_network(a) == address_network(b) && address_network(a) != address_network(address_ip4(10, 0, 0, 2, 5)))
}

// Nobody can make an attempt end as it cannot: a Denied says one thing.
@(test)
a_denied_says_one_thing :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 2, {connect_timeout = 1})
    defer world_destroy(&w)
    c, _ := endpoint_connect(w.endpoints[1], {peer = w.keys[0].public, addresses = {address_memory(9)}})
    world_step(&w)
    bytes: [10]u8
    writer := Writer{buffer = bytes[:]}
    put_u8(&writer, u8(Packet.Denied))
    put_u64(&writer, peer_from(w.endpoints[1], c).salt)
    put_u8(&writer, u8(Disconnect_Reason.Closed))
    forge(w.endpoints[1], bytes[:], address_memory(9))
    event, _ := world_wait(&w, 1, .Disconnected)
    testing.expect_value(t, event.reason, Disconnect_Reason.Connect_Timeout)
}
