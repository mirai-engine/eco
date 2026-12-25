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

// Only what asks is acknowledged: two ends whose last datagrams come out of order fall silent, and do
// not go on acknowledging the acknowledgements of each other. Each arrival is an update of its own here, as
// one update answers all that came since the last.
@(test)
ends_fall_silent_after_a_transfer_that_the_path_reordered :: proc(t: ^testing.T) {
    SIZE :: 1 << 20
    for conditions, i in ([]Link_Conditions{
        {latency = 0.02, jitter = 0.01},
        {latency = 0.02, jitter = 0.02, loss = 0.02},
        {latency = 0.02, jitter = 0.01, reorder = 0.5, reorder_delay = 0.02},
        {latency = 0.05, jitter = 0.05, loss = 0.01, duplicate = 0.05},
    }) {
        w: World
        world_init(&w, 2, seed = u64(i+1))
        defer world_destroy(&w)
        a, _, _ := world_connect(t, &w)
        world_conditions(&w, conditions)
        s, _ := stream_open(w.endpoints[1], a)
        buffer: [16 << 10]u8
        written, got := 0, 0
        for end := w.sim.now+30; w.sim.now < end && got < SIZE; {
            for written < SIZE {
                n, _ := stream_write(w.endpoints[1], s, buffer[:min(len(buffer), SIZE-written)])
                written += n
                if n == 0 { break }
            }
            world_next(&w, STEP)
            for event in w.endpoints[0].events {
                if event.kind != .Stream { continue }
                for { n, _ := stream_read(w.endpoints[0], event.stream, buffer[:]) or_break; if n == 0 { break }; got += n }
            }
        }
        testing.expect_value(t, got, SIZE)
        sent :: proc(w: ^World) -> u64 { return w.sim.endpoints[0].line.stats.sent+w.sim.endpoints[1].line.stats.sent }
        during := sent(&w)
        for end := w.sim.now+10; w.sim.now < end; { world_next(&w, 1) }
        // The last acknowledgements, and a few questions while nothing goes.
        after := sent(&w)-during
        testing.expectf(t, after < 100, "path %d: %d datagrams of the transfer, and %d in the 10 s after it", i, during, after)
    }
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
// once the opener answered there, so do the acceptor's. A datagram replayed from a third moves nothing.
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
    testing.expect(t, found && stats.address == address_memory(1), "it is not proven yet")
    for _ in 0..<25 { world_step(&w) }
    stats, _ = connection_stats(server, b)
    testing.expect(t, stats.address == address_memory(2), "a round trip later it moved")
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

// Both ends get another address at once, and one datagram of one of them comes to the new one of the other,
// as with a broadcast. They find each other with few datagrams.
@(test)
two_that_move_at_once_find_each_other :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 4)
    defer world_destroy(&w)
    world_conditions(&w, {latency = 0.01})
    a, b, _ := world_connect(t, &w)
    server, client := w.endpoints[0], w.endpoints[1]
    for _ in 0..<200 { world_step(&w) }
    server.desc.transport = sim_transport(&w.sim, 2)
    copied := false
    tap := Tap{inner = sim_transport(&w.sim, 3), data = &copied, sends = proc(data: rawptr, datagram: ^Datagram) -> bool {
        copied := (^bool)(data)
        if !copied^ { copied^, datagram.address = true, address_memory(2) }
        return true
    }}
    client.desc.transport = tap_transport(&tap)
    w.endpoints[2].desc.transport, w.endpoints[3].desc.transport = sim_transport(&w.sim, 0), sim_transport(&w.sim, 1)
    before, _ := connection_stats(server, b)
    message_send(client, a, 0, []u8{1})
    for _ in 0..<500 { world_step(&w) }
    here, _ := connection_stats(client, a)
    there, _ := connection_stats(server, b)
    testing.expect_value(t, here.address, address_memory(2))
    testing.expect_value(t, there.address, address_memory(3))
    testing.expectf(t, there.packets_sent-before.packets_sent < 15, "%d datagrams", there.packets_sent-before.packets_sent)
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
    testing.expect(t, found && event.connection == b && event.reason == .Closed && event.code == 42 && event.delivered)
    event, found = world_wait(&w, 1, .Disconnected, 0.1)
    testing.expect(t, found && event.connection == a && event.reason == .Closed && event.code == 0 && event.delivered)

    // The slot is taken again: the old handle does not name the new connection.
    a2, b2, _ := world_connect(t, &w)
    testing.expect(t, a2 != a && b2 != b && u32(b2) == u32(b))
    testing.expect_value(t, message_send(w.endpoints[0], b, 0, nil), Error.Gone)

    world_conditions(&w, {loss = 1})
    start := w.sim.now
    event, found = world_wait(&w, 0, .Disconnected)
    testing.expect(t, found && event.reason == .Timeout && w.sim.now-start > 3 && w.sim.now-start < 4.5)

    c, _ := endpoint_connect(w.endpoints[1], {peer = w.keys[0].public, addresses = {address_memory(0)}})
    event = {}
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
    count :: proc(w: ^World, a: Connection) -> u64 {
        s, _ := connection_stats(w.endpoints[1], a)
        return s.packets_sent+s.packets_received
    }
    // In the first minute, from two seconds after something was said.
    message_send(w.endpoints[1], a, 0, []u8{1})
    for end := w.sim.now+2; w.sim.now < end; { world_step(&w) }
    before := count(&w, a)
    start, updates := w.sim.now, 0
    for w.sim.now-start < 60 { world_next(&w, 60) }
    testing.expectf(t, count(&w, a)-before <= 10, "%d datagrams in the first minute", count(&w, a)-before)
    before = count(&w, a)
    start = w.sim.now
    for w.sim.now-start < 3600 {
        updates += world_next(&w, 60)
        for e in w.endpoints { testing.expect(t, len(e.events) == 0, "nothing happens") }
    }
    datagrams := count(&w, a)-before
    testing.expectf(t, datagrams <= 2*(3600/20+2), "%d datagrams in an hour", datagrams)
    testing.expectf(t, updates <= 8*(3600/20+2), "%d updates in an hour", updates)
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
    for {
        stats, _ := connection_stats(w.endpoints[1], a)
        if stats.unacknowledged == 0 { break }
        world_next(&w, 1)
        for event in w.endpoints[0].events {
            if event.kind == .Stream { for { n, _ := stream_read(w.endpoints[0], event.stream, data) or_break; if n == 0 { break } } }
        }
    }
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
    world_init(&w, 3, {max_streams = 4, stream_bytes = 16 << 10, max_per_key = 64})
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

    // Some of them are an Abort, after which the receiver stays for three seconds to answer copies: it has
    // ended for the application, and what is left is given up for the next connection.
    ended := 0
    for _ in 0..<2000 {
        p, q := peer_from(w.endpoints[1], a), peer_from(w.endpoints[0], b)
        if p == nil || p.state != .Connected || q == nil || q.state != .Connected {
            endpoint_abort(w.endpoints[1], a)
            endpoint_abort(w.endpoints[0], b)
            ok: bool
            a, b, ok = world_connect(t, &w)
            if !ok { return }
            ended += 1
            p = peer_from(w.endpoints[1], a)
        }
        datagram := datagram_begin(p)
        if rand.int_max(4) == 0 { datagram.used = 0 }
        size := rand.int_max(60)
        for &byte in datagram.buffer[datagram.used:][:size] { byte = u8(rand.int_max(16)) }
        datagram.used += size
        datagram_send(p, &datagram, true)
        world_step(&w)
    }
    testing.expectf(t, ended > 500, "%d ended", ended)
}

// The accepting end crashes and comes back. An end that only waits for a stream learns it in little
// more than a second, and one that comes back later, soon after, also while its application goes on
// sending. A stranger that asks hears nothing.
@(test)
an_end_that_restarted_is_noticed :: proc(t: ^testing.T) {
    for run in 0..<4 {
        away, talks := f64(run%2)*6, run >= 2
        w: World
        world_init(&w, 3)
        defer world_destroy(&w)
        world_conditions(&w, {latency = 0.02, loss = 0.05})
        a, _, _ := world_connect(t, &w)
        s, _ := stream_open(w.endpoints[1], a)
        stream_write(w.endpoints[1], s, []u8{1})
        _, found := world_wait(&w, 0, .Stream)
        testing.expect(t, found)
        // It says no goodbye.
        w.endpoints[0].desc.transport.send = proc(data: rawptr, batch: []Datagram) {}
        for start := w.sim.now; w.sim.now-start < away; { if talks { message_send(w.endpoints[1], a, 0, []u8{1}) }; world_step(&w) }
        endpoint_destroy(w.endpoints[0])
        world_endpoint(&w, 0)
        start := w.sim.now
        event: Event
        for found = false; !found && w.sim.now-start < 10; {
            if talks { message_send(w.endpoints[1], a, 0, []u8{1}) }
            world_step(&w)
            event, found = event_find(w.endpoints[1], .Disconnected)
        }
        testing.expectf(t, found && event.connection == a && event.reason == .Forgotten && w.sim.now-start < 2.5,
            "%v after %.1f s", event.reason, w.sim.now-start)
        testing.expect_value(t, try_connect(&w, {peer = w.keys[0].public}), Disconnect_Reason.None)

        sent := w.sim.endpoints[0].line.stats.sent
        check_send(w.endpoints[2], address_memory(0), .Check, 77, 1, mac_key(w.keys[2].public))
        for _ in 0..<100 { world_step(&w) }
        testing.expect_value(t, w.sim.endpoints[0].line.stats.sent, sent)
    }
}

// Somebody on the path, who sees the nonce of a Check, says that a connection is forgotten which answers.
@(test)
a_forged_unknown_ends_nothing_that_answers :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 3)
    defer world_destroy(&w)
    world_conditions(&w, {latency = 0.05})
    a, b, _ := world_connect(t, &w)
    p := peer_from(w.endpoints[1], a)
    for _ in 0..<20 {
        p.probes, p.check = CHECK_PROBES, 5
        bytes: [UNKNOWN_BYTES]u8
        writer := Writer{buffer = bytes[:]}
        put_u8(&writer, u8(Packet.Unknown))
        put_u64(&writer, p.salt)
        put_u64(&writer, p.check)
        remac(w.endpoints[0], bytes[:])
        forge(w.endpoints[1], bytes[:], address_memory(0))
        testing.expect_value(t, p.forgotten, w.endpoints[1].now)
        for _ in 0..<300 { world_step(&w) }
    }
    testing.expect(t, peer_from(w.endpoints[1], a) != nil && peer_from(w.endpoints[0], b) != nil)
}

// The path goes for good while one end waits for a stream and the other has nothing to say.
@(test)
a_dead_path_ends_both_ends_in_time :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 2)
    defer world_destroy(&w)
    world_conditions(&w, {latency = 0.02})
    a, _, _ := world_connect(t, &w)
    s, _ := stream_open(w.endpoints[1], a)
    stream_write(w.endpoints[1], s, []u8{1})
    for _ in 0..<50_000 {
        world_step(&w)
        for e in w.endpoints { testing.expect(t, !connection_ended(e), "fifty silent seconds are no failure") }
    }
    world_conditions(&w, {loss = 1})
    start, ended := w.sim.now, [2]f64{}
    for w.sim.now-start < 30 {
        world_step(&w)
        for e, i in w.endpoints {
            if event, found := event_find(e, .Disconnected); found && event.reason == .Timeout { ended[i] = w.sim.now-start }
        }
    }
    testing.expectf(t, min(ended[0], ended[1]) > 11 && max(ended[0], ended[1]) <= 15, "after %v s", ended)
}

// The address of the receiver of a bulk stream changes, at many moments: it has nothing to say, and the
// sender keeps sending to where it was.
@(test)
a_receiver_that_moved_is_found_again :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 2, spare = 40)
    defer world_destroy(&w)
    world_conditions(&w, {latency = 0.02, bandwidth = 2.5e6})
    nat: Nat
    nat_init(&nat, &w, 1, 2)
    defer nat_destroy(&nat)
    _, b, _ := world_connect(t, &w)
    s, _ := stream_open(w.endpoints[0], b)
    data: [64 << 10]u8
    last, moves, stall := w.sim.now, w.sim.now+1.5, 0.0
    for end := w.sim.now+30; w.sim.now < end; {
        stream_write(w.endpoints[0], s, data[:])
        if w.sim.now >= moves { nat_rebind(&nat); moves += 1.0137 }
        world_step(&w)
        for event in w.endpoints[1].events {
            testing.expect(t, event.kind != .Disconnected)
            if event.kind != .Stream { continue }
            for { n, _ := stream_read(w.endpoints[1], event.stream, data[:]) or_break; if n == 0 { break } }
            stall = max(stall, w.sim.now-last)
            last = w.sim.now
        }
    }
    testing.expectf(t, stall > 0 && stall < 1, "it stalls for %.2f s", stall)
}

// A bulk sender moves to a path with twenty times the round trip: what the old one measured would keep it
// at a fraction of the new one for ten seconds.
@(test)
another_path_is_measured_anew :: proc(t: ^testing.T) {
    LINK :: 2.5e6
    w: World
    world_init(&w, 2, spare = 1)
    defer world_destroy(&w)
    world_conditions(&w, {latency = 0.005})
    w.sim.endpoints[1].line.conditions = {latency = 0.005, bandwidth = LINK}
    w.sim.endpoints[2].line.conditions = {latency = 0.195, bandwidth = LINK}
    a, _, _ := world_connect(t, &w)
    s, _ := stream_open(w.endpoints[1], a)
    data := make([]u8, 256 << 10)
    defer delete(data)
    got := 0
    for step in 0..<9000 {
        if step == 3000 { w.endpoints[1].desc.transport = sim_transport(&w.sim, 2) }
        for { if n, _ := stream_write(w.endpoints[1], s, data); n < len(data) { break } }
        world_step(&w)
        for event in w.endpoints[0].events {
            if event.kind != .Stream { continue }
            for { n, _ := stream_read(w.endpoints[0], event.stream, data) or_break; if n == 0 { break }; if step >= 5000 { got += n } }
        }
    }
    share := f64(got)/(LINK*4)
    testing.expectf(t, share > 0.7, "%.0f%% of the link, from two seconds after it moved", share*100)
}

@(private)
connection_ended :: proc(e: ^Endpoint) -> bool {
    _, ended := event_find(e, .Disconnected)
    return ended
}

// A datagram arrives, its acknowledgement is lost and the path goes out for longer than an
// acknowledgement can say that it waited. The one that comes at last is no measure of the path.
@(test)
an_outage_is_not_a_round_trip :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 2)
    defer world_destroy(&w)
    path := Link_Conditions{latency = 0.02}
    world_conditions(&w, path)
    a, b, _ := world_connect(t, &w)
    s, _ := stream_open(w.endpoints[1], a)
    for _ in 0..<200 { world_step(&w) }
    stream_write(w.endpoints[1], s, []u8{1})
    _, found := world_wait(&w, 0, .Stream)
    testing.expect(t, found)
    world_conditions(&w, {loss = 1})
    for _ in 0..<3000 { world_step(&w) }
    world_conditions(&w, path)
    message_send(w.endpoints[0], b, 0, []u8{1})
    longest := 0.0
    for _ in 0..<200 {
        world_step(&w)
        stats, _ := connection_stats(w.endpoints[1], a)
        longest = max(longest, stats.rtt)
    }
    testing.expectf(t, longest > 0 && longest < 0.1, "%.0f ms", longest*1e3)
}
