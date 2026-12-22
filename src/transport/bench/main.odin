// Measures the transport between two processes, over whatever path joins them:
//
//     bench serve PORT
//     bench send ADDRESS SECONDS
//
// The sender writes one stream without pause and a message with the time every 16 ms. The server
// prints what the stream carried and how long the messages took, so both run on one machine, with
// netem or the path emulator between them.
package bench

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:time"
import tp ".."

START :: 1.5 // seconds that count as the start

seconds :: proc() -> f64 { return f64(time.tick_now()._nsec)/1e9 }

admit :: proc(data: rawptr, peer: tp.Key, claim: []u8) -> bool { return true }

Delays :: struct { count: int, sum, worst: f64 }

add :: proc(d: ^Delays, delay: f64) { d^ = {d.count+1, d.sum+delay, max(d.worst, delay)} }

main :: proc() {
    udp: tp.Udp
    e: tp.Endpoint
    server := tp.key_pair_from({0 = 1})
    desc := tp.Endpoint_Desc{transport = tp.udp_transport(&udp), protocol = "bench 1", authorize = {nil, admit}}
    args := os.args
    if len(args) == 3 && args[1] == "serve" {
        port, _ := strconv.parse_int(args[2])
        desc.identity = server
        if !tp.udp_open_any(&udp, port) || !tp.endpoint_init(&e, desc) { os.exit(1) }
        serve(&udp, &e)
    } else if len(args) == 4 && args[1] == "send" {
        address, ok := tp.address_parse(args[2])
        length, _ := strconv.parse_f64(args[3])
        desc.identity = tp.key_pair()
        if !ok || !tp.udp_open_any(&udp, 0) || !tp.endpoint_init(&e, desc) { os.exit(1) }
        send(&udp, &e, server.public, address, length)
    } else {
        fmt.eprintln("usage: bench serve PORT | bench send ADDRESS SECONDS")
        os.exit(2)
    }
}

serve :: proc(udp: ^tp.Udp, e: ^tp.Endpoint) {
    buffer := make([]u8, 256 << 10)
    first, bytes := 0.0, [2]int{}
    delays: [2]Delays
    for {
        for event in tp.endpoint_update(e, seconds()) {
            now := seconds()
            #partial switch event.kind {
            case .Connected: first, bytes, delays = now, {}, {}
            case .Message:
                at := (^f64)(raw_data(event.data))^
                add(&delays[0 if now-first < START else 1], now-at)
            case .Stream:
                for {
                    n, _ := tp.stream_read(e, event.stream, buffer) or_break
                    if n == 0 { break }
                    bytes[0 if now-first < START else 1] += n
                }
            case .Disconnected:
                all := f64(bytes[0]+bytes[1])/(now-first)/1e6
                later := f64(bytes[1])/(now-first-START)/1e6
                fmt.printf("%.2f MB/s (%.2f after the start); message one way: start", all, later)
                for d, i in delays { fmt.printf(" %.1f ms mean %.0f worst%s", d.sum/f64(max(d.count, 1))*1e3, d.worst*1e3, ", then" if i == 0 else "\n") }
                os.exit(0)
            }
        }
        tp.udp_wait(udp, tp.endpoint_due(e))
    }
}

send :: proc(udp: ^tp.Udp, e: ^tp.Endpoint, key: tp.Key, address: tp.Address, length: f64) {
    c, _ := tp.endpoint_connect(e, {peer = key, addresses = {address}})
    chunk := make([]u8, 256 << 10)
    bulk: tp.Stream
    first, next := 0.0, 0.0
    left := false
    for {
        for event in tp.endpoint_update(e, seconds()) {
            #partial switch event.kind {
            case .Connected:
                bulk, _ = tp.stream_open(e, c)
                first, next = seconds(), seconds()
            case .Disconnected:
                fmt.eprintln(event.reason)
                os.exit(1)
            }
        }
        wait := tp.endpoint_due(e)
        if left {
            if e.stats.connections == 0 { return }
        } else if first > 0 {
            for { if n, _ := tp.stream_write(e, bulk, chunk); n < len(chunk) { break } }
            now := seconds()
            if now >= next {
                next += 0.016
                tp.message_send(e, c, 0, ([^]u8)(&now)[:8])
            }
            if now-first >= length {
                s, _ := tp.connection_stats(e, c)
                fmt.printfln("sent: rtt %.1f ms, %d datagrams, %.2f%% lost, %.2f MB sent again", s.rtt*1e3, s.packets_sent,
                    f64(s.packets_lost)/f64(s.packets_sent)*100, f64(s.bytes_resent)/1e6)
                tp.stream_reset(e, bulk)
                tp.endpoint_disconnect(e, c)
                left = true
            }
            wait = min(tp.endpoint_due(e), max(next-now, 0))
        }
        tp.udp_wait(udp, wait)
    }
}
