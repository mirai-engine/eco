package transport

import "core:math/rand"
import "core:testing"

// What byte i of stream id is.
@(private)
pattern :: proc(id: u32, i: int) -> u8 { return u8(i*7+int(id)*31+i/251) }

@(private)
Transfer :: struct { size, sent, got: int, finished, ended: bool }

// Hundreds of streams, more than may be open at once, go both ways over a link that loses, doubles
// and reorders. Each carries its bytes both ways, in order and once, closes one direction before
// the other, and leaves nothing behind.
@(test)
many_streams_arrive_whole_over_a_bad_link :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 2, {max_streams = 16, stream_bytes = 32 << 10})
    defer world_destroy(&w)
    connections: [2]Connection
    connections[1], connections[0], _ = world_connect(t, &w)
    world_conditions(&w, {latency = 0.01, jitter = 0.004, loss = 0.05, duplicate = 0.05, reorder = 0.05, reorder_delay = 0.02})
    EACH :: 150
    transfers: [2]map[Stream]Transfer // by the end that sends
    defer for m in transfers { delete(m) }
    opened, ended: [2]int
    buffer: [8 << 10]u8
    for w.sim.now < 120 && ended != {2*EACH, 2*EACH} {
        for e, side in w.endpoints {
            for opened[side] < EACH {
                s, err := stream_open(e, connections[side])
                if err == .Full { break }
                testing.expect_value(t, err, Error.None)
                transfers[side][s] = {size = rand.int_max(60_000)}
                opened[side] += 1
            }
            for s, &transfer in transfers[side] {
                for !transfer.finished {
                    count := min(len(buffer), transfer.size-transfer.sent)
                    for i in 0..<count { buffer[i] = pattern(s.id, transfer.sent+i) }
                    n, err := stream_write(e, s, buffer[:count])
                    testing.expect_value(t, err, Error.None)
                    transfer.sent += n
                    if transfer.sent == transfer.size { stream_finish(e, s); transfer.finished = true }
                    if n < count { break }
                }
            }
        }
        world_step(&w)
        for e, side in w.endpoints {
            for event in e.events {
                #partial switch event.kind {
                case .Disconnected, .Reset: testing.fail_now(t, "the connection holds")
                case .Opened: transfers[side][event.stream] = {size = rand.int_max(60_000)}
                case .Stream:
                    transfer := &transfers[side][event.stream]
                    for !transfer.ended {
                        n, end, err := stream_read(e, event.stream, buffer[:])
                        testing.expect_value(t, err, Error.None)
                        for b, i in buffer[:n] {
                            if b != pattern(event.stream.id, transfer.got+i) { testing.fail_now(t, "every byte in its place") }
                        }
                        transfer.got += n
                        if end { transfer.ended = true; ended[side] += 1 }
                        if n == 0 { break }
                    }
                }
            }
        }
    }
    testing.expect_value(t, ended, [2]int{2*EACH, 2*EACH})
    for s, transfer in transfers[0] {
        other := transfers[1][{connections[1], s.id}]
        testing.expect(t, transfer.got == other.size && other.got == transfer.size, "each end reads what the other wrote")
    }
    for _ in 0..<2000 { world_step(&w) }
    for e, side in w.endpoints {
        testing.expect_value(t, len(peer_from(e, connections[side]).streams), 0)
        testing.expect_value(t, len(peer_from(e, connections[side]).ready), 0)
    }
}

// A reader that stops holds back its own stream, which keeps no more than its window. Another
// stream of the connection and another connection go on. Reading again wakes the sender.
@(test)
a_slow_reader_holds_back_only_its_stream :: proc(t: ^testing.T) {
    w: World
    WINDOW :: 64 << 10
    world_init(&w, 3, without_growth({stream_bytes = WINDOW}))
    defer world_destroy(&w)
    world_conditions(&w, {latency = 0.005})
    server := w.endpoints[0]
    a, _, _ := world_connect(t, &w, 1)
    b, _, _ := world_connect(t, &w, 2)
    slow, _ := stream_open(w.endpoints[1], a)
    fast, _ := stream_open(w.endpoints[1], a)
    other, _ := stream_open(w.endpoints[2], b)
    data: [WINDOW]u8
    written, got: [3]int
    slow_at_server: Stream
    for step in 0..<3000 {
        for s, i in ([3]Stream{slow, fast, other}) {
            for {
                n, _ := stream_write(w.endpoints[2 if i == 2 else 1], s, data[:])
                written[i] += n
                if n == 0 { break }
            }
        }
        world_step(&w)
        for event in server.events {
            if event.kind == .Opened && slow_at_server == {} && server.slots[u32(event.connection)].peer.key == w.keys[1].public {
                slow_at_server = event.stream
            }
            if event.kind != .Stream || event.stream == slow_at_server && step < 2000 { continue }
            i := 0 if event.stream == slow_at_server else 1 if event.connection == slow_at_server.connection else 2
            for { n, _ := stream_read(server, event.stream, data[:]) or_break; if n == 0 { break }; got[i] += n }
        }
        if step == 1999 {
            testing.expect_value(t, got[0], 0)
            testing.expect(t, written[0] <= 2*WINDOW, "the sender holds a window and the receiver another")
            testing.expect(t, got[1] > 40*WINDOW && got[2] > 40*WINDOW, "the others go on")
            // It reads what waits: nothing else tells the sender.
            for { n, _ := stream_read(server, slow_at_server, data[:]) or_break; if n == 0 { break }; got[0] += n }
        }
    }
    testing.expect(t, got[0] > 10*WINDOW, "the slow stream goes on once it is read")
}

// A write that did not fit is told when there is room, and only then.
@(test)
a_writer_is_told_when_there_is_room :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 2, without_growth({stream_bytes = 16 << 10}))
    defer world_destroy(&w)
    world_conditions(&w, {latency = 0.01})
    c, _, _ := world_connect(t, &w)
    e := w.endpoints[1]
    s, _ := stream_open(e, c)
    data: [20 << 10]u8
    n, _ := stream_write(e, s, data[:1000])
    testing.expect_value(t, n, 1000)
    for _ in 0..<100 { world_step(&w); testing.expect(t, len(e.events) == 0, "it all fit") }
    n, _ = stream_write(e, s, data[:])
    testing.expect_value(t, n, (16 << 10-MESSAGE_HEAD)/(PIECE+MESSAGE_HEAD)*PIECE)
    n, _ = stream_write(e, s, data[:])
    testing.expect_value(t, n, 0)
    event, found := world_wait(&w, 1, .Stream)
    testing.expect(t, found && event.stream == s, "there is room")
    n, _ = stream_write(e, s, data[:])
    testing.expect(t, n >= 4 << 10/(PIECE+MESSAGE_HEAD)*PIECE, "for a quarter at least")
}

@(test)
a_reset_ends_both_directions_at_both_ends :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 2, {max_streams = 2})
    defer world_destroy(&w)
    world_conditions(&w, {latency = 0.01, loss = 0.3})
    a, b, _ := world_connect(t, &w)
    data: [100_000]u8
    buffer: [1000]u8
    // Far more than may be open at once: each is given back.
    for round in 0..<20 {
        s, err := stream_open(w.endpoints[1], a)
        for err == .Full { world_step(&w); s, err = stream_open(w.endpoints[1], a) }
        stream_write(w.endpoints[1], s, data[:])
        _, found := world_wait(&w, 0, .Stream)
        testing.expect(t, found)
        there := Stream{b, s.id}
        resetter, other, mine, theirs := w.endpoints[1], 0, s, there
        if round%2 == 0 { resetter, other, mine, theirs = w.endpoints[0], 1, there, s }
        testing.expect_value(t, stream_reset(resetter, mine, u32(round)+70), Error.None)
        _, _, err = stream_read(resetter, mine, buffer[:])
        testing.expect_value(t, err, Error.Gone)
        event: Event
        event, found = world_wait(&w, other, .Reset)
        testing.expect(t, found && event.stream == theirs && event.code == u32(round)+70, "the other end hears why")
        _, err = stream_write(w.endpoints[other], theirs, data[:])
        testing.expect_value(t, err, Error.Gone)
    }
    for _ in 0..<3000 { world_step(&w) }
    testing.expect_value(t, len(peer_from(w.endpoints[0], b).streams), 0)
    testing.expect_value(t, len(peer_from(w.endpoints[1], a).streams), 0)
}

@(test)
messages_on_a_stream_keep_their_bounds_and_its_end :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 2, {stream_bytes = 8 << 10})
    defer world_destroy(&w)
    world_conditions(&w, {latency = 0.01, loss = 0.1})
    a, _, _ := world_connect(t, &w)
    e := w.endpoints[1]
    s, _ := stream_open(e, a)
    data: [8 << 10]u8
    testing.expect_value(t, stream_send_message(e, s, data[:]), Error.Too_Large)
    sizes := []int{0, 1, 1200, 5000, 0, 8 << 10-2*MESSAGE_HEAD, 3}
    sent, got := 0, 0
    ended := false
    buffer: [8 << 10]u8
    for w.sim.now < 60 && !ended {
        for sent < len(sizes) {
            for &b, i in data[:sizes[sent]] { b = pattern(u32(sent), i) }
            if stream_send_message(e, s, data[:sizes[sent]]) == .Full { break }
            sent += 1
            if sent == len(sizes) { stream_finish(e, s) }
        }
        world_step(&w)
        for event in w.endpoints[0].events {
            if event.kind != .Stream { continue }
            for {
                message, ok, end, err := stream_read_message(w.endpoints[0], event.stream, buffer[:])
                testing.expect_value(t, err, Error.None)
                ended ||= end
                if !ok { break }
                testing.expect_value(t, len(message), sizes[got])
                for b, i in message { if b != pattern(u32(got), i) { testing.fail_now(t, "the bytes of the message") } }
                got += 1
            }
        }
    }
    testing.expect(t, ended && got == len(sizes), "all of them, then the end")
}

// A message of any size follows one of any other on a stream that has carried nothing else: the reader
// never waits for bytes that the writer has no credit for.
@(test)
a_message_never_waits_for_credit :: proc(t: ^testing.T) {
    WINDOW :: 4096
    w: World
    world_init(&w, 2, {stream_bytes = WINDOW, max_streams = 4})
    defer world_destroy(&w)
    a, b, _ := world_connect(t, &w)
    // Around nothing, a quarter of the window and all of it.
    MOST :: WINDOW-2*MESSAGE_HEAD
    sizes := [?]int{0, 1, WINDOW/4-MESSAGE_HEAD, WINDOW/4-MESSAGE_HEAD+1, WINDOW/2, MOST-1, MOST}
    data, buffer: [WINDOW]u8
    for first in sizes {
        for second in sizes {
            s, err := stream_open(w.endpoints[1], a)
            testing.expect_value(t, err, Error.None)
            for size in ([2]int{first, second}) {
                for &byte, i in data[:size] { byte = pattern(u32(size), i) }
                testing.expect_value(t, stream_send_message(w.endpoints[1], s, data[:size]), Error.None)
                read := false
                for start := w.sim.now; !read && w.sim.now-start < 1; {
                    world_step(&w)
                    if len(peer_from(w.endpoints[0], b).streams) == 0 { continue }
                    message, ok, _, _ := stream_read_message(w.endpoints[0], {b, s.id}, buffer[:])
                    read = ok
                    if ok { testing.expect(t, string(message) == string(data[:size])) }
                }
                if !read { testing.fail_now(t, "it waits for ever") }
                for _ in 0..<40 { world_step(&w) } // all is acknowledged, and nothing else is due
            }
            stream_finish(w.endpoints[1], s)
            stream_finish(w.endpoints[0], {b, s.id})
            for _ in 0..<3 { world_step(&w) }
            _, _, _, _ = stream_read_message(w.endpoints[0], {b, s.id}, buffer[:])
            _, _, _, _ = stream_read_message(w.endpoints[1], s, buffer[:])
            for _ in 0..<40 { world_step(&w) }
        }
    }
}

// Frames an authentic peer sends against the rules end its connection and nothing else.
@(test)
frames_against_the_rules_end_the_connection :: proc(t: ^testing.T) {
    Case :: struct { name: string, write: proc(w: ^Writer) }
    chunk :: proc(w: ^Writer, id, start: u64, size, from, count: int, frame := Frame.Chunk) {
        put_u8(w, u8(frame))
        for value in ([]u64{id, start, u64(size), u64(from), u64(count)}) { put_number(w, value) }
        w.used += count
    }
    // The other end may start a message up to place 4032, and send up to there.
    for c in ([]Case{
        {"a chunk past the window", proc(w: ^Writer) { chunk(w, 0, 0, 4000, 3960, 9) }},
        {"a message that starts past the window", proc(w: ^Writer) { chunk(w, 0, 4033, 0, 0, 0) }},
        {"a place that wraps", proc(w: ^Writer) { chunk(w, 0, max(u64)>>1-3, 9, 0, 9) }},
        {"a chunk past its message", proc(w: ^Writer) { chunk(w, 0, 0, 9, 3, 7) }},
        {"a message of two sizes", proc(w: ^Writer) { chunk(w, 0, 0, 90, 0, 7); chunk(w, 0, 0, 91, 7, 7) }},
        {"a stream past the limit", proc(w: ^Writer) { chunk(w, 8, 0, 1, 0, 1) }},
        {"a stream this end would open", proc(w: ^Writer) { chunk(w, 1, 0, 1, 0, 1) }},
        {"an end before what came", proc(w: ^Writer) { chunk(w, 0, 73, 9, 0, 9); chunk(w, 0, 0, 9, 0, 9, .Last) }},
        {"two ends", proc(w: ^Writer) { chunk(w, 0, 0, 9, 0, 9, .Last); chunk(w, 0, 73, 0, 0, 0, .End) }},
        {"a message past the end", proc(w: ^Writer) { chunk(w, 0, 0, 9, 0, 9, .Last); chunk(w, 0, 73, 9, 0, 9) }},
        {"an end with bytes", proc(w: ^Writer) { chunk(w, 0, 0, 1, 0, 1, .End) }},
        {"a frame that is not one", proc(w: ^Writer) { put_u8(w, 200) }},
        {"a chunk cut short", proc(w: ^Writer) { put_u8(w, u8(Frame.Chunk)); put_number(w, 0) }},
        {"a number that does not end", proc(w: ^Writer) { put_u8(w, u8(Frame.Streams)); for _ in 0..<12 { put_u8(w, 0x80) } }},
    }) {
        w: World
        world_init(&w, 2, {max_streams = 4, stream_bytes = 4096})
        defer world_destroy(&w)
        a, _, _ := world_connect(t, &w)
        p := peer_from(w.endpoints[1], a)
        datagram := datagram_begin(p)
        c.write(&datagram)
        datagram_send(p, &datagram, true)
        event, found := world_wait(&w, 0, .Disconnected, 0.1)
        testing.expectf(t, found && event.reason == .Protocol_Error, "%s ends it", c.name)
    }
}

@(test)
ranges_join_what_touches :: proc(t: ^testing.T) {
    ranges: Ranges
    defer delete(ranges)
    model: [200]bool
    for _ in 0..<2000 {
        from := rand.int_max(190)
        to := from+1+rand.int_max(10)
        if rand.int_max(100) == 0 { clear(&ranges); model = {} }
        ranges_add(&ranges, u64(from), u64(to))
        for &b in model[from:to] { b = true }
        at := 0
        for r in ranges {
            for ; at < int(r.from); at += 1 { if model[at] { testing.fail_now(t, "nothing is lost") } }
            for ; at < int(r.to); at += 1 { if !model[at] { testing.fail_now(t, "nothing is added") } }
            if at < len(model) && model[at] { testing.fail_now(t, "neighbors are joined") }
        }
        for ; at < len(model); at += 1 { if model[at] { testing.fail_now(t, "nothing is lost") } }
    }
}

// Bytes that were taken as lost and only late have arrived once their acknowledgement comes, whatever
// happens to those sent in their place, and do not go again.
@(test)
a_late_acknowledgement_counts :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 2)
    defer world_destroy(&w)
    a, _, _ := world_connect(t, &w)
    for _ in 0..<100 { world_step(&w) }
    client := w.endpoints[1]
    Held :: struct { address: Address, bytes: [PACKET_BYTES]u8, size: int }
    held: Held
    // The first large datagram waits here, and those after it are lost.
    tap := Tap{inner = client.desc.transport, data = &held, sends = proc(data: rawptr, d: ^Datagram) -> bool {
        held := (^Held)(data)
        if len(d.bytes) < 800 { return true }
        if held.size == 0 { held.address, held.size = d.address, copy(held.bytes[:], d.bytes) }
        return false
    }}
    client.desc.transport = tap_transport(&tap)
    s, _ := stream_open(client, a)
    data: [900]u8
    stream_write(client, s, data[:])
    p := peer_from(client, a)
    for _ in 0..<500 { world_step(&w) }
    testing.expect(t, held.size > 0 && p.stats.bytes_resent > 0 && !peer_drained(p))
    tap.inner.send(tap.inner.data, []Datagram{{address = held.address, bytes = held.bytes[:held.size]}})
    for _ in 0..<5 { world_step(&w) }
    testing.expect(t, peer_drained(p))
    resent := p.stats.bytes_resent
    for _ in 0..<1000 { world_step(&w) }
    testing.expect_value(t, p.stats.bytes_resent, resent)
    // The same with bytes before them that are still missing.
    stream_write(client, s, data[:])
    state := p.streams[s.id]
    second := Record{kind = .Chunk, stream = s.id, offset = 900+500+3*MESSAGE_HEAD, size = 400+MESSAGE_HEAD}
    stream_resolve(client, p, second, true)
    stream_resolve(client, p, second, false)
    testing.expect(t, len(state.resend) == 0 && len(state.acked) == 1)
}

@(test)
ranges_add_and_remove :: proc(t: ^testing.T) {
    ranges: Ranges
    defer delete(ranges)
    model: [64]bool
    for _ in 0..<20_000 {
        from := rand.int_max(64)
        to := from+1+rand.int_max(64-from)
        adds := rand.int_max(2) == 0
        if adds { ranges_add(&ranges, u64(from), u64(to)) } else { ranges_remove(&ranges, u64(from), u64(to)) }
        for &there in model[from:to] { there = adds }
        for there, i in model {
            inside := 0
            for r in ranges { if u64(i) >= r.from && u64(i) < r.to { inside += 1 } }
            if !testing.expect_value(t, inside, int(there)) { return }
        }
        for r, i in ranges { if !testing.expect(t, r.from < r.to && (i == 0 || ranges[i-1].to < r.from)) { return } }
    }
}

// A message that does not fit in the window is announced, and the other end makes room for all of it before more than
// the window goes. One for which there is no room ends its stream, and says why.
@(test)
a_message_larger_than_the_window_asks_for_room :: proc(t: ^testing.T) {
    for large in ([2]bool{true, false}) {
        w: World
        world_init(&w, 2)
        defer world_destroy(&w)
        endpoint_destroy(w.endpoints[0])
        small := Endpoint_Desc{stream_bytes = 8 << 10}
        world_endpoint(&w, 0, small if large else without_growth(small))
        a, _, _ := world_connect(t, &w)
        client, server := w.endpoints[1], w.endpoints[0]
        s, _ := stream_open(client, a)
        data, buffer: [32 << 10]u8
        for &b, i in data { b = pattern(0, i) }
        SIZE :: 30_000
        testing.expect_value(t, stream_send_message(client, s, data[:100]), Error.None)
        testing.expect_value(t, stream_send_message(client, s, data[:SIZE], true), Error.None)
        got, ended, reset := 0, false, false
        for _ in 0..<2000 {
            world_step(&w)
            for event in server.events {
                if event.kind != .Stream { continue }
                for {
                    message, ok, end, _ := stream_read_message(server, event.stream, buffer[:])
                    ended ||= end
                    if !ok { break }
                    testing.expect(t, string(message) == string(data[:100 if got == 0 else SIZE]))
                    got += 1
                }
            }
            if event, found := event_find(client, .Reset); found { reset = true; testing.expect_value(t, event.code, CUT_TOO_LARGE) }
        }
        testing.expect(t, ended == large && reset != large && got == (2 if large else 1))
    }
}
