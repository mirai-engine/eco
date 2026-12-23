package transport

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"
import "core:time"

// What an endpoint does when there is no memory, and what it leaves in the memory it gives back.

@(private)
Site :: struct { file: string, line, column: i32 }

// Notes every place that allocates, and fails one of them: at one of its turns, or from that one on.
@(private)
Failing :: struct {
    inner: runtime.Allocator,
    sites: map[Site]int,
    fails: Site,   // or, when it is none, all of them together
    any, turn: int, // allocations so far, and the one
    stays: bool,
    failed: int,
}

@(private)
failing_allocator :: proc(f: ^Failing) -> runtime.Allocator {
    return {proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
        f := (^Failing)(data)
        if size > 0 && (mode == .Alloc || mode == .Alloc_Non_Zeroed || mode == .Resize || mode == .Resize_Non_Zeroed) {
            site := Site{loc.file_path, loc.line, loc.column}
            turn := f.sites[site]
            f.sites[site] = turn+1
            if f.fails == {} { turn = f.any }
            f.any += 1
            if (f.fails == {} || site == f.fails) && (turn == f.turn || f.stays && turn > f.turn) { f.failed += 1; return nil, .Out_Of_Memory }
        }
        return f.inner.procedure(f.inner.data, mode, size, alignment, old, old_size, loc)
    }, f}
}

// All that makes an endpoint allocate, at endpoint 0: connections it accepts and opens, one by invitation,
// streams both ways over a link that loses and reorders, messages, and an end in order. Nothing that the
// other end was told arrived may be missing here, each connection ends once, and nothing stays.
@(private)
memory_run :: proc(t: ^testing.T, f: ^Failing) {
    STREAMS :: 6
    memory: mem.Tracking_Allocator
    mem.tracking_allocator_init(&memory, context.allocator)
    defer mem.tracking_allocator_destroy(&memory)
    f.inner = mem.tracking_allocator(&memory)
    defer f.inner = {}
    f.sites.allocator = context.allocator
    w: World
    world_init(&w, 3, {timeout = 1.5, connect_timeout = 1}, seed = 3)
    endpoint_destroy(w.endpoints[0])
    e := w.endpoints[0]
    base := Endpoint_Desc{timeout = 1.5, connect_timeout = 1, allocator = failing_allocator(f)}
    base.transport, base.identity, base.protocol = sim_transport(&w.sim, 0), w.keys[0], "test 1"
    base.authorize = {nil, proc(data: rawptr, peer: Key, claim: []u8) -> bool { return true }}
    started := endpoint_init(e, base)
    if started {
        world_conditions(&w, {latency = 0.01, jitter = 0.008, loss = 0.1})
        secret := key_pair().private
        endpoint_invite(e, secret)
        to := []Address{address_memory(0)}
        claim := []u8{1, 2, 3}
        endpoint_connect(w.endpoints[1], {peer = w.keys[0].public, claim = claim, addresses = to})
        endpoint_connect(w.endpoints[2], {peer = w.keys[0].public, claim = claim, secret = secret, addresses = to})
        opened, open_err := endpoint_connect(e, {peer = w.keys[1].public, addresses = {address_memory(1)}})
        Seen :: struct { handle: Connection, ended: bool }
        seen: [dynamic]Seen
        defer delete(seen)
        if open_err == nil { append(&seen, Seen{handle = opened}) }
        data, buffer: [4000]u8
        accepted: [3]map[Stream]int // of the other ends
        got: map[Stream]int         // here
        Held :: struct { salt: u64, id: u32 }
        held: map[Held]u64 // how far each stream has arrived here, also after it is gone
        defer { for one in accepted { delete(one) }; delete(got); delete(held) }
        for step in 0..<10_000 {
            if step > 1600 && e.peers == 0 { break }
            world_step(&w)
            for event in e.events {
                #partial switch event.kind {
                case .Connected:
                    if event.connection == opened { break }
                    append(&seen, Seen{handle = event.connection})
                    testing.expect(t, string(event.data) == "\x01\x02\x03", "the claim it was judged by")
                case .Disconnected:
                    testing.expect(t, event.reason != .Incomplete, "both ends read, so nothing stands still")
                    ends := 0
                    for &one in seen { if one.handle == event.connection { testing.expect(t, !one.ended, "it ends once"); one.ended = true; ends += 1 } }
                    testing.expect_value(t, ends, 1)
                }
            }
            for other, i in w.endpoints {
                if i == 0 { continue }
                for event in other.events { testing.expect(t, event.kind != .Disconnected || event.reason != .Incomplete, "nor there") }
                for slot in other.slots {
                    p := slot.peer
                    if p == nil { continue }
                    c := peer_handle(p)
                    for id in p.streams { stream_read(other, {c, id}, buffer[:]) }
                    if p.state != .Connected { continue }
                    if step < 1200 && step%50 == 0 {
                        message_send(other, c, 0, data[:900])
                        for len(p.streams) < STREAMS { if _, err := stream_open(other, c); err != nil { break } }
                        for id in p.streams {
                            have := accepted[i][{c, id}]
                            for &byte, k in data { byte = pattern(id, have+k) }
                            n, _ := stream_write(other, {c, id}, data[:])
                            accepted[i][{c, id}] = have+n
                            if (step/50)%8 == int(id)%8 { stream_finish(other, {c, id}) }
                        }
                    }
                    if step == 1000 && !p.opened { stream_reset(other, {c, 1}) } // one of its own
                    if step == 1500 { endpoint_disconnect(other, c) }
                }
            }
            for slot in e.slots { if p := slot.peer; p != nil { for id, s in p.streams { held[{p.salt, id}] = max(held[{p.salt, id}], s.into.from+u64(stream_readable_bytes(s))) } } }
            for other, i in w.endpoints {
                if i == 0 { continue }
                for slot in other.slots {
                    if slot.peer == nil { continue }
                    for id, s in slot.peer.streams {
                        there := held[{slot.peer.salt, id}]
                        testing.expectf(t, s.out.from <= there, "stream %d: acknowledged to %d, here to %d", id, s.out.from, there)
                    }
                }
            }
            for one in seen {
                p := peer_from(e, one.handle)
                if p == nil { continue }
                if p.state == .Connected && step < 1200 && step%30 == 0 {
                    message_send(e, one.handle, 0, data[:900])
                    if s, err := stream_open(e, one.handle); err == nil { stream_write(e, s, data[:]); stream_finish(e, s) }
                    for id in p.streams { stream_write(e, {one.handle, id}, data[:3000]) }
                    // What still comes on a stream that it reset is acknowledged and dropped.
                    if step == 1020 { for id in ([2]u32{2, 3}) { stream_reset(e, {one.handle, id}); held[{p.salt, id}] = max(u64) } }
                }
                // What it holds, against what the other end heard that it holds.
                for q in ([2]^Peer{memory_other(&w, 1, p), memory_other(&w, 2, p)}) {
                    if q == nil { continue }
                    for id, theirs in q.streams {
                        ours := p.streams[id]
                        if theirs.reset || ours == nil || ours.reset { continue }
                        for range in theirs.acked { testing.expect(t, range.to <= ours.into.from || ranges_hold(&ours.received, {max(range.from, ours.into.from), range.to}), "what was acknowledged apart is here") }
                    }
                }
                for id in p.streams {
                    if step%7 > 0 { continue }
                    s := Stream{one.handle, id}
                    n, _, _ := stream_read(e, s, buffer[:])
                    for byte, i in buffer[:n] { if byte != pattern(id, got[s]+i) { testing.fail_now(t, "every byte in its place") } }
                    got[s] += n
                }
            }
        }
        for one in seen { testing.expect(t, one.ended, "each connection ends") }
        for slot in e.slots { testing.expect(t, slot.peer == nil, "nobody is left") }
    }
    world_destroy(&w)
    testing.expect_value(t, len(memory.allocation_map), 0)
    testing.expect_value(t, len(memory.bad_free_array), 0)
}

// The peer of another endpoint at the end of the connection p.
@(private)
memory_other :: proc(w: ^World, i: int, p: ^Peer) -> ^Peer {
    for slot in w.endpoints[i].slots {
        if q := slot.peer; q != nil && q.salt == p.salt && q.opened != p.opened && q.sent != nil { return q }
    }
    return nil
}

@(private)
ranges_hold :: proc(ranges: ^Ranges, range: Range) -> bool {
    at := ranges_find(ranges, range.to)
    return at < len(ranges) && ranges[at].from <= range.from
}

@(test)
without_memory_a_connection_ends_and_nothing_is_lost_in_silence :: proc(t: ^testing.T) {
    all := Failing{turn = max(int)}
    memory_run(t, &all)
    defer delete(all.sites)
    runs := 0
    for turn := 0; turn < all.any; turn += 1+turn/20 {
        for stays in ([2]bool{false, true}) {
            one := Failing{turn = turn, stays = stays}
            memory_run(t, &one)
            delete(one.sites)
            runs += 1
            if testing.failed(t) { fmt.eprintfln("with allocation %d of %d, stays %v", turn, all.any, stays); return }
        }
    }
    for site, turns in all.sites {
        for turn in ([3]int{0, turns/3, turns*2/3}) {
            for stays in ([2]bool{false, true}) {
                if turn > 0 && turns < 3 { continue }
                one := Failing{fails = site, turn = turn, stays = stays}
                memory_run(t, &one)
                delete(one.sites)
                runs += 1
                if !testing.expectf(t, one.failed > 0 || turn > 0, "%v fails", site) || testing.failed(t) {
                    fmt.eprintfln("with %s:%d at turn %d of %d, stays %v", site.file, site.line, turn, turns, stays)
                    return
                }
            }
        }
    }
    fmt.printfln("%d places that allocate, %d runs in which one or all fail", len(all.sites), runs)
    testing.expect(t, len(all.sites) >= 16)
}

// Every block that is given back is searched for the bytes of the application.
@(private) MARK :: "A SECRET OF OURS"

@(private)
Searching :: struct { inner: runtime.Allocator, sizes: map[rawptr]int, found: int }

@(private)
searching_allocator :: proc(s: ^Searching) -> runtime.Allocator {
    return {proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
        s := (^Searching)(data)
        if old != nil && (mode == .Free || mode == .Resize || mode == .Resize_Non_Zeroed) {
            if strings.contains(string(([^]u8)(old)[:s.sizes[old]]), MARK) { s.found += 1; fmt.eprintln("left behind by", loc) }
            delete_key(&s.sizes, old)
        }
        bytes, err := s.inner.procedure(s.inner.data, mode, size, alignment, old, old_size, loc)
        if err == nil && len(bytes) > 0 { context.allocator = s.inner; s.sizes[raw_data(bytes)] = len(bytes) }
        return bytes, err
    }, s}
}

@(test)
memory_goes_back_without_the_bytes_of_the_application :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 2)
    s := Searching{inner = context.allocator}
    defer delete(s.sizes)
    for e, i in w.endpoints { endpoint_destroy(e); world_endpoint(&w, i, {allocator = searching_allocator(&s)}) }
    data := transmute([]u8)strings.repeat(MARK, 4000)
    defer delete(data)
    buffer := make([]u8, len(data))
    defer delete(buffer)
    endpoint_connect(w.endpoints[1], {peer = w.keys[0].public, claim = data[:CLAIM_BYTES], addresses = {address_memory(0)}})
    ours, _ := world_wait(&w, 0, .Connected)
    world_conditions(&w, {latency = 0.01, jitter = 0.005, bandwidth = 2.5e6})
    for step in 0..<1500 {
        for slot in w.endpoints[1].slots {
            p := slot.peer
            if p == nil || p.state != .Connected || step > 1000 { continue }
            c := peer_handle(p)
            if step%200 == 0 { stream_open(w.endpoints[1], c) }
            for id in p.streams { stream_write(w.endpoints[1], {c, id}, data) }
            for _ in 0..<3 { message_send(w.endpoints[1], c, 0, data[:900]) }
            if step == 700 { stream_reset(w.endpoints[1], {c, 0}) }
        }
        world_step(&w)
        for event in w.endpoints[0].events { if event.kind == .Stream && event.stream.id != 4 { stream_read(w.endpoints[0], event.stream, buffer) } }
    }
    endpoint_abort(w.endpoints[0], ours.connection)
    world_destroy(&w)
    testing.expect_value(t, s.found, 0)
}

// The most that one datagram of a peer can make this end do, and one update of its own.
@(test)
one_datagram_costs_little :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 2)
    defer world_destroy(&w)
    a, b, _ := world_connect(t, &w)
    server, client := w.endpoints[0], w.endpoints[1]
    for _ in 0..<100 { world_step(&w) }
    p, q := peer_from(client, a), peer_from(server, b)
    // Every other byte, each at the front of those there are, which is the most to move.
    send :: proc(server: ^Endpoint, p: ^Peer, last, count: int) -> f64 {
        bytes, out: [PACKET_BYTES]u8
        w := Writer{buffer = bytes[:]}
        for i in 0..<count {
            put_u8(&w, u8(Frame.Chunk))
            put_number(&w, 0)
            put_number(&w, u64(last-2*i))
            put_u16(&w, 1)
            put_u8(&w, 7)
        }
        size := hostile_datagram(p, out[:], bytes[:w.used])
        start := time.tick_now()
        packet_receive(server, out[:size], address_memory(1))
        return time.duration_seconds(time.tick_since(start))
    }
    gaps := 0.0
    for at := 2*(GAPS_MOST-1)+1; at > 2*CHUNKS_MOST; at -= 2*CHUNKS_MOST { gaps = max(gaps, send(server, p, at, CHUNKS_MOST)) }
    again := max(f64)
    for _ in 0..<50 { again = min(again, send(server, p, 2*GAPS_MOST-1, CHUNKS_MOST)) }
    testing.expect(t, q.state == .Connected && q.gaps > GAPS_MOST-2*CHUNKS_MOST)
    for i in 1..=4 { send(server, p, 2*(GAPS_MOST+i*CHUNKS_MOST)+1, CHUNKS_MOST) }
    testing.expect(t, q.state == .Ended, "there is a limit")
    a, b, _ = world_connect(t, &w)
    p, q = peer_from(client, a), peer_from(server, b)
    send(server, p, 2*CHUNKS_MOST+1, CHUNKS_MOST)
    testing.expect(t, q.state == .Connected)
    send(server, p, 2*CHUNKS_MOST+3, CHUNKS_MOST+1)
    testing.expect(t, q.state == .Ended, "and one for a datagram")

    // It acknowledges every other datagram of all that is in flight.
    world_conditions(&w, {latency = 0.05})
    a, b, _ = world_connect(t, &w)
    p, q = peer_from(client, a), peer_from(server, b)
    q.skip = max(u64)
    s, _ := stream_open(server, b)
    data := make([]u8, 1 << 20)
    defer delete(data)
    for _ in 0..<4000 {
        stream_write(server, s, data)
        world_step(&w)
        for event in client.events { if event.kind == .Stream || event.kind == .Opened { stream_read(client, event.stream, data) } }
    }
    flight := q.counter-q.tail
    w.sim.now += 0.05
    server.now = w.sim.now
    server.desc.transport.receive = proc(data: rawptr, batch: []Datagram) -> int { return 0 }
    acking := 0.0
    for newest := q.counter-1; newest > q.tail+8; {
        runs := min(int(newest-q.tail)-2, 1100)
        bytes, out: [PACKET_BYTES]u8
        w := Writer{buffer = bytes[:]}
        put_u16(&w, u16(newest))
        put_u32(&w, 0)
        put_u16(&w, u16(1+runs))
        put_u8(&w, 0)
        for _ in 0..<runs { put_u8(&w, 1) }
        size := hostile_datagram(p, out[:], nil, bytes[:w.used])
        start := time.tick_now()
        packet_receive(server, out[:size], address_memory(1))
        acking = max(acking, time.duration_seconds(time.tick_since(start)))
        newest -= min(newest-q.tail-2, 1100)/2*2
    }
    testing.expect(t, flight > 3000 && len(q.streams[s.id].acked) > 1000)
    start := time.tick_now()
    endpoint_update(server, w.sim.now+1)
    losing := time.duration_seconds(time.tick_since(start))
    testing.expect(t, q.stats.packets_lost > 1000)
    fmt.printfln("a datagram: %.3f ms to leave gaps, %.3f ms to repeat bytes, %.3f ms to acknowledge every other one; an update that finds %d lost: %.1f ms",
        gaps*1e3, again*1e3, acking*1e3, q.stats.packets_lost, losing*1e3)
    testing.expect(t, again < 0.0005 && losing < 0.1)
}
