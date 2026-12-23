package transport

import "core:fmt"
import "core:math"
import "core:testing"

@(private)
Load :: struct {
    name: string,
    mbit, rtt, loss, jitter, queue: f64,
    seconds: f64,
}

// Seconds a message took beyond the latency of the path.
@(private)
Delays :: struct { count: int, sum, worst: f64 }

@(private)
delays_add :: proc(d: ^Delays, delay: f64) {
    d.count += 1
    d.sum += delay
    d.worst = max(d.worst, delay)
}

@(private)
delays_mean :: proc(d: Delays) -> f64 { return d.sum/f64(max(d.count, 1)) }

@(private)
Load_Result :: struct {
    share, settled: f64, // of the link that the bulk stream took: in all, and after the first two seconds
    start, later: Delays, // of the messages sent in the first two seconds, and after
    reliable: Delays, // the same message on a stream of its own, all along
    dropped: f64, // share of the datagrams that found the queue of the link full
}

@(private) START_SECONDS :: 2.0

// One stream sends without pause over a link while a small message goes every 16 ms on the same
// connection, both loose and on a stream of its own.
@(private)
load_run :: proc(t: ^testing.T, load: Load) -> (result: Load_Result) {
    w: World
    world_init(&w, 2, seed = 5)
    defer world_destroy(&w)
    bandwidth := load.mbit*1e6/8
    world_conditions(&w, {latency = load.rtt/2, loss = f32(load.loss), jitter = load.jitter, bandwidth = bandwidth, queue = load.queue})
    sender, receiver := w.endpoints[1], w.endpoints[0]
    c, _, _ := world_connect(t, &w)
    // No counter is skipped, as that is random and would change which datagrams the network loses.
    for e in w.endpoints { e.slots[0].peer.skip = max(u64) }
    bulk, _ := stream_open(sender, c)
    small, _ := stream_open(sender, c)
    chunk := make([]u8, 256 << 10)
    defer delete(chunk)
    begun, next := w.sim.now, w.sim.now
    received, received_start := 0, 0
    for w.sim.now-begun < load.seconds {
        for { if n, _ := stream_write(sender, bulk, chunk); n < len(chunk) { break } }
        if w.sim.now >= next {
            next += 0.016
            stamp := w.sim.now
            bytes := ([^]u8)(&stamp)[:8]
            message_send(sender, c, 0, bytes)
            stream_send_message(sender, small, bytes)
        }
        world_step(&w)
        for event in sender.events { testing.expect(t, event.kind != .Disconnected, "the connection holds") }
        for event in receiver.events {
            stamp: f64
            bytes := ([^]u8)(&stamp)[:8]
            #partial switch event.kind {
            case .Disconnected: testing.expect(t, false, "the connection holds"); return
            case .Message:
                copy(bytes, event.data)
                delays_add(&result.start if stamp-begun < START_SECONDS else &result.later, w.sim.now-stamp-load.rtt/2)
            case .Stream:
                if event.stream.id == small.id {
                    for {
                        _, ok, _ := stream_read_message(receiver, event.stream, bytes) or_break
                        if !ok { break }
                        delays_add(&result.reliable, w.sim.now-stamp-load.rtt/2)
                    }
                    continue
                }
                for {
                    n, _ := stream_read(receiver, event.stream, chunk) or_break
                    if n == 0 { break }
                    received += n
                    if w.sim.now-begun < START_SECONDS { received_start += n }
                }
            }
        }
    }
    link := w.sim.endpoints[1].line.stats
    result.share = f64(received)/(bandwidth*load.seconds)
    result.settled = f64(received-received_start)/(bandwidth*(load.seconds-START_SECONDS))
    result.dropped = f64(link.dropped)/f64(link.sent)
    fmt.printfln("%-28s bulk %3.0f%% of the link (%3.0f%% settled), message +%.1f ms mean +%.0f worst at the start, +%.1f mean +%.0f worst later; on a stream +%.1f mean +%.0f worst; queue full for %.2f%%",
        load.name, result.share*100, result.settled*100, delays_mean(result.start)*1e3, result.start.worst*1e3,
        delays_mean(result.later)*1e3, result.later.worst*1e3, delays_mean(result.reliable)*1e3, result.reliable.worst*1e3, result.dropped*100)
    return
}

// A small message stays near the latency of the path while a bulk stream on the same connection takes
// most of the link: at the start, on a slow link and with losses.
@(private)
load_check :: proc(t: ^testing.T, load: Load, share: f64) {
    r := load_run(t, load)
    testing.expectf(t, r.share >= share, "%s: the stream takes %.0f%% of the link", load.name, r.share*100)
    for delays in ([2]Delays{r.start, r.later}) {
        testing.expectf(t, delays.count > 50, "%s: the messages arrive", load.name)
        testing.expectf(t, delays_mean(delays) < 0.030, "%s: a message takes %.1f ms beyond the path", load.name, delays_mean(delays)*1e3)
        testing.expectf(t, delays.worst < 0.100, "%s: the worst message takes %.0f ms beyond the path", load.name, delays.worst*1e3)
    }
    // In order, one lost holds back those behind it for a round trip: that has no bound of 30 ms.
    if load.loss == 0 {
        testing.expectf(t, delays_mean(r.reliable) < 0.030, "%s: a message on a stream takes %.1f ms beyond the path", load.name, delays_mean(r.reliable)*1e3)
    }
}

@(test)
load_100_mbit_40_ms :: proc(t: ^testing.T) { load_check(t, {"100 Mbit/s 40 ms", 100, 0.04, 0, 0, 0, 10}, 0.7) }
@(test)
load_100_mbit_120_ms_loss :: proc(t: ^testing.T) { load_check(t, {"100 Mbit/s 120 ms 2% loss", 100, 0.12, 0.02, 0, 0, 12}, 0.6) }
@(test)
load_20_mbit_40_ms :: proc(t: ^testing.T) { load_check(t, {"20 Mbit/s 40 ms", 20, 0.04, 0, 0, 0, 15}, 0.7) }
@(test)
load_100_mbit_80_ms :: proc(t: ^testing.T) { load_check(t, {"100 Mbit/s 80 ms", 100, 0.08, 0, 0, 0, 10}, 0.7) }
@(test)
load_100_mbit_240_ms_loss :: proc(t: ^testing.T) { load_check(t, {"100 Mbit/s 240 ms 2% loss", 100, 0.24, 0.02, 0, 0, 16}, 0.5) }

// Bulk streams over links that change, with nothing else on them.
@(private)
Bulk :: struct {
    w: World,
    streams: [2]Stream, // endpoint 0 to endpoints 1 and 2
    received: [2]int,
    chunk: []u8,
}

@(private)
bulk_init :: proc(t: ^testing.T, b: ^Bulk, receivers: int, conditions: Link_Conditions) {
    world_init(&b.w, 1+receivers, seed = 9)
    world_conditions(&b.w, conditions)
    b.chunk = make([]u8, 256 << 10)
    for i in 0..<receivers {
        c, _, _ := world_connect(t, &b.w, 0, i+1)
        b.streams[i], _ = stream_open(b.w.endpoints[0], c)
    }
}

@(private)
bulk_destroy :: proc(b: ^Bulk) {
    delete(b.chunk)
    world_destroy(&b.w)
}

// Bytes per second each receiver got.
@(private)
bulk_run :: proc(t: ^testing.T, b: ^Bulk, seconds: f64) -> (rates: [2]f64) {
    b.received = {}
    for end := b.w.sim.now+seconds; b.w.sim.now < end; {
        for s in b.streams {
            if s == {} { continue }
            for { if n, _ := stream_write(b.w.endpoints[0], s, b.chunk); n < len(b.chunk) { break } }
        }
        world_step(&b.w)
        for event in b.w.endpoints[0].events { testing.expect(t, event.kind != .Disconnected, "the connection holds") }
        for e, i in b.w.endpoints[1:] {
            for event in e.events {
                if event.kind != .Stream { continue }
                for { n, _ := stream_read(e, event.stream, b.chunk) or_break; if n == 0 { break }; b.received[i] += n }
            }
        }
    }
    for got, i in b.received { rates[i] = f64(got)/seconds }
    return
}

@(test)
the_rate_follows_a_link_that_narrows_and_widens :: proc(t: ^testing.T) {
    b: Bulk
    bulk_init(t, &b, 1, {latency = 0.02, bandwidth = 120 << 10})
    defer bulk_destroy(&b)
    for bandwidth in ([]f64{120 << 10, 24 << 10, 120 << 10}) {
        world_conditions(&b.w, {latency = 0.02, bandwidth = bandwidth})
        bulk_run(t, &b, 6)
        before := b.w.sim.endpoints[0].line.stats
        rate := bulk_run(t, &b, 6)[0]
        after := b.w.sim.endpoints[0].line.stats
        dropped := f64(after.dropped-before.dropped)/f64(after.sent-before.sent)
        fmt.printfln("link of %.0f KiB/s: %.0f%% of it, %.1f%% dropped", bandwidth/1024, rate/bandwidth*100, dropped*100)
        testing.expectf(t, rate > 0.75*bandwidth, "%.0f B/s over a link of %.0f", rate, bandwidth)
        testing.expectf(t, dropped < 0.05, "%.1f%% of the datagrams dropped", dropped*100)
    }
}

// Two connections that start 50 ms apart share the link from their second second on, and still do
// later. The queue of the link holds one round trip.
@(test)
two_connections_share_a_link :: proc(t: ^testing.T) {
    LINK :: 12.5e6
    worst := 1.0
    for round in 0..<6 {
        b: Bulk
        bulk_init(t, &b, 2, {latency = 0.02, bandwidth = LINK, queue = 0.04})
        defer bulk_destroy(&b)
        second := b.streams[1]
        b.streams[1] = {}
        bulk_run(t, &b, 0.05)
        b.streams[1] = second
        bulk_run(t, &b, 1)
        rates := bulk_run(t, &b, 5)
        share := min(rates[0], rates[1])/(rates[0]+rates[1])*2
        worst = min(worst, share)
        testing.expectf(t, share > 0.5, "the slowest gets %.0f%% of the mean", share*100)
        testing.expect(t, rates[0]+rates[1] > 0.8*LINK, "together they take the link")
        if round == 0 {
            bulk_run(t, &b, 10)
            rates = bulk_run(t, &b, 10)
            testing.expect(t, min(rates[0], rates[1]) > 0.3*LINK, "it lasts")
        }
    }
    fmt.printfln("two connections on one link: the slowest got %.0f%% of the mean in the worst of 6 runs", worst*100)
}

@(test)
a_bulk_stream_keeps_its_rate_on_paths_that_reorder_or_hold_little :: proc(t: ^testing.T) {
    LINK :: 12.5e6
    for path in ([]struct {name: string, c: Link_Conditions, dropped: f64}{
        {"5 ms of jitter", {latency = 0.02, bandwidth = LINK, jitter = 0.005}, 0.01},
        {"5% held back 10 ms", {latency = 0.02, bandwidth = LINK, reorder = 0.05, reorder_delay = 0.01}, 0.01},
        {"a queue of 10 ms", {latency = 0.02, bandwidth = LINK, queue = 0.01}, 0.06},
    }) {
        b: Bulk
        bulk_init(t, &b, 1, path.c)
        defer bulk_destroy(&b)
        rate := bulk_run(t, &b, 8)[0]
        stats, _ := connection_stats(b.w.endpoints[0], b.streams[0].connection)
        again := f64(stats.bytes_resent)/f64(stats.bytes_sent)
        fmt.printfln("%s: %.0f%% of the link, %.1f%% sent again", path.name, rate/LINK*100, again*100)
        testing.expectf(t, rate > 0.7*LINK, "%s: %.0f%% of the link", path.name, rate/LINK*100)
        testing.expectf(t, again < path.dropped, "%s: %.1f%% sent again", path.name, again*100)
    }
}

// Ten seconds without a path and then many times three, at every moment of the rate's cycle: the stream
// is back at once each time, at its rate.
@(test)
a_bulk_stream_resumes_after_an_outage :: proc(t: ^testing.T) {
    b: Bulk
    LINK :: 2.5e6
    path := Link_Conditions{latency = 0.02, bandwidth = LINK}
    bulk_init(t, &b, 1, path)
    defer bulk_destroy(&b)
    slowest, least := 0.0, 1.0
    for round in 0..<40 {
        bulk_run(t, &b, 2+f64(round%8)*0.13)
        world_conditions(&b.w, {latency = 0.02, loss = 1})
        bulk_run(t, &b, 10 if round < 4 else 3)
        world_conditions(&b.w, path)
        back := 0.0
        for back < 5 && b.received[0] == 0 || back == 0 { back += 0.05; bulk_run(t, &b, 0.05) }
        rate := bulk_run(t, &b, 2)[0]
        slowest, least = max(slowest, back), min(least, rate/LINK)
        testing.expectf(t, back < 1.5, "%.2f s", back)
        testing.expectf(t, rate > 0.7*LINK, "%.0f%% of the link", rate/LINK*100)
    }
    fmt.printfln("40 outages: back within %.2f s, then at least %.0f%% of the link", slowest, least*100)
}

// Four streams of one connection.
@(test)
streams_share_a_connection_evenly :: proc(t: ^testing.T) {
    w: World
    LINK :: 12.5e6
    world_init(&w, 2)
    defer world_destroy(&w)
    world_conditions(&w, {latency = 0.02, bandwidth = LINK})
    a, _, _ := world_connect(t, &w)
    streams: [4]Stream
    got: [4]int
    data := make([]u8, 256 << 10)
    defer delete(data)
    for &s in streams { s, _ = stream_open(w.endpoints[1], a) }
    for start := w.sim.now; w.sim.now-start < 6; {
        for s in streams { for { if n, _ := stream_write(w.endpoints[1], s, data); n < len(data) { break } } }
        world_step(&w)
        for event in w.endpoints[0].events {
            if event.kind != .Stream { continue }
            for { n, _ := stream_read(w.endpoints[0], event.stream, data) or_break; if n == 0 { break }; got[event.stream.id/2] += n }
        }
    }
    total := got[0]+got[1]+got[2]+got[3]
    for n in got { testing.expectf(t, n > total*9/40, "%v", got) }
    testing.expect(t, f64(total) > 0.7*LINK*6)
}

// A keystroke does not wait for the turns of twelve bulk streams, 5 ms each on this link.
@(test)
a_small_write_goes_before_the_bulk_streams :: proc(t: ^testing.T) {
    w: World
    LINK :: 250e3
    world_init(&w, 2)
    defer world_destroy(&w)
    world_conditions(&w, {latency = 0.02, bandwidth = LINK})
    a, _, _ := world_connect(t, &w)
    e := w.endpoints[1]
    streams: [12]Stream
    for &s in streams { s, _ = stream_open(e, a) }
    keys, _ := stream_open(e, a)
    data: [32 << 10]u8
    delays: Delays
    next := w.sim.now+3
    for end := w.sim.now+13; w.sim.now < end; {
        for s in streams { stream_write(e, s, data[:]) }
        if w.sim.now >= next {
            next += 0.1
            stamp := w.sim.now
            stream_send_message(e, keys, ([^]u8)(&stamp)[:8])
        }
        world_step(&w)
        for event in w.endpoints[0].events {
            if event.kind != .Stream { continue }
            if event.stream.id != keys.id {
                for { n, _ := stream_read(w.endpoints[0], event.stream, data[:]) or_break; if n == 0 { break } }
                continue
            }
            stamp: f64
            for {
                _, ok, _ := stream_read_message(w.endpoints[0], event.stream, ([^]u8)(&stamp)[:8]) or_break
                if !ok { break }
                delays_add(&delays, w.sim.now-stamp-0.02)
            }
        }
    }
    fmt.printfln("a keystroke beside 12 bulk streams at 2 Mbit/s: +%.1f ms mean, +%.0f worst", delays_mean(delays)*1e3, delays.worst*1e3)
    testing.expect(t, delays.count > 90)
    testing.expectf(t, delays_mean(delays) < 0.035, "%.1f ms", delays_mean(delays)*1e3)
}

// A CUBIC sender (RFC 9438) with nothing but its window: datagrams of a number each, which address 2
// echoes to address 3, over the link of endpoint 1.
@(private)
Cubic :: struct {
    next, acked, recover: int,
    seen: [1 << 14]bool, // of the last numbers
    in_flight, window, most, k: f64,
    epoch: f64,
    slow_start: bool,
    delivered: int,
}

@(private)
cubic_step :: proc(c: ^Cubic, sim: ^Sim_Network) {
    now := sim.now
    buffer: [PACKET_BYTES]u8
    one := [1]Datagram{{bytes = buffer[:]}}
    for sim_receive(&sim.endpoints[2], one[:]) == 1 {
        c.delivered += PACKET_BYTES
        echo := [1]Datagram{{address_memory(3), buffer[:8]}}
        sim_send(&sim.endpoints[2], echo[:])
        one[0].bytes = buffer[:]
    }
    for sim_receive(&sim.endpoints[3], one[:]) == 1 {
        number := int((^i64)(&buffer)^)
        one[0].bytes = buffer[:]
        c.seen[number%len(c.seen)] = true
        c.in_flight -= 1
        if c.slow_start { c.window += 1 }
        // In this simulator nothing overtakes: what an echo passed over is lost.
        for ; c.acked < number; c.acked += 1 {
            if c.seen[c.acked%len(c.seen)] { continue }
            c.in_flight -= 1
            if c.acked < c.recover { continue } // one cut for a round trip
            c.recover, c.slow_start = c.next, false
            c.most, c.window, c.epoch = c.window, c.window*0.7, now
            c.k = math.pow(c.most*0.3/0.4, 1.0/3)
        }
    }
    if !c.slow_start && c.epoch > 0 { c.window = max(c.window, 0.4*math.pow(now-c.epoch-c.k, 3)+c.most) }
    for c.in_flight < c.window {
        (^i64)(&buffer)^ = i64(c.next)
        c.seen[c.next%len(c.seen)] = false
        c.next += 1
        c.in_flight += 1
        datagram := [1]Datagram{{address_memory(2), buffer[:]}}
        sim_send(&sim.endpoints[1], datagram[:])
    }
}

// Beside CUBIC, which keeps the queue of the link full, whichever comes first: a minute later both have
// a fair part of it.
@(test)
a_link_is_shared_with_cubic :: proc(t: ^testing.T) {
    for link in ([]f64{2.5e6, 12.5e6}) {
        for cubic_first in ([2]bool{true, false}) {
            w: World
            world_init(&w, 2, spare = 2)
            defer world_destroy(&w)
            world_conditions(&w, {latency = 0.02})
            w.sim.endpoints[1].line.conditions = {latency = 0.02, bandwidth = link, queue = 0.04}
            a, _, _ := world_connect(t, &w)
            s, _ := stream_open(w.endpoints[1], a)
            data := make([]u8, 256 << 10)
            defer delete(data)
            cubic := new_clone(Cubic{window = 10, slow_start = true})
            defer free(cubic)
            got, before := 0, 0
            start := w.sim.now
            for w.sim.now-start < 70 {
                now := w.sim.now-start
                if cubic_first || now > 8 { cubic_step(cubic, &w.sim) }
                if !cubic_first || now > 8 { for { if n, _ := stream_write(w.endpoints[1], s, data); n < len(data) { break } } }
                if now < 50 { got, before = 0, cubic.delivered }
                world_step(&w)
                for event in w.endpoints[0].events {
                    if event.kind != .Stream { continue }
                    for { n, _ := stream_read(w.endpoints[0], event.stream, data) or_break; if n == 0 { break }; got += n }
                }
            }
            ours, theirs := f64(got), f64(cubic.delivered-before)
            share := ours/(ours+theirs)
            fmt.printfln("%.0f Mbit/s with CUBIC %s: %.0f%% is ours, the link %.0f%% used", link*8/1e6, "first" if cubic_first else "second", share*100, (ours+theirs)/link/20*100)
            testing.expectf(t, share > 0.4 && share < 0.8, "%.0f%% is ours", share*100)
            testing.expect(t, ours+theirs > 0.8*link*20)
        }
    }
}
