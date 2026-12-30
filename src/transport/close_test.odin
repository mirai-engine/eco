package transport

import "core:math/rand"
import "core:testing"

// Reads all that is there now.
@(private)
read_all :: proc(e: ^Endpoint, s: Stream, into: []u8) -> (count: int, end: bool, err: Error) {
    for !end && err == nil {
        n: int
        n, end, err = stream_read(e, s, into[count:])
        count += n
        if n == 0 { break }
    }
    return
}

// What was written before leaving arrives over a bad link, and each end hears once that it did.
@(test)
what_was_written_before_leaving_arrives :: proc(t: ^testing.T) {
    for round in 0..<30 {
        w: World
        world_init(&w, 2, seed = u64(round)+1)
        defer world_destroy(&w)
        a, b, _ := world_connect(t, &w)
        world_conditions(&w, {latency = 0.02, jitter = 0.01, loss = 0.25})
        client, server := w.endpoints[1], w.endpoints[0]
        s, _ := stream_open(client, a)
        data, buffer: [50_000]u8
        for &byte, i in data { byte = pattern(0, i) }
        stream_write(client, s, data[:])
        // Without its end one time in two: the reader has the bytes and no end.
        finished := round%2 == 0
        if finished { stream_finish(client, s) }
        testing.expect_value(t, endpoint_disconnect(client, a, 9), Error.None)
        _, err := stream_write(client, s, data[:1])
        testing.expect_value(t, err, Error.Gone)
        outcomes: [2]int
        got, ended := 0, false
        for start := w.sim.now; w.sim.now-start < 20; {
            world_step(&w)
            for e, i in w.endpoints {
                for event in e.events {
                    if event.kind != .Disconnected { continue }
                    testing.expect(t, event.reason == .Closed && event.delivered && event.code == 9)
                    outcomes[i] += 1
                }
            }
            // Slowly, and long after the connection ended.
            if int(w.sim.now*1000)%40 == 0 && !ended && got < len(data)+1 {
                n: int
                n, ended, err = stream_read(server, {b, s.id}, buffer[got:][:min(1000, len(data)-got)])
                got += n
                if err != nil { break }
            }
        }
        testing.expect_value(t, outcomes, [2]int{1, 1})
        testing.expectf(t, got == len(data) && ended == finished && buffer == data, "%d bytes, end %v", got, ended)
        for e in w.endpoints { testing.expect(t, e.slots[0].peer == nil && e.stats.connections == 0) }
    }
}

// Who hears a Close is done: what had arrived can be read at both ends, and what was still to go did not arrive.
@(test)
a_close_ends_the_other_end_at_once :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 2)
    defer world_destroy(&w)
    a, b, _ := world_connect(t, &w)
    world_conditions(&w, {latency = 0.02, bandwidth = 1e6})
    client, server := w.endpoints[1], w.endpoints[0]
    s, _ := stream_open(server, b)
    data, buffer: [100_000]u8
    for &byte, i in data { byte = pattern(1, i) }
    written, _ := stream_write(server, s, data[:])
    for _ in 0..<30 { world_step(&w) }
    endpoint_disconnect(client, a)
    outcome, found := world_wait(&w, 0, .Disconnected, 1)
    testing.expect(t, found && outcome.reason == .Closed && !outcome.delivered)
    _, found = world_wait(&w, 1, .Disconnected, 1)
    testing.expect(t, found)
    got, _, _ := read_all(client, {a, s.id}, buffer[:])
    testing.expectf(t, got > 0 && got < written && string(buffer[:got]) == string(data[:got]), "%d of %d", got, written)
}

// The other application does not read: closing ends in a failure, never as if all had arrived.
@(test)
closing_without_a_reader_is_a_failure :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 2, without_growth({timeout = 2, stream_bytes = 16 << 10}))
    defer world_destroy(&w)
    a, b, _ := world_connect(t, &w)
    client, server := w.endpoints[1], w.endpoints[0]
    s, _ := stream_open(client, a)
    data, buffer: [16 << 10]u8
    written := 0
    for _ in 0..<2 {
        n, _ := stream_write(client, s, data[:])
        written += n
        for _ in 0..<100 { world_step(&w) }
    }
    endpoint_disconnect(client, a)
    outcomes: [2]Event
    for end := w.sim.now+3; w.sim.now < end; {
        world_step(&w)
        for e, i in w.endpoints { if event, found := event_find(e, .Disconnected); found { outcomes[i] = event } }
    }
    testing.expect(t, outcomes[1].reason == .Incomplete && outcomes[0].reason == .Closed)
    testing.expect(t, !outcomes[1].delivered)
    n, _, _ := read_all(server, {b, s.id}, buffer[:])
    testing.expectf(t, n < written, "%d of %d", n, written)
}

// A Close goes until it is acknowledged, for some seconds: the first ones that are lost cost the other end a moment.
@(test)
a_close_is_repeated_until_it_is_acknowledged :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 2)
    defer world_destroy(&w)
    a, _, _ := world_connect(t, &w)
    client := w.endpoints[1]
    for _ in 0..<100 { world_step(&w) }
    world_conditions(&w, {loss = 1})
    p := peer_from(client, a)
    testing.expect_value(t, endpoint_abort(client, a, 7), Error.None)
    for _ in 0..<1500 { world_step(&w) }
    testing.expect(t, client.slots[0].peer == p && p.lingers)
    world_conditions(&w, {})
    event, found := world_wait(&w, 0, .Disconnected, 1.1)
    testing.expect(t, found && event.reason == .Closed && event.code == 7)
    for _ in 0..<50 { world_step(&w) }
    testing.expect(t, client.slots[0].peer == nil)
    // Nobody is there to hear it.
    a, _, _ = world_connect(t, &w)
    world_conditions(&w, {loss = 1})
    endpoint_abort(client, a)
    for _ in 0..<3100 { world_step(&w) }
    testing.expect(t, client.slots[0].peer == nil)
}

// What reaches an end that has given up is not taken: the other end hears that it was not delivered.
@(test)
who_gave_up_takes_nothing_more :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 2, without_growth({timeout = 2, stream_bytes = 16 << 10}))
    defer world_destroy(&w)
    a, b, _ := world_connect(t, &w)
    world_conditions(&w, {latency = 0.05})
    client, server := w.endpoints[1], w.endpoints[0]
    s, _ := stream_open(client, a)
    data: [16 << 10]u8
    for _ in 0..<2 {
        stream_write(client, s, data[:])
        for _ in 0..<500 { world_step(&w) }
    }
    endpoint_disconnect(client, a)
    event, found := world_wait(&w, 1, .Disconnected)
    testing.expect(t, found && event.reason == .Incomplete && !event.delivered)
    n, err := stream_write(server, {b, s.id}, data[:10])
    testing.expect(t, n == 10 && err == nil)
    event, found = world_wait(&w, 0, .Disconnected)
    testing.expect(t, found && event.reason == .Closed && !event.delivered)
    for _ in 0..<200 { world_step(&w) }
    n, _, _ = stream_read(client, s, data[:])
    testing.expect_value(t, n, 0)
}

// The other end writes on and on and never reads: that does not keep a closing connection.
@(test)
what_arrives_does_not_put_off_the_end :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 2, without_growth({timeout = 2, stream_bytes = 16 << 10}))
    defer world_destroy(&w)
    a, b, _ := world_connect(t, &w)
    client, server := w.endpoints[1], w.endpoints[0]
    s, _ := stream_open(client, a)
    data: [16 << 10]u8
    for _ in 0..<2 {
        stream_write(client, s, data[:])
        for _ in 0..<100 { world_step(&w) }
    }
    endpoint_disconnect(client, a)
    ended := false
    for end := w.sim.now+4; w.sim.now < end && !ended; {
        stream_write(server, {b, s.id}, data[:100])
        world_step(&w)
        stream_read(client, s, data[:])
        _, ended = event_find(client, .Disconnected)
    }
    testing.expect(t, ended)
}

// One end has the outcome and the other does not hear that it does. It answers meanwhile.
@(test)
the_end_that_has_the_outcome_waits_for_the_other :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 2)
    defer world_destroy(&w)
    a, _, _ := world_connect(t, &w)
    client := w.endpoints[1]
    for _ in 0..<100 { world_step(&w) }
    lost := true
    tap := Tap{inner = client.desc.transport, data = &lost, receives = proc(data: rawptr, d: ^Datagram) -> bool {
        return !(^bool)(data)^ || d.bytes[8] != u8(Packet.Data)
    }}
    client.desc.transport = tap_transport(&tap)
    endpoint_disconnect(client, a)
    event, found := world_wait(&w, 0, .Disconnected)
    testing.expect(t, found && event.reason == .Closed)
    for _ in 0..<2000 {
        world_step(&w)
        _, found = event_find(client, .Disconnected)
        if !testing.expect(t, !found) { return }
    }
    lost = false
    event, found = world_wait(&w, 1, .Disconnected, 1)
    testing.expect(t, found && event.reason == .Closed)
}

@(test)
an_endpoint_destroyed_says_that_it_gave_up :: proc(t: ^testing.T) {
    for gives_up in 0..<2 {
        w: World
        world_init(&w, 2)
        defer world_destroy(&w)
        a, _, _ := world_connect(t, &w)
        s, _ := stream_open(w.endpoints[1], a)
        stream_write(w.endpoints[1], s, []u8{42})
        if gives_up == 0 {
            endpoint_destroy(w.endpoints[1])
            world_endpoint(&w, 1)
        } else {
            testing.expect_value(t, endpoint_abort(w.endpoints[1], a, 7), Error.None)
            testing.expect_value(t, endpoint_abort(w.endpoints[1], a), Error.Gone)
        }
        event, found := world_wait(&w, 0, .Disconnected)
        testing.expect(t, found && event.reason == .Closed && event.code == u32(7*gives_up))
        testing.expect(t, len(w.endpoints[1].events) == 0)
    }
}

// What arrived stays while somebody reads it, however slowly. When nobody does it goes, and that does
// not look like the end of the stream.
@(test)
what_arrived_stays_while_it_is_read :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 2, {timeout = 2})
    defer world_destroy(&w)
    a, b, _ := world_connect(t, &w)
    server := w.endpoints[0]
    s, _ := stream_open(w.endpoints[1], a)
    for i in 0..<6 { stream_write(w.endpoints[1], s, []u8{u8(40+i)}) }
    endpoint_disconnect(w.endpoints[1], a)
    event, found := world_wait(&w, 0, .Disconnected)
    testing.expect(t, found && event.reason == .Closed)
    buffer: [1]u8
    for i in 0..<5 {
        for _ in 0..<1500 { world_step(&w) }
        n, _, err := stream_read(server, {b, s.id}, buffer[:])
        testing.expectf(t, n == 1 && err == nil && buffer[0] == u8(40+i), "read %d: %d %v", i, n, err)
    }
    for _ in 0..<2100 { world_step(&w) }
    n, end, err := stream_read(server, {b, s.id}, buffer[:])
    testing.expect(t, n == 0 && !end && err == .Expired)
    testing.expect(t, server.slots[0].peer == nil)
}

// A program that sleeps until an update is due sends the Close at once.
@(test)
a_disconnect_is_due_at_once :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 2)
    defer world_destroy(&w)
    a, _, _ := world_connect(t, &w)
    for _ in 0..<100 { world_step(&w) }
    endpoint_disconnect(w.endpoints[1], a)
    testing.expect_value(t, endpoint_due(w.endpoints[1]), 0.0)
    for _ in 0..<100 { world_step(&w) }
    a, _, _ = world_connect(t, &w)
    for _ in 0..<100 { world_step(&w) }
    endpoint_abort(w.endpoints[1], a)
    testing.expect_value(t, endpoint_due(w.endpoints[1]), 0.0)
}

// Either end or both leave at any moment, with bytes on their way in both directions on several
// streams, losses, and readers that are slow, pause, or stop for good. An end that hears that all it had
// accepted was delivered can rely on it, and one that leaves in order has that.
@(test)
the_outcome_is_what_the_other_end_can_read :: proc(t: ^testing.T) {
    STREAMS :: 3
    Side :: struct {
        accepted, got: [2*STREAMS]int, // by stream id
        read_at: f64,
        leaves: f64,
        stops, left: bool,
        outcome: Event,
        over: bool,
    }
    delivered, failed := 0, 0
    data: [40_000]u8
    buffer: [5000]u8
    for round in 0..<30 {
        w: World
        world_init(&w, 2, {timeout = 1.5, stream_bytes = 16 << 10}, seed = rand.uint64())
        defer world_destroy(&w)
        connections: [2]Connection
        connections[1], connections[0], _ = world_connect(t, &w)
        world_conditions(&w, {latency = 0.01, jitter = 0.005, loss = rand.choice([]f32{0, 0.05, 0.2}), bandwidth = rand.choice([]f64{0, 200e3})})
        sides: [2]Side
        start := w.sim.now
        for &side in sides {
            side.leaves = start+rand.float64_range(0, 0.6)
            side.stops = rand.int_max(5) == 0
        }
        if rand.int_max(2) == 0 { sides[rand.int_max(2)].leaves = max(f64) }
        for e, i in w.endpoints { for _ in 0..<STREAMS { stream_open(e, connections[i]) } }
        for w.sim.now-start < 300 && !(sides[0].over && sides[1].over) {
            for &side, i in sides {
                e, c := w.endpoints[i], connections[i]
                if side.outcome.connection == 0 && w.sim.now-start < 3 {
                    id := u32(rand.int_max(2*STREAMS))
                    for &byte, k in data[:3000] { byte = pattern(id, side.accepted[id]+k) }
                    n, _ := stream_write(e, {c, id}, data[:rand.int_max(3000)])
                    side.accepted[id] += n
                }
                if w.sim.now >= side.leaves { side.left = endpoint_disconnect(e, c) == nil; side.leaves = max(f64) }
                if side.stops || w.sim.now < side.read_at || side.over { continue }
                side.read_at = w.sim.now+rand.choice([]f64{0, 0.005, 0.05, 0.4})
                gone := 0
                for id in u32(0)..<2*STREAMS {
                    n, _, err := stream_read(e, {c, id}, buffer[:rand.int_max(len(buffer))+1])
                    for byte, k in buffer[:n] { if byte != pattern(id, side.got[id]+k) { testing.fail_now(t, "every byte in its place") } }
                    side.got[id] += n
                    if err != nil { gone += 1 }
                }
                side.over = side.outcome.kind == .Disconnected && side.outcome.connection != 0 && gone == 2*STREAMS
            }
            world_step(&w)
            for &side, i in sides {
                for event in w.endpoints[i].events {
                    if event.kind != .Disconnected { continue }
                    testing.expect(t, side.outcome.connection == 0, "one outcome")
                    side.outcome = event
                }
                if side.stops && side.outcome.connection != 0 { side.over = true }
            }
        }
        for side, i in sides {
            other := sides[1-i]
            testing.expectf(t, side.over, "round %d: it ends", round)
            // One that stopped reading could have read what its connection holds.
            readable := other.got
            if other.stops {
                p := peer_from(w.endpoints[1-i], connections[1-i])
                if p == nil { continue }
                for id, s in p.streams {
                    for !s.reset && stream_whole(s) { m, _ := stream_first(s); readable[id] += m.size; stream_consume(w.endpoints[1-i], p, s, MESSAGE_HEAD+m.size) }
                }
            }
            testing.expectf(t, !side.outcome.delivered || readable == side.accepted, "round %d side %d: %v delivered %v, accepted %v, readable %v",
                round, i, side.outcome.reason, side.outcome.delivered, side.accepted, readable)
            testing.expect(t, side.outcome.reason != .Closed || !side.left || other.left || side.outcome.delivered)
            if side.outcome.delivered { delivered += 1 } else { failed += 1 }
        }
    }
    // A Close cuts off what the other end was sending, so many are not.
    testing.expectf(t, delivered > 5 && failed > 0, "%d delivered, %d not", delivered, failed)
}

// Somebody who reads a little every now and then is a reader: what is written goes on, though it takes
// many times the limit.
@(test)
a_slow_reader_does_not_fail_a_closing_writer :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 2, {timeout = 2})
    defer world_destroy(&w)
    a, b, _ := world_connect(t, &w)
    s, _ := stream_open(w.endpoints[1], a)
    data, buffer: [60_000]u8
    accepted, _ := stream_write(w.endpoints[1], s, data[:])
    endpoint_disconnect(w.endpoints[1], a)
    got := 0
    outcome: Event
    for step in 0..<40_000 {
        world_step(&w)
        if event, found := event_find(w.endpoints[1], .Disconnected); found { outcome = event }
        if step%500 == 499 {
            n, _, _ := stream_read(w.endpoints[0], {b, s.id}, buffer[:1000])
            got += n
        }
    }
    testing.expectf(t, accepted > 32 << 10 && got == accepted && outcome.reason == .Closed, "%d of %d, %v", got, accepted, outcome.reason)
}

// A program that sleeps until an update is due sleeps while nothing answers, while a connection gives
// up, and while one that ended waits to answer.
@(test)
waiting_costs_few_updates :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 2, without_growth({timeout = 6, stream_bytes = 16 << 10}))
    defer world_destroy(&w)
    connections: [2]Connection
    connections[1], connections[0], _ = world_connect(t, &w)
    world_conditions(&w, {latency = 0.02})
    for _ in 0..<1000 { world_step(&w) }
    data: [16 << 10]u8
    streams: [2]Stream
    for e, i in w.endpoints { streams[i], _ = stream_open(e, connections[i]); stream_write(e, streams[i], data[:]) }
    for _ in 0..<1000 { world_step(&w) }
    // Nobody reads: this waits for credit, and the rest in flight.
    for e, i in w.endpoints { stream_write(e, streams[i], data[:]); message_send(e, connections[i], 0, {1}) }
    world_conditions(&w, {loss = 1})
    updates := 0
    for end := w.sim.now+4; w.sim.now < end; { updates += world_next(&w, 1) }
    testing.expectf(t, updates < 100, "%d updates in 4 s of silence", updates)
    world_conditions(&w, {latency = 0.02})
    endpoint_disconnect(w.endpoints[1], connections[1])
    updates = 0
    outcomes := 0
    for end := w.sim.now+20; w.sim.now < end; {
        updates += world_next(&w, 1)
        for e in w.endpoints { if _, found := event_find(e, .Disconnected); found { outcomes += 1 } }
    }
    testing.expect_value(t, outcomes, 2)
    testing.expectf(t, updates < 200, "%d updates to give up", updates)
}

// Connections that ended keep a slot for a moment, to answer who did not hear it. New ones come first.
@(test)
ended_connections_leave_their_slots_to_new_ones :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 2, {max_connections = 2})
    defer world_destroy(&w)
    for round in 0..<20 {
        a, _, ok := world_connect(t, &w)
        if !ok { return }
        if round%2 == 0 { endpoint_abort(w.endpoints[1], a) } else { endpoint_disconnect(w.endpoints[1], a) }
        for _ in 0..<5 { world_step(&w) }
    }
}
