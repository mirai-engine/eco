package transport

import "core:crypto"
import "core:fmt"
import "core:math/rand"
import "core:mem"
import "core:testing"

// Endpoint 0 with an allocator that counts.
@(private)
counted_init :: proc(w: ^World, count: int, memory: ^mem.Tracking_Allocator, desc: Endpoint_Desc) {
    world_init(w, count, desc)
    endpoint_destroy(w.endpoints[0])
    mem.tracking_allocator_init(memory, context.allocator)
    d := desc
    d.allocator = mem.tracking_allocator(memory)
    world_endpoint(w, 0, d)
}

@(private)
counted_destroy :: proc(w: ^World, memory: ^mem.Tracking_Allocator) {
    world_destroy(w)
    mem.tracking_allocator_destroy(memory)
}

// A peer that was admitted opens all the streams it may and fills them, leaves gaps between single bytes,
// sends messages of nothing, and reads nothing of what the application writes to it on every stream. The
// application first reads fast, so that streams grow, and then not at all.
@(test)
one_peer_cannot_make_us_hold_more_than_its_budget :: proc(t: ^testing.T) {
    BUDGET :: 8 << 20
    for hostility in 0..<4 {
        memory: mem.Tracking_Allocator
        w: World
        counted_init(&w, 2, &memory, {peer_bytes = BUDGET, max_streams = 32})
        defer counted_destroy(&w, &memory)
        world_conditions(&w, {latency = 0.02})
        // The hostile end has no limits of its own.
        endpoint_destroy(w.endpoints[1])
        world_endpoint(&w, 1, {peer_bytes = 1 << 30, max_streams = 1000, stream_bytes = 64 << 10})
        before := memory.current_memory_allocated
        a, b, _ := world_connect(t, &w)
        server, hostile := w.endpoints[0], w.endpoints[1]
        memory.peak_memory_allocated = 0
        data := make([]u8, 256 << 10)
        defer delete(data)
        ours: [dynamic]Stream
        defer delete(ours)
        for step in 0..<4000 {
            if s, err := stream_open(hostile, a); err == nil { append(&ours, s) }
            if hostility != 1 { for s in ours { for { if n, _ := stream_write(hostile, s, data); n < len(data) { break } } } }
            p := peer_from(hostile, a)
            if hostility == 1 && p != nil && p.counter-p.tail < 3000 {
                // Single bytes all over the windows, in any order: as many gaps as it may leave.
                w := datagram_begin(p)
                for _ in 0..<CHUNKS_MOST {
                    put_u8(&w, u8(Frame.Chunk))
                    put_number(&w, u64(rand.int_max(32)*2))
                    put_number(&w, 0)
                    put_number(&w, 32_000)
                    put_number(&w, u64(rand.int_max(GAPS_MOST/32-2)*124))
                    put_number(&w, 1)
                    put_u8(&w, 7)
                }
                datagram_send(p, &w, false)
            }
            if hostility == 1 && step == 2000 { testing.expect(t, p != nil && peer_from(server, b).gaps > GAPS_MOST/2, "it still tries") }
            if hostility == 2 { for _ in 0..<500 { message_send(hostile, a, 0, nil) } }
            if hostility == 3 {
                if s, err := stream_open(server, b); err == nil { stream_write(server, s, data) }
                if q := peer_from(server, b); q != nil { for id in q.streams { stream_write(server, {b, id}, data) } }
            }
            world_step(&w)
            for event in server.events {
                if event.kind != .Stream || step > 1000 { continue }
                for { n, _ := stream_read(server, event.stream, data) or_break; if n == 0 { break } }
            }
        }
        peak := int(memory.peak_memory_allocated-before)
        fmt.printfln("hostility %d: one peer made us hold %.2f MiB of its %d", hostility, f64(peak)/(1 << 20), BUDGET >> 20)
        testing.expectf(t, peak <= BUDGET, "hostility %d: %d bytes", hostility, peak)
        testing.expect(t, hostility == 1 || peak > 1 << 20, "it did hold something")
    }
}

// Strangers leave nothing behind: neither noise, nor a Hello without a cookie, nor that of a key that
// is refused. A copy of the handshake of one that is admitted costs a few KiB until it is dropped.
@(test)
who_has_not_proved_itself_costs_next_to_nothing :: proc(t: ^testing.T) {
    memory: mem.Tracking_Allocator
    w: World
    counted_init(&w, 3, &memory, {max_connections = 200})
    defer counted_destroy(&w, &memory)
    w.admitted = false
    send :: proc(w: ^World, hello: ^Recorded) {
        for &part in hello.parts[:hello.count] {
            batch := [1]Datagram{{address_memory(0), part.bytes[:part.size]}}
            sim_send(&w.sim.endpoints[2], batch[:])
        }
        w.endpoints[0].guard.failed = {} // as from many addresses
        world_step(w, 0.02)
        ensure(len(w.endpoints[0].events) == 0, "the application hears nothing")
    }
    first := hello_of(&w, {})
    send(&w, &first)
    before := memory.current_memory_allocated
    allocations := memory.total_allocation_count
    for i in 0..<600 {
        hello := hello_of(&w, {})
        switch i%3 {
        case 0:
            crypto.rand_bytes(hello.parts[0].bytes[:])
            hello.parts[0].bytes[8] = u8(1+rand.int_max(int(max(Packet))))
        case 1:
        case 2: hello.parts[0].bytes[hello.parts[0].size-1] ~= 1
        }
        send(&w, &hello)
    }
    testing.expect_value(t, w.asked, 0)
    testing.expect_value(t, memory.current_memory_allocated, before)
    testing.expect_value(t, memory.total_allocation_count, allocations)

    // With the cookie of its address and a key that is refused, only for as long as it takes to say so.
    for _ in 0..<100 { hello := hello_of(&w, {}); prove(w.endpoints[0], &hello, address_memory(2)); send(&w, &hello) }
    testing.expect_value(t, w.asked, 100)
    testing.expect_value(t, memory.current_memory_allocated, before)

    w.admitted = true
    COPIES :: 100
    for _ in 0..<COPIES { hello := hello_of(&w, {}); prove(w.endpoints[0], &hello, address_memory(2)); send(&w, &hello) }
    each := int(memory.current_memory_allocated-before)/COPIES
    fmt.printfln("a copied handshake holds %d bytes", each)
    testing.expect(t, each < 12 << 10)
    for _ in 0..<600 { world_step(&w, 0.02); testing.expect_value(t, len(w.endpoints[0].events), 0) }
    // The map of the ConnIDs keeps its size.
    delete_kept := int(memory.current_memory_allocated-before)
    testing.expectf(t, delete_kept < 32 << 10 && len(w.endpoints[0].ids) == 0, "%d", delete_kept)
}

// One stream that grew and is then not read leaves room for another to grow, though it wanted more than
// there is: the budget leaves 1 MiB for growth.
@(test)
a_stream_that_grew_leaves_room_for_others :: proc(t: ^testing.T) {
    w: World
    LINK :: 12.5e6
    world_init(&w, 2, {peer_bytes = 6 << 20})
    defer world_destroy(&w)
    world_conditions(&w, {latency = 0.02, bandwidth = LINK})
    a, _, _ := world_connect(t, &w)
    streams: [2]Stream
    got: [2]int
    for &s in streams { s, _ = stream_open(w.endpoints[1], a) }
    data := make([]u8, 256 << 10)
    defer delete(data)
    for step in 0..<7000 {
        for s, i in streams { if i == 0 || step > 3000 { for { if n, _ := stream_write(w.endpoints[1], s, data); n < len(data) { break } } } }
        world_step(&w)
        for event in w.endpoints[0].events {
            if event.kind != .Stream { continue }
            i := 0 if event.stream.id == streams[0].id else 1
            if i == 0 && step > 2000 { continue }
            for { n, _ := stream_read(w.endpoints[0], event.stream, data) or_break; if n == 0 { break }; if step > 4000 { got[i] += n } }
        }
    }
    share := f64(got[1])/(LINK*3)
    fmt.printfln("beside a stream that grew and stopped, another takes %.0f%% of the link", share*100)
    testing.expect(t, share > 0.3)
}
