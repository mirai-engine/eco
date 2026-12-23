package transport

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:testing"

// What an endpoint leaves in the memory it gives back, what it does without any, and how much there is to keep.

// It ends the process, which here is the test.
@(test)
without_memory_the_process_ends :: proc(t: ^testing.T) {
    testing.expect_assert_message(t, "transport: out of memory")
    w: World
    world_init(&w, 1)
    w.endpoints[0].memory.procedure = proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) { return nil, .Out_Of_Memory }
    endpoint_connect(w.endpoints[0], {peer = w.keys[0].public, addresses = {address_memory(0)}})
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

// A peer leaves so many gaps and names so many chunks in a datagram, and no more.
@(test)
what_a_datagram_holds_has_limits :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 2)
    defer world_destroy(&w)
    server := w.endpoints[0]
    // Single bytes, every other one.
    send :: proc(server: ^Endpoint, p: ^Peer, last, count: int) {
        bytes, out: [PACKET_BYTES]u8
        w := Writer{buffer = bytes[:]}
        for i in 0..<count {
            put_u8(&w, u8(Frame.Chunk))
            put_number(&w, 0)
            put_number(&w, u64(last-2*i))
            put_u16(&w, 1)
            put_u8(&w, 7)
        }
        forge(server, out[:hostile_datagram(p, out[:], bytes[:w.used])], address_memory(1))
    }
    a, b, _ := world_connect(t, &w)
    p, q := peer_from(w.endpoints[1], a), peer_from(server, b)
    for i in 1..=GAPS_MOST/CHUNKS_MOST { send(server, p, 2*i*CHUNKS_MOST+1, CHUNKS_MOST) }
    testing.expect(t, q.state == .Connected && q.gaps == GAPS_MOST)
    send(server, p, 2*(GAPS_MOST+1)+1, 1)
    testing.expect_value(t, q.state, Peer_State.Ended)

    a, b, _ = world_connect(t, &w)
    p, q = peer_from(w.endpoints[1], a), peer_from(server, b)
    send(server, p, 2*CHUNKS_MOST+1, CHUNKS_MOST)
    testing.expect_value(t, q.state, Peer_State.Connected)
    send(server, p, 2*CHUNKS_MOST+3, CHUNKS_MOST+1)
    testing.expect_value(t, q.state, Peer_State.Ended)
}
