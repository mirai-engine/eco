package transport

import "core:container/queue"
import "core:encoding/endian"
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

// Hellos with the address of a client in them cost it nothing, bring nobody more than they cost, and one without the
// public key brings nothing.
@(test)
nobody_spends_the_allowance_of_another_address :: proc(t: ^testing.T) {
    for rate in ([]int{20, 100, 1000}) {
        w: World
        world_init(&w, 2)
        defer world_destroy(&w)
        world_conditions(&w, {latency = 0.02, jitter = 0.005})
        wrong := hello_of(&w, {})
        part := &wrong.parts[0]
        part.bytes[60] ~= 1
        server := w.endpoints[0]
        spent: Spent
        tap: Tap
        spent_tap(&tap, &spent, server)
        for _ in 0..<20 { forge(server, part.bytes[:part.size], address_memory(1)) }
        world_step(&w)
        testing.expect_value(t, spent.all, 0)
        remac(server, part.bytes[:part.size])
        cost, owed := 0, 6.0
        c, _ := endpoint_connect(w.endpoints[1], {peer = w.keys[0].public, addresses = {address_memory(0)}})
        connected := false
        start := w.sim.now
        // The client pays for its own.
        paid: Spent
        pays: Tap
        spent_tap(&pays, &paid, w.endpoints[1])
        for w.sim.now-start < 1 && !connected {
            for owed += f64(rate)*STEP; owed >= 1; owed -= 1 { forge(server, part.bytes[:part.size], address_memory(1)); cost += part.size }
            world_step(&w)
            event, found := event_find(w.endpoints[1], .Connected)
            connected = found && event.connection == c
        }
        testing.expectf(t, connected, "%d a second keep a client out", rate)
        testing.expectf(t, spent.all < cost+paid.all, "%d bytes for %d", spent.all, cost+paid.all)
    }
}

// One address with a cookie and a key that is refused repeats its Hello, or makes others: it pays for each, and the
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
    world_step(&w)
    refused: [20]Recorded
    for &hello in refused { hello = hello_of(&w, {}); prove(server, &hello, address_memory(1)) }
    c: Connection
    connected := false
    for step in 0..<1500 {
        if step == 300 { c, _ = endpoint_connect(w.endpoints[2], {peer = w.keys[0].public, addresses = {address_memory(0)}}) }
        for &hello in refused { forge_hello(server, &hello, address_memory(1)) }
        world_step(&w)
        event, found := event_find(w.endpoints[2], .Connected)
        connected ||= found && event.connection == c
    }
    testing.expect(t, connected)
    testing.expectf(t, gate.checks <= FAILED_BURST+2+2, "judged %d times", gate.checks)
}

// The same with a recorded Hello that the server would accept: it never proves to be more than a copy. Of
// real clients behind one address, twelve at once connect.
@(test)
an_accepted_copy_pays_too_and_real_clients_do_not :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 3, {max_per_key = 64})
    defer world_destroy(&w)
    world_conditions(&w, {latency = 0.02})
    server := w.endpoints[0]
    world_step(&w)
    recorded := hello_of(&w, {})
    for _ in 0..<1000 {
        for i in 0..<20 {
            // Another cookie each time, and another slot as soon as it would be free.
            if i == 0 { for slot in server.slots { if slot.peer != nil && slot.peer.state == .Confirming { peer_free(slot.peer) } } }
            prove(server, &recorded, address_memory(1))
            forge_hello(server, &recorded, address_memory(1))
        }
        world_step(&w)
    }
    testing.expectf(t, w.asked <= FAILED_BURST+2, "%d exchanges for a copy", w.asked)
    connected := 0
    for _ in 0..<12 { endpoint_connect(w.endpoints[2], {peer = w.keys[0].public, addresses = {address_memory(0)}}) }
    for _ in 0..<1500 { world_step(&w); for event in w.endpoints[2].events { if event.kind == .Connected { connected += 1 } } }
    testing.expect_value(t, connected, 12)
}

// An address that is no peer answers each Hello with a Retry of its own making before the peer can.
@(test)
a_forged_retry_does_not_stop_a_connect :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 3)
    defer world_destroy(&w)
    world_conditions(&w, {latency = 0.02})
    w.sim.endpoints[2].line.conditions.latency = 0.001
    liar := &w.endpoints[2].desc.transport
    inner := liar^
    answers := 0
    Liar :: struct { inner: ^Transport, answers: ^int }
    data := Liar{&inner, &answers}
    tap := Tap{inner = inner, data = &data, receives = proc(data: rawptr, d: ^Datagram) -> bool {
        l := (^Liar)(data)
        if Packet(d.bytes[8]) == .Hello {
            retry: [HELLO_HEADER]u8
            header_write(retry[:], endian.unchecked_get_u64le(d.bytes), .Retry)
            l.answers^ += 1
            retry[HEADER_BYTES] = u8(l.answers^)
            l.inner.send(l.inner.data, []Datagram{{d.address, retry[:]}})
        }
        return false
    }}
    liar^ = tap_transport(&tap)
    endpoint_connect(w.endpoints[1], {peer = w.keys[0].public, addresses = {address_memory(2), address_memory(0)}})
    _, found := world_wait(&w, 1, .Connected, 0.15)
    testing.expect(t, found, "it takes two round trips")
    testing.expect(t, answers > 0 && answers <= 3, "and nobody makes it send at their pace")
}

// A peer that is at another address of the network hears a copy of the Hello, which the application sends to all of
// them, and answers from there. Only one that was told so follows it, and only to the port that it named.
@(test)
a_peer_nearby_is_found_by_its_answer :: proc(t: ^testing.T) {
    for nearby in ([]u16{0, 7, 2}) {
        w: World
        world_init(&w, 3, {connect_timeout = 1})
        defer world_destroy(&w)
        client := w.endpoints[1]
        tap := Tap{inner = client.desc.transport, data = &client.desc.transport, sends = proc(data: rawptr, d: ^Datagram) -> bool {
            if d.address == address_memory(9) { d.address = address_memory(2) }
            return true
        }}
        client.desc.transport = tap_transport(&tap)
        endpoint_connect(client, {peer = w.keys[2].public, addresses = {address_memory(9)}, nearby = nearby})
        event, found := world_wait(&w, 1, .Connected, 2)
        testing.expect_value(t, found, nearby == 2)
        if found { stats, _ := connection_stats(client, event.connection); testing.expect_value(t, stats.address, address_memory(2)) }
    }
}

// Two have the secret, and one connects. The other finds nobody there when it had an answer already.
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
    for _ in 0..<15_000 {
        world_step(&w)
        for event in server.events { if event.kind == .Connected { heard += 1; winner = event.data[0] } }
        for i in 1..=2 {
            for event in w.endpoints[i].events {
                if event.kind == .Connected { told += 1; if first == 0 { first = u8(i) } }
                if event.kind == .Disconnected { failed += 1; testing.expect(t, event.reason == .Connect_Timeout || event.reason == .Timeout) }
            }
        }
    }
    testing.expect_value(t, heard, 1)
    testing.expect(t, winner != 0 && first != 0 && told >= 1)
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
        if c != .Key { endpoint_invite(server, secret, 0.075 if c == .Expired else 300) }
        endpoint_connect(w.endpoints[1], {peer = w.keys[0].public, secret = secret if c != .Key else {}, addresses = {address_memory(0)}})
        for _ in 0..<65 { world_step(&w) }
        testing.expect_value(t, w.asked, 1)
        switch c {
        case .Key: w.admitted = false
        case .Invitation: endpoint_invite(server, {})
        case .Other_Invitation: endpoint_invite(server, key_pair().private)
        case .Expired:
        }
        ended := Disconnect_Reason.None
        for _ in 0..<15_000 {
            world_step(&w)
            testing.expect(t, len(server.events) == 0, "nobody connects")
            for event in w.endpoints[1].events {
                if event.kind == .Disconnected { ended = event.reason }
            }
        }
        // It had its answer, and then nothing.
        testing.expect_value(t, ended, Disconnect_Reason.Timeout)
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

// The Welcome comes from an address the opener never asked, as from a computer with several: it connects there, and
// somebody whose address was only written in it gets little.
@(test)
a_welcome_from_elsewhere_has_to_be_proven :: proc(t: ^testing.T) {
    for real in ([2]bool{true, false}) {
        w: World
        world_init(&w, 2, {connect_timeout = 1}, spare = 1)
        defer world_destroy(&w)
        world_conditions(&w, {latency = 0.02})
        // The server listens at 0 and sends from 2.
        Two :: struct { hears, speaks: Transport }
        two := Two{sim_transport(&w.sim, 0), sim_transport(&w.sim, 2)}
        server, client := w.endpoints[0], w.endpoints[1]
        server.desc.transport = {&two, proc(data: rawptr, batch: []Datagram) {
            two := (^Two)(data)
            // The Retry alone comes from where the Hello went.
            for &d in batch { s := two.hears if Packet(d.bytes[8]) == .Retry else two.speaks; s.send(s.data, ([^]Datagram)(&d)[:1]) }
        },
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
        testing.expect(t, found && event.connection == c)
        s, _ := stream_open(client, c)
        data: [32 << 10]u8
        for _ in 0..<1000 { stream_write(client, s, data[:]); world_step(&w) }
        p := peer_from(client, c)
        testing.expect(t, p.address == address_memory(2) && p.proven == real)
        if !real { testing.expectf(t, spent.there <= 3*(HEADER_BYTES+WELCOME_BYTES), "%d bytes to who was named", spent.there) }
    }
}

// Somebody who sees the datagrams of a client sends copies from an address of their own, which arrive
// first. That never ends the connection, and once they stop it is where it was, unless they pass on the answers too:
// then they are the path, which reads nothing, and it goes back as soon as they are not.
@(test)
copies_from_elsewhere_end_nothing :: proc(t: ^testing.T) {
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
    got := [2]int{}
    for i in 0..<30_000 {
        copier.relays = i > 15_000
        if i%500 == 0 { message_send(client, a, 0, []u8{1}); message_send(server, b, 0, []u8{1}) }
        world_step(&w)
        for e, k in w.endpoints[:2] {
            if !testing.expect(t, !connection_ended(e)) { return }
            for event in e.events { if event.kind == .Message { got[k] += 1 } }
        }
    }
    testing.expectf(t, got[0] == 60 && got[1] > 25, "%v messages", got)
    client.desc.transport, server.desc.transport = tap.inner, back.inner
    for _ in 0..<5000 { world_step(&w) }
    stats, _ := connection_stats(server, b)
    testing.expect_value(t, stats.address, address_memory(1))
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
    for _ in 0..<3000 { world_step(&w) }
    stats, _ := connection_stats(server, b)
    testing.expect_value(t, stats.address, address_memory(1))
}

// The same before there is a connection: the first copy of its Hello names somebody else. Whoever then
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
    for _ in 0..<3 { world_step(&w) }
    copied := hello_of(&w, {})
    forge_hello(server, &copied, address_memory(2))
    event, found := world_wait(&w, 0, .Connected)
    testing.expect(t, found)
    s, _ := stream_open(server, event.connection)
    data := make([]u8, 256 << 10)
    defer delete(data)
    for _ in 0..<500 { stream_write(server, s, data); world_step(&w) }
    testing.expect_value(t, spent.there, HELLO_HEADER)
    testing.expect(t, client.slots[int(u32(c))].peer != nil)
    stats, _ := connection_stats(server, event.connection)
    testing.expect(t, stats.address == address_memory(1) && stats.bytes_sent > 16 << 10)
}

// A datagram under the keys of a peer with these frames, behind the acknowledgement given.
@(private)
hostile_datagram :: proc(p: ^Peer, out: []u8, frames: []u8, ack: []u8 = nil) -> int {
    header_write(out, p.remote, .Data, p.counter)
    w := Writer{buffer = out[HEADER_BYTES:PACKET_BYTES-TAG_BYTES]}
    put_bytes(&w, ack)
    put_bytes(&w, frames)
    end := HEADER_BYTES+w.used
    secure_seal(&p.secure, p.counter, out[:HEADER_BYTES], out[HEADER_BYTES:end], out[end:][:TAG_BYTES])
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
        put_u8(&ack, u8(Frame.Ack))
        for value in ([]u64{q.counter-1, 0, 1, min(q.counter-1, 1000)}) { put_number(&ack, value) }
        put_u8(&more, u8(Frame.Grant))
        put_number(&more, u64(s.id))
        put_number(&more, 1 << 40)
        out: [PACKET_BYTES]u8
        forge(server, out[:hostile_datagram(p, out[:], frames[:more.used], bytes[:ack.used])], address_memory(1))
        if event, found := event_find(server, .Disconnected); found { reason = event.reason; break }
    }
    testing.expect_value(t, reason, Disconnect_Reason.Protocol_Error)
    testing.expectf(t, q.counter < 2*SENT_WINDOW, "after %d datagrams", q.counter)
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
    testing.expect_value(t, try_connect(&w, there), Disconnect_Reason.Connect_Timeout)
    testing.expect_value(t, try_connect(&w, there, 2), Disconnect_Reason.None)
}

// Nor does one address, however many keys it has.
@(test)
one_address_has_so_many_connections :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 3, {max_connections = 8, max_per_address = 3})
    defer world_destroy(&w)
    there := Connect_Desc{peer = w.keys[0].public}
    for _ in 0..<3 { w.endpoints[1].desc.identity = key_pair(); testing.expect_value(t, try_connect(&w, there), Disconnect_Reason.None) }
    w.endpoints[1].desc.identity = key_pair()
    testing.expect_value(t, try_connect(&w, there), Disconnect_Reason.Connect_Timeout)
    testing.expect_value(t, try_connect(&w, there, 2), Disconnect_Reason.None)
    a, b := address_ip4(10, 0, 0, 1, 5), address_ip4(10, 0, 0, 1, 6)
    testing.expect(t, address_network(a) == address_network(b) && address_network(a) != address_network(address_ip4(10, 0, 0, 2, 5)))
}
