package transport

import "core:math/rand"
import "core:testing"

@(test)
messages_arrive_at_most_once_and_sequenced_ones_never_after_a_newer :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 2)
    defer world_destroy(&w)
    a, _, _ := world_connect(t, &w)
    world_conditions(&w, {latency = 0.02, jitter = 0.01, loss = 0.1, duplicate = 0.2})
    seen: [2000]bool
    unreliable, overtaken, sequenced, last := 0, 0, 0, -1
    latest := -1
    for n in 0..<2500 {
        if n < len(seen) {
            value := u32le(n)
            bytes := ([^]u8)(&value)[:4]
            testing.expect_value(t, message_send(w.endpoints[1], a, 3, bytes), Error.None)
            testing.expect_value(t, message_send(w.endpoints[1], a, 3, bytes, .Sequenced), Error.None)
        }
        world_step(&w)
        for event in w.endpoints[0].events {
            if event.kind != .Message { continue }
            testing.expect_value(t, event.channel, 3)
            value: u32le
            copy(([^]u8)(&value)[:4], event.data)
            // The unreliable one of a number is sent before its sequenced one.
            if int(value) != latest || seen[value] == false {
                if !seen[value] {
                    seen[value] = true
                    unreliable += 1
                    if int(value) < latest { overtaken += 1 }
                    latest = max(latest, int(value))
                    continue
                }
            }
            testing.expect(t, int(value) > last, "a sequenced message never follows a newer one")
            last = int(value)
            sequenced += 1
        }
    }
    testing.expect(t, unreliable > 1700 && unreliable < 1900, "one in ten is lost and none comes twice")
    testing.expect(t, overtaken > 100, "an unreliable one that comes late still counts")
    testing.expect(t, sequenced > 100, "sequenced ones arrive")
}

// While the path is full a newer sequenced message takes the place of the one that waits, and a
// queue with no room says so.
@(test)
a_waiting_sequenced_message_gives_way_and_a_full_queue_says_so :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 2)
    defer world_destroy(&w)
    a, _, _ := world_connect(t, &w)
    e := w.endpoints[1]
    data: [MESSAGE_BYTES+1]u8
    testing.expect_value(t, message_send(e, a, 0, data[:]), Error.Too_Large)
    testing.expect_value(t, message_send(e, a, CHANNELS, data[:1]), Error.Invalid)
    for i in 0..<10 { data[0] = u8(i); message_send(e, a, 1, data[:100], .Sequenced); message_send(e, a, 2, data[:50]) }
    got: [3]int
    for _ in 0..<50 {
        world_step(&w)
        for event in w.endpoints[0].events {
            if event.kind != .Message { continue }
            got[event.channel] += 1
            if event.channel == 1 { testing.expect_value(t, event.data[0], 9) }
        }
    }
    testing.expect_value(t, got, [3]int{0, 1, 10})
    full := false
    for _ in 0..<100 { full ||= message_send(e, a, 0, data[:MESSAGE_BYTES]) == .Full }
    testing.expect(t, full)
}

// The opener's datagrams start coming from another address: its connection goes on from there, and
// the acceptor's answers follow. A datagram replayed from a third moves nothing.
@(test)
a_connection_follows_its_other_end_and_a_replay_moves_nothing :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 4)
    defer world_destroy(&w)
    world_conditions(&w, {latency = 0.01})
    a, b, _ := world_connect(t, &w)
    server, client := w.endpoints[0], w.endpoints[1]
    kept: [PACKET_BYTES]u8
    size := 0
    Keep :: struct { bytes: []u8, size: ^int }
    keep := Keep{kept[:], &size}
    tap := Tap{inner = client.desc.transport, data = &keep, sends = proc(data: rawptr, datagram: ^Datagram) -> bool {
        k := (^Keep)(data)
        k.size^ = copy(k.bytes, datagram.bytes)
        return true
    }}
    client.desc.transport = tap_transport(&tap)
    message_send(client, a, 0, []u8{1})
    _, found := world_wait(&w, 0, .Message)
    testing.expect(t, found)

    // Endpoint 2's address becomes the client's.
    old := kept
    old_size := size
    client.desc.transport = sim_transport(&w.sim, 2)
    w.endpoints[2].desc.transport = sim_transport(&w.sim, 1)
    message_send(client, a, 0, []u8{2})
    _, found = world_wait(&w, 0, .Message)
    stats, _ := connection_stats(server, b)
    testing.expect(t, found && stats.address == address_memory(2), "it moved")
    message_send(server, b, 0, []u8{3})
    _, found = world_wait(&w, 1, .Message)
    testing.expect(t, found, "the answers follow")

    replay := [1]Datagram{{address_memory(0), old[:old_size]}}
    third := sim_transport(&w.sim, 3)
    for _ in 0..<3 {
        third.send(third.data, replay[:])
        for _ in 0..<50 { world_step(&w); testing.expect(t, len(server.events) == 0, "nothing is delivered again") }
    }
    stats, _ = connection_stats(server, b)
    testing.expect(t, stats.address == address_memory(2), "a replay moves nothing")
}

@(test)
both_ends_hear_how_a_connection_ends :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 2, {timeout = 3, keepalive = 1})
    defer world_destroy(&w)
    world_conditions(&w, {latency = 0.01})
    a, b, _ := world_connect(t, &w)
    testing.expect_value(t, endpoint_disconnect(w.endpoints[1], a, 42), Error.None)
    testing.expect_value(t, message_send(w.endpoints[1], a, 0, nil), Error.Gone)
    event, found := world_wait(&w, 0, .Disconnected, 0.1)
    testing.expect(t, found && event.connection == b && event.reason == .Closed && event.code == 42)

    // The slot is taken again: the old handle does not name the new connection.
    a2, b2, _ := world_connect(t, &w)
    testing.expect(t, a2 != a && b2 != b && u32(b2) == u32(b))
    testing.expect_value(t, message_send(w.endpoints[0], b, 0, nil), Error.Gone)

    world_conditions(&w, {loss = 1})
    start := w.sim.now
    event, found = world_wait(&w, 0, .Disconnected)
    testing.expect(t, found && event.reason == .Timeout && w.sim.now-start > 1.9 && w.sim.now-start < 3.1)

    c, _ := endpoint_connect(w.endpoints[1], {peer = w.keys[0].public, addresses = {address_memory(0)}})
    for event.connection != c { event, found = world_wait(&w, 1, .Disconnected); if !found { break } }
    testing.expect(t, found && event.reason == .Connect_Timeout)
}

// An hour without a word costs a datagram and its answer each keepalive, few wake-ups, and the
// connection answers at once afterwards.
@(test)
an_idle_connection_costs_little_and_stays :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 2)
    defer world_destroy(&w)
    world_conditions(&w, {latency = 0.02})
    a, _, _ := world_connect(t, &w)
    before, _ := connection_stats(w.endpoints[1], a)
    start, updates := w.sim.now, 0
    for w.sim.now-start < 3600 {
        updates += world_next(&w, 60)
        for e in w.endpoints { testing.expect(t, len(e.events) == 0, "nothing happens") }
    }
    after, _ := connection_stats(w.endpoints[1], a)
    datagrams := after.packets_sent-before.packets_sent+after.packets_received-before.packets_received
    testing.expectf(t, datagrams <= 2*(3600/15+2), "%d datagrams in an hour", datagrams)
    testing.expectf(t, updates <= 8*(3600/15+2), "%d updates in an hour", updates)
    message_send(w.endpoints[1], a, 0, []u8{1})
    start = w.sim.now
    for w.sim.now-start < 1 && len(w.endpoints[0].events) == 0 { world_next(&w, 60) }
    testing.expect(t, w.sim.now-start < 0.025, "the first message takes the latency of the path")
}

// A loop that sleeps until endpoint_due or a datagram moves a bulk stream as fast as one that spins,
// with losses to find by the clock.
@(test)
the_time_an_update_is_due_is_never_late :: proc(t: ^testing.T) {
    w: World
    LINK :: 2.5e6
    world_init(&w, 2)
    defer world_destroy(&w)
    path := Link_Conditions{latency = 0.02, loss = 0.02, bandwidth = LINK}
    world_conditions(&w, path)
    a, _, _ := world_connect(t, &w)
    s, _ := stream_open(w.endpoints[1], a)
    data := make([]u8, 64 << 10)
    defer delete(data)
    got, updates := 0, 0
    start := w.sim.now
    for w.sim.now-start < 10 {
        for { if n, _ := stream_write(w.endpoints[1], s, data); n < len(data) { break } }
        updates += world_next(&w, 1)
        for event in w.endpoints[0].events {
            if event.kind != .Stream { continue }
            for { n, _ := stream_read(w.endpoints[0], event.stream, data) or_break; if n == 0 { break }; got += n }
        }
    }
    testing.expectf(t, f64(got) > 0.8*LINK*10, "%.0f%% of the link", f64(got)/LINK/10*100)
    // A single datagram lost with nothing behind it is found by the probe.
    for _ in 0..<3 { world_step(&w, 1) }
    world_conditions(&w, {loss = 1})
    end := w.sim.now+0.001
    message_send(w.endpoints[1], a, 0, []u8{9})
    small, _ := stream_open(w.endpoints[1], a)
    stream_write(w.endpoints[1], small, []u8{7})
    for w.sim.now < end { world_step(&w, 0.0005) }
    world_conditions(&w, {latency = 0.02})
    start = w.sim.now
    found := false
    for !found && w.sim.now-start < 5 {
        world_next(&w, 1)
        for event in w.endpoints[0].events { found ||= event.kind == .Stream && event.stream.id == small.id }
    }
    testing.expectf(t, found && w.sim.now-start < 0.3, "it arrives %.0f ms later", (w.sim.now-start)*1e3)
}

// State that goes in the datagrams by itself: each write is resolved once, as what it was, one that
// a newer one overtook is not read, and a bulk stream does not hold it back.
@(test)
an_extension_adds_to_datagrams_and_hears_their_fate :: proc(t: ^testing.T) {
    State :: struct {
        left, written: int,
        fate: map[u64]bool,
        read: map[u64]bool,
        newest: u64,
        ordered: bool,
    }
    states: [2]State
    states[0].ordered = true
    defer for s in states { delete(s.fate); delete(s.read) }
    w: World
    world_init(&w, 2)
    defer world_destroy(&w)
    for e, i in w.endpoints {
        e.desc.extension = {&states[i],
            proc(data: rawptr, c: Connection, number: u64, out: []u8) -> int {
                s := (^State)(data)
                if s.left == 0 { return 0 }
                s.left -= 1
                s.written += 1
                for &b in out[:200] { b = u8(number) }
                return 200
            },
            proc(data: rawptr, c: Connection, number: u64, bytes: []u8) -> bool {
                s := (^State)(data)
                s.ordered &&= number > s.newest
                s.newest = number
                s.read[number] = true
                return len(bytes) == 200 && bytes[0] == u8(number)
            },
            proc(data: rawptr, c: Connection, number: u64, received: bool) {
                s := (^State)(data)
                ensure(number not_in s.fate, "a datagram is resolved once")
                s.fate[number] = received
            }}
    }
    a, _, _ := world_connect(t, &w)
    world_conditions(&w, {latency = 0.02, loss = 0.05, jitter = 0.003, bandwidth = 2.5e6})
    bulk, _ := stream_open(w.endpoints[1], a)
    data: [64 << 10]u8
    for step in 0..<6000 {
        if step < 5000 {
            stream_write(w.endpoints[1], bulk, data[:])
            if step%16 == 0 { states[1].left += 1; extension_send(w.endpoints[1], a) }
        }
        world_step(&w)
        for event in w.endpoints[0].events { if event.kind == .Stream { for { n, _ := stream_read(w.endpoints[0], event.stream, data[:]) or_break; if n == 0 { break } } } }
        for event in w.endpoints[1].events { testing.expectf(t, event.kind != .Disconnected, "%v", event) }
    }
    s := &states[1]
    testing.expect_value(t, s.written, 313)
    testing.expect_value(t, len(s.fate), s.written)
    testing.expect(t, states[0].ordered && len(states[0].read) > 280, "most are read, in order")
    received := 0
    for number, arrived in s.fate {
        if arrived { received += 1; testing.expect(t, number in states[0].read, "what is said to have arrived was read") }
    }
    testing.expect(t, received > 280)
}

@(test)
runs_of_arrivals_read_back_and_refuse_what_does_not_add_up :: proc(t: ^testing.T) {
    buffer: [2000]u8
    for loss in ([]int{0, 2, 50, 100}) {
        for count in ([]int{0, 1, 63, 64, 65, 700, ACK_WINDOW}) {
            for budget in ([]int{3, 100, len(buffer)}) {
                bits: Arrivals
                for i in 0..<ACK_WINDOW { if rand.int_max(100) >= loss { arrivals_mark(&bits, u64(i+1)) } }
                w := Writer{buffer = buffer[:]}
                covered := runs_write(&w, &bits, count, budget)
                testing.expect(t, w.used <= budget && covered <= count)
                testing.expect(t, covered == count || budget < len(buffer) || loss == 50 && count == ACK_WINDOW, "all of them fit")
                r := Reader{rest = buffer[:w.used]}
                got, got_count, ok := runs_read(&r)
                testing.expect(t, ok && int(got_count) == covered && len(r.rest) == 0)
                for i in 1..=ACK_WINDOW {
                    if arrived(&got, u64(i)) != (i <= covered && arrived(&bits, u64(i))) { testing.fail_now(t, "each bit reads back") }
                }
            }
        }
    }
    for bytes in ([][]u8{{3, 0, 1, 0, 5}, {4, 0, 1, 255, 255, 1}, {3, 0, 1, 5}, {2, 0, 1, 128}, {5, 0, 0, 255, 31, 1, 0}}) {
        r := Reader{rest = bytes}
        _, _, ok := runs_read(&r)
        testing.expectf(t, !ok, "%v is refused", bytes)
    }
}

// Bytes from anyone never crash an endpoint or reach the application. Random frames under the keys
// of a connection may end it, and nothing worse.
@(test)
hostile_bytes_end_a_connection_at_worst :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 3, {max_streams = 4, stream_bytes = 16 << 10})
    defer world_destroy(&w)
    a, b, _ := world_connect(t, &w)
    stranger := sim_transport(&w.sim, 2)
    buffer: [PACKET_BYTES]u8
    for _ in 0..<3000 {
        size := 1+rand.int_max(PACKET_BYTES)
        for &byte in buffer[:size] { byte = u8(rand.uint32()) }
        buffer[0] = u8(rand.int_max(int(max(Packet))+2))
        if rand.int_max(2) == 0 { buffer[3], buffer[4] = 0, 0 }
        batch := [1]Datagram{{address_memory(rand.int_max(2)), buffer[:size]}}
        stranger.send(stranger.data, batch[:])
        world_step(&w)
        for e in w.endpoints[:2] { testing.expect(t, len(e.events) == 0) }
    }
    testing.expect(t, peer_from(w.endpoints[1], a) != nil && peer_from(w.endpoints[0], b) != nil, "the connection holds")

    ended := 0
    for _ in 0..<2000 {
        if peer_from(w.endpoints[1], a) == nil || peer_from(w.endpoints[0], b) == nil {
            endpoint_disconnect(w.endpoints[1], a)
            world_step(&w)
            a, b, _ = world_connect(t, &w)
            ended += 1
        }
        p := peer_from(w.endpoints[1], a)
        datagram := datagram_begin(p)
        if rand.int_max(4) == 0 { datagram.used = 0 }
        size := rand.int_max(60)
        for &byte in datagram.buffer[datagram.used:][:size] { byte = u8(rand.int_max(16)) }
        datagram.used += size
        datagram_send(p, &datagram, true)
        world_step(&w)
    }
    testing.expect(t, ended > 100)
}

// The last bytes and the goodbye come in the same update to an end that was busy elsewhere.
@(test)
what_arrived_before_a_goodbye_can_be_read :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 2)
    defer world_destroy(&w)
    a, _, _ := world_connect(t, &w)
    client, server := w.endpoints[1], w.endpoints[0]
    s, _ := stream_open(client, a)
    data, buffer: [20_000]u8
    for &b, i in data { b = pattern(0, i) }
    stream_write(client, s, data[:])
    stream_finish(client, s)
    for _ in 0..<20 { w.sim.now += STEP; endpoint_update(client, w.sim.now) }
    endpoint_disconnect(client, a)
    w.sim.now += STEP
    got, ended, over := 0, false, false
    for event in endpoint_update(server, w.sim.now) {
        #partial switch event.kind {
        case .Stream:
            got, ended, _ = stream_read(server, event.stream, buffer[:])
            _, err := stream_write(server, event.stream, data[:1])
            testing.expect_value(t, err, Error.Gone)
        case .Disconnected: over = true
        }
    }
    testing.expect(t, got == len(data) && ended && over && buffer == data)
    world_step(&w)
    testing.expect_value(t, w.endpoints[0].stats.connections, 0)
}
