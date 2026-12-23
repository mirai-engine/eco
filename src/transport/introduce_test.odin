package transport

import "core:testing"

// Two peers behind NATs reach each other once a coordinator introduces them, and not before. Their
// private addresses, which they also tell, do not help. NATs with an address for each destination
// leave no way, and the caller hears that and not that nobody answered.
@(test)
a_coordinator_opens_the_way_between_two_nats :: proc(t: ^testing.T) {
    for per_destination in ([2]bool{false, true}) {
        w: World
        world_init(&w, 3, {coordinator = true, connect_timeout = 2}, spare = 40)
        defer world_destroy(&w)
        world_conditions(&w, {latency = 0.02, loss = 0.1})
        nats: [2]Nat
        defer for &nat in nats { nat_destroy(&nat) }
        for &nat, i in nats { nat_init(&nat, &w, i+1, 3+20*i, per_destination) }
        there, listener, client := w.keys[1].public, w.endpoints[1], w.endpoints[2]
        testing.expect_value(t, try_connect(&w, {peer = there, addresses = {address_memory(1)}}, 2), Disconnect_Reason.Connect_Timeout)

        a, _, _ := world_connect(t, &w, 1, 0)
        b, _, _ := world_connect(t, &w, 2, 0)
        connection_advertise(listener, a, {address_memory(1)})
        connection_advertise(client, b, {address_memory(2)})
        testing.expect_value(t, try_connect(&w, {peer = key_pair().public, coordinator = b}, 2), Disconnect_Reason.Absent)
        start := w.sim.now
        c, err := endpoint_connect(client, {peer = there, coordinator = b})
        testing.expect_value(t, err, Error.None)
        if per_destination {
            event, found := world_wait(&w, 2, .Disconnected)
            testing.expect(t, found && event.connection == c && event.reason == .No_Path)
            continue
        }
        event, found := world_wait(&w, 1, .Connected)
        testing.expect(t, found && event.peer == w.keys[2].public && w.sim.now-start < 1, "the peers connect")
        stats, _ := connection_stats(client, c)
        testing.expect_value(t, stats.address, address_memory(nats[0].mappings[0].public))
        stats, _ = connection_stats(client, b)
        testing.expect_value(t, stats.observed, address_memory(nats[1].mappings[0].public))
    }
}

// The addresses a peer advertises reach the other: the one the coordinator sees may not work.
@(test)
an_introduction_carries_the_advertised_addresses :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 4, {coordinator = true})
    defer world_destroy(&w)
    // The coordinator sees endpoint 1 at address 3, where nobody else reaches it.
    Alias :: struct { real, seen: Transport }
    alias := Alias{sim_transport(&w.sim, 1), sim_transport(&w.sim, 3)}
    listener := w.endpoints[1]
    listener.desc.transport = {&alias, proc(data: rawptr, batch: []Datagram) {
        a := (^Alias)(data)
        for datagram in batch {
            one := [1]Datagram{datagram}
            to := a.seen if datagram.address == address_memory(0) else a.real
            to.send(to.data, one[:])
        }
    }, proc(data: rawptr, batch: []Datagram) -> int {
        a := (^Alias)(data)
        count := a.real.receive(a.real.data, batch)
        for count < len(batch) {
            if a.seen.receive(a.seen.data, batch[count:][:1]) == 0 { break }
            if batch[count].address == address_memory(0) { count += 1 }
        }
        return count
    }}
    w.endpoints[3].desc.transport.receive = proc(data: rawptr, batch: []Datagram) -> int { return 0 }
    advertised, _, _ := world_connect(t, &w, 1, 0)
    testing.expect_value(t, connection_advertise(listener, advertised, {address_memory(1)}), Error.None)
    for _ in 0..<50 { world_step(&w) }
    to_coordinator, _, _ := world_connect(t, &w, 2, 0)
    c, _ := endpoint_connect(w.endpoints[2], {peer = w.keys[1].public, coordinator = to_coordinator})
    _, found := world_wait(&w, 1, .Connected)
    stats, _ := connection_stats(w.endpoints[2], c)
    testing.expect(t, found && stats.address == address_memory(1))
}

// A peer that is no coordinator, or was not chosen as one, cannot make an endpoint send anywhere.
@(test)
only_a_chosen_coordinator_introduces :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 3)
    defer world_destroy(&w)
    a, b, _ := world_connect(t, &w, 1, 0)
    for from in 0..<2 {
        p := peer_from(w.endpoints[from], b if from == 0 else a)
        datagram := datagram_begin(p)
        put_u8(&datagram, u8(Frame.Introduced))
        put_bytes(&datagram, w.keys[2].public[:])
        put_address(&datagram, address_memory(2))
        put_u8(&datagram, 0)
        put_bytes(&datagram, make([]u8, 12, context.temp_allocator)) // no relay
        datagram_send(p, &datagram, false)
        spent := Spent{to = address_memory(2)}
        tap: Tap
        target := w.endpoints[1-from]
        was := target.desc.transport
        spent_tap(&tap, &spent, target)
        for _ in 0..<5 { world_step(&w) }
        testing.expect_value(t, spent.there, 0)
        // An end that told the other its addresses, if only that there are none, did choose it.
        testing.expect_value(t, connection_advertise(target, a if from == 0 else b, {}), Error.None)
        datagram = datagram_begin(p)
        put_u8(&datagram, u8(Frame.Introduced))
        put_bytes(&datagram, w.keys[2].public[:])
        put_address(&datagram, address_memory(2))
        put_u8(&datagram, 0)
        put_bytes(&datagram, make([]u8, 12, context.temp_allocator)) // no relay
        datagram_send(p, &datagram, false)
        for _ in 0..<5 { world_step(&w) }
        testing.expect_value(t, spent.there, 1)
        target.desc.transport = was
    }
    // Endpoint 0 is not a coordinator: it introduces nobody.
    world_connect(t, &w, 2, 0)
    testing.expect_value(t, try_connect(&w, {peer = w.keys[2].public, coordinator = a, addresses = {address_memory(0)}}, 1), Disconnect_Reason.Connect_Timeout)
}

// What a peer asks of a coordinator again and again makes it send once in a while, and nobody is found who
// came without a key. A connect takes only the addresses its peer has now.
@(test)
a_coordinator_sends_little_for_who_asks_much :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 4, {coordinator = true})
    defer world_destroy(&w)
    hub := w.endpoints[0]
    secret := key_pair().private
    endpoint_invite(hub, secret)
    endpoint_connect(w.endpoints[1], {peer = w.keys[0].public, secret = secret, addresses = {address_memory(0)}})
    world_wait(&w, 1, .Connected)
    asker, _, _ := world_connect(t, &w, 2, 0)
    world_connect(t, &w, 3, 0)
    for _ in 0..<300 { world_step(&w) }
    p := peer_from(w.endpoints[2], asker)
    spent: Spent
    tap: Tap
    spent_tap(&tap, &spent, hub)
    ask :: proc(p: ^Peer, keys: []Key) {
        w := datagram_begin(p)
        for &key in keys {
            if room(&w) < 1+KEY_BYTES { break }
            put_u8(&w, u8(Frame.Introduce))
            put_bytes(&w, key[:])
        }
        datagram_send(p, &w, false)
    }
    // An acknowledgement of each datagram besides.
    ask(p, {{}})
    for _ in 0..<100 { world_step(&w) }
    testing.expect_value(t, spent.datagrams, 1)
    spent = {}
    there := w.keys[3].public
    many: [30]Key
    for &key in many { key = there }
    for step in 0..<1000 {
        if step%10 == 0 { ask(p, many[:]) }
        world_step(&w)
    }
    testing.expectf(t, spent.datagrams <= 100+2*6, "%d datagrams for one pair in a second", spent.datagrams)
    spent = {}
    for &key in many { key = key_pair().public }
    ask(p, many[:])
    for _ in 0..<100 { world_step(&w) }
    testing.expectf(t, spent.datagrams <= 1+INTRODUCTIONS, "%d datagrams for thirty peers", spent.datagrams)

    c, _ := endpoint_connect(w.endpoints[2], {peer = key_pair().public, coordinator = asker, addresses = {address_memory(90)}})
    attempt := peer_from(w.endpoints[2], c)
    turn: f64 = 1e9
    for round in 0..<10 {
        buffer: [PACKET_BYTES]u8
        list := Address_List{count = ADDRESSES}
        for &address, i in list.items { address = address_memory(100+10*round+i) }
        writer := Writer{buffer = buffer[:]}
        put_bytes(&writer, attempt.key[:])
        put_address(&writer, address_memory(99))
        put_addresses(&writer, &list)
        writer.used += 12 // no relay
        r := Reader{rest = buffer[:writer.used]}
        testing.expect(t, introduced(p, &r))
        h := attempt.handshake
        // Only the first list makes it send at once.
        testing.expect_value(t, h.next, w.endpoints[2].now if round == 0 else turn)
        h.next = turn
        testing.expect_value(t, h.candidate_count, 2+ADDRESSES)
        testing.expect(t, h.candidates[0] == address_memory(90) && h.candidates[2] == list.items[0])
    }
}

// A listener that restarted at another address has left its old connection at the coordinator, in a slot
// before or after the new one, and the same device is there a third time to look for somebody.
@(test)
the_listener_that_is_there_is_introduced :: proc(t: ^testing.T) {
    for old_first in ([2]bool{true, false}) {
        w: World
        world_init(&w, 5, {coordinator = true})
        defer world_destroy(&w)
        hub := w.endpoints[0]
        for i in ([]int{3, 4}) { w.endpoints[i].desc.identity, w.keys[i] = w.keys[1], w.keys[1]; w.endpoints[i].guard.mac = mac_key(w.keys[1].public) }
        old, now := 1, 3
        filler: Connection
        if !old_first { filler, _, _ = world_connect(t, &w, 4, 0) }
        a, _, _ := world_connect(t, &w, old, 0)
        connection_advertise(w.endpoints[old], a, {})
        for _ in 0..<50 { world_step(&w) }
        if !old_first { endpoint_abort(w.endpoints[4], filler); for _ in 0..<50 { world_step(&w) } }
        w.endpoints[old].desc.transport = {nil, proc(data: rawptr, batch: []Datagram) {}, proc(data: rawptr, batch: []Datagram) -> int { return 0 }}
        b, _, _ := world_connect(t, &w, now, 0)
        connection_advertise(w.endpoints[now], b, {})
        for _ in 0..<50 { world_step(&w) }
        world_connect(t, &w, 4, 0)
        c, _, _ := world_connect(t, &w, 2, 0)
        endpoint_connect(w.endpoints[2], {peer = w.keys[1].public, coordinator = c})
        _, found := world_wait(&w, now, .Connected, 2)
        testing.expect(t, found && peer_count(hub) >= 4)
    }
}

@(private)
peer_count :: proc(e: ^Endpoint) -> (count: int) { for slot in e.slots { if slot.peer != nil { count += 1 } }; return }

@(test)
addresses_of_both_families_keep_their_form :: proc(t: ^testing.T) {
    v4, _ := address_parse("203.0.113.7:4000")
    v6, _ := address_parse("[2001:db8::9]:5000")
    mapped, _ := address_parse("[::ffff:203.0.113.7]:4000")
    testing.expect_value(t, mapped, v4)
    list := Address_List{count = 3, items = {0 = v4, 1 = v6, 2 = address_memory(0)}}
    buffer: [200]u8
    w := Writer{buffer = buffer[:]}
    put_addresses(&w, &list)
    r := Reader{rest = buffer[:w.used]}
    got: Address_List
    testing.expect(t, take_addresses(&r, &got) && got == list && len(r.rest) == 0)
    r = {rest = []u8{ADDRESSES+1}}
    testing.expect(t, !take_addresses(&r, &got))
    _, ok := address_parse("example.com:80")
    testing.expect(t, !ok)
    for text in ([]string{"8.8.8.8:1", "[2606:4700::1]:1"}) { a, _ := address_parse(text); testing.expect(t, address_global(a), text) }
    for text in ([]string{"10.0.0.1:1", "100.64.0.1:1", "192.168.1.1:1", "172.16.0.1:1", "169.254.1.1:1", "127.0.0.1:1", "[fe80::1]:1", "[::1]:1", "[fd00::1]:1"}) {
        a, _ := address_parse(text)
        testing.expect(t, !address_global(a), text)
    }
}

// A listener is asked before the coordinator says where it is. Who it does not know gets nothing from it,
// and hears the same as of a listener that is not there.
@(test)
a_listener_agrees_before_it_is_found :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 3, {coordinator = true, connect_timeout = 2})
    defer world_destroy(&w)
    listener, stranger := w.endpoints[1], w.endpoints[2]
    a, _, _ := world_connect(t, &w, 1, 0)
    connection_advertise(listener, a, {address_memory(1)})
    b, _, _ := world_connect(t, &w, 2, 0)
    for _ in 0..<50 { world_step(&w) }
    spent := Spent{to = address_memory(2)}
    tap: Tap
    spent_tap(&tap, &spent, listener)
    w.admitted = false
    c, _ := endpoint_connect(stranger, {peer = w.keys[1].public, coordinator = b})
    attempt := peer_from(stranger, c)
    for _ in 0..<1000 { world_step(&w); testing.expect_value(t, attempt.handshake.candidate_count, 0) }
    testing.expect(t, w.peer == w.keys[2].public && len(w.claim) == 0, "it was asked about the stranger")
    event, _ := world_wait(&w, 2, .Disconnected)
    testing.expect_value(t, event.reason, Disconnect_Reason.Absent)
    testing.expect_value(t, spent.there, 0)
    w.admitted = true
    endpoint_connect(stranger, {peer = w.keys[1].public, coordinator = b})
    _, found := world_wait(&w, 1, .Connected, 1)
    testing.expect(t, found)
}
