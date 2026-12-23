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
        datagram_send(p, &datagram, false)
        before := w.sim.endpoints[1-from].line.stats.sent
        world_step(&w)
        world_step(&w)
        punched := false
        for held in w.sim.endpoints[2].arrived { punched ||= held.address == address_memory(1-from) }
        _ = before
        testing.expect_value(t, len(w.sim.endpoints[2].arrived), 0)
        testing.expect(t, !punched)
    }
    // Endpoint 0 is not a coordinator: it introduces nobody.
    world_connect(t, &w, 2, 0)
    testing.expect_value(t, try_connect(&w, {peer = w.keys[2].public, coordinator = a, addresses = {address_memory(0)}}, 1), Disconnect_Reason.Connect_Timeout)
}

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
