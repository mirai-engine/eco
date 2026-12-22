package transport

import "core:fmt"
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
    testing.expectf(t, delays_mean(r.reliable) < 0.030, "%s: a message on a stream takes %.1f ms beyond the path", load.name, delays_mean(r.reliable)*1e3)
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
load_100_mbit_240_ms_loss :: proc(t: ^testing.T) { load_check(t, {"100 Mbit/s 240 ms 2% loss", 100, 0.24, 0.02, 0, 0, 16}, 0.6) }
