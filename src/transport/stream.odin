package transport

import "base:runtime"
import "core:encoding/endian"
import "core:slice"

// A reliable stream of bytes each way. Its bytes are numbered from 0: a chunk says where its bytes
// go, so chunks arrive in any order and a lost one is cut again to fit the next datagram. Every
// byte sent is in flight, waiting in resend, or acknowledged. One that was taken as lost and only late
// may be acknowledged while it is in flight again, but never waits in resend then.
//
// The end that opened the connection opens streams 0, 2, 4... and the other 1, 3, 5...
Stream :: struct {
    connection: Connection,
    id: u32,
}

@(private) CHUNK_LEAST :: 64 // a shorter piece of a longer stretch waits for a datagram with room
@(private) RING_LEAST :: 4 << 10
// Stretches that arrived apart, of all streams of a connection: an honest sender leaves one for each
// chunk it lost of what is in flight.
@(private) GAPS_MOST :: SENT_WINDOW

@(private)
Range :: struct { from, to: u64 }

// Sorted, apart from each other.
@(private)
Ranges :: [dynamic]Range

// The first that ends at `from` or later.
@(private)
ranges_find :: proc(ranges: ^Ranges, from: u64) -> int {
    low, high := 0, len(ranges)
    for low < high {
        middle := (low+high)/2
        if ranges[middle].to < from { low = middle+1 } else { high = middle }
    }
    return low
}

// ranges_add and ranges_remove leave one more range at most. False: there is no memory for one.
@(private)
ranges_reserve :: proc(ranges: ^Ranges) -> bool {
    return len(ranges) < cap(ranges) || reserve(ranges, max(8, 2*cap(ranges))) == nil
}

@(private)
ranges_add :: proc(ranges: ^Ranges, from, to: u64) -> bool {
    at := ranges_find(ranges, from)
    added := Range{from, to}
    end := at
    for end < len(ranges) && ranges[end].from <= to {
        added = {min(added.from, ranges[end].from), max(added.to, ranges[end].to)}
        end += 1
    }
    if end == at {
        if !ranges_reserve(ranges) { return false }
        inject_at(ranges, at, added)
        return true
    }
    ranges[at] = added
    remove_range(ranges, at+1, end)
    return true
}

@(private)
ranges_remove :: proc(ranges: ^Ranges, from, to: u64) -> bool {
    at := ranges_find(ranges, from+1)
    if at < len(ranges) && ranges[at].from < from {
        old := ranges[at]
        if old.to > to {
            if !ranges_reserve(ranges) { return false }
            inject_at(ranges, at+1, Range{to, old.to})
        }
        ranges[at].to = from
        at += 1
    }
    end := at
    for end < len(ranges) && ranges[end].to <= to { end += 1 }
    if end < len(ranges) && ranges[end].from < to { ranges[end].from = to }
    remove_range(ranges, at, end)
    return true
}

// The bytes from offset `from` to `to` of a stream, at their offset modulo the size, which grows to
// hold them.
@(private)
Ring :: struct {
    data: []u8,
    from, to: u64,
}

@(private)
ring_write :: proc(r: ^Ring, offset: u64, bytes: []u8, allocator: runtime.Allocator) -> bool {
    to := max(r.to, offset+u64(len(bytes)))
    if !ring_reserve(r, to, allocator) { return false }
    ring_put(r, offset, bytes)
    r.to = to
    return true
}

// Makes room for the bytes up to `to`. Without memory nothing changes.
@(private)
ring_reserve :: proc(r: ^Ring, to: u64, allocator: runtime.Allocator) -> bool {
    if int(to-r.from) > len(r.data) {
        size := max(len(r.data), RING_LEAST)
        for size < int(to-r.from) { size *= 2 }
        grown := Ring{from = r.from, to = r.to}
        err: runtime.Allocator_Error
        if grown.data, err = make([]u8, size, allocator); err != nil { return false }
        at := r.from
        for part in ring_parts(r, r.from, int(r.to-r.from)) {
            ring_put(&grown, at, part)
            at += u64(len(part))
        }
        wipe(r.data, allocator)
        r^ = grown
    }
    return true
}

@(private)
ring_put :: proc(r: ^Ring, offset: u64, bytes: []u8) {
    if len(bytes) == 0 { return }
    first := copy(r.data[offset%u64(len(r.data)):], bytes)
    copy(r.data, bytes[first:])
}

@(private)
ring_parts :: proc(r: ^Ring, offset: u64, count: int) -> [2][]u8 {
    if count == 0 { return {} }
    at := int(offset%u64(len(r.data)))
    first := min(count, len(r.data)-at)
    return {r.data[at:][:first], r.data[:count-first]}
}

@(private)
Stream_State :: struct {
    id: u32,
    queued: bool, // in the ready queue of the peer
    // Sending. out holds what is not acknowledged up to its start; next was never sent.
    out: Ring,
    out_size: int, // how much out may hold
    next, limit: u64,
    resend, acked: Ranges,
    finished, end_sent, end_acked, wants_room: bool,
    // Receiving. received: what is in into, which starts where the application reads.
    into: Ring,
    window: int, // how much of it may be promised to the other end
    into_limit, into_end: u64, // max(u64) until the end is known
    received: Ranges,
    window_due, end_read: bool,
    window_time: f64,
    // A reset leaves nothing but its code, until the other end has it.
    reset, reset_due: bool,
    code: u32,
    event_update: u64, // the update that last reported it
}

@(private)
stream_free :: proc(e: ^Endpoint, s: ^Stream_State) {
    stream_drop_data(e, s)
    free(s, e.allocator)
}

@(private)
stream_drop_data :: proc(e: ^Endpoint, s: ^Stream_State) {
    wipe(s.out.data, e.allocator)
    wipe(s.into.data, e.allocator)
    delete(s.resend)
    delete(s.acked)
    delete(s.received)
    s.out, s.into, s.resend, s.acked, s.received = {}, {}, nil, nil, nil
}

@(private)
stream_make :: proc(e: ^Endpoint, p: ^Peer, id: u32) -> ^Stream_State {
    // Its place in the ready list, where each stream is once.
    if need := len(p.streams)+1; need > cap(p.ready) && reserve(&p.ready, max(need, 2*cap(p.ready), 4)) != nil { return nil }
    s := new(Stream_State, e.allocator)
    if s == nil { return nil }
    s.id, s.limit, s.window, s.out_size = id, p.limits.window, e.desc.stream_bytes, e.desc.stream_bytes
    s.into_limit, s.into_end, s.window_time = u64(s.window), max(u64), e.now
    s.resend.allocator, s.acked.allocator, s.received.allocator = e.allocator, e.allocator, e.allocator
    p.streams[id] = s
    if id not_in p.streams { free(s, e.allocator); return nil }
    return s
}

@(private)
stream_side :: #force_inline proc(p: ^Peer, ours: bool) -> u32 { return 0 if p.opened == ours else 1 }

stream_open :: proc(e: ^Endpoint, c: Connection) -> (Stream, Error) {
    p := peer_from(e, c)
    if p == nil || p.state != .Connected { return {}, .Gone }
    if p.streams_opened >= p.limits.streams || p.ours >= e.desc.max_streams { return {}, .Full }
    id := p.streams_opened << 1 | stream_side(p, true)
    if stream_make(e, p, id) == nil { return {}, .Out_Of_Memory }
    p.streams_opened += 1
    p.ours += 1
    return {c, id}, nil
}

@(private)
stream_find :: proc(e: ^Endpoint, stream: Stream) -> (p: ^Peer, s: ^Stream_State) {
    p = peer_from(e, stream.connection)
    if p == nil { return }
    s = p.streams[stream.id]
    if s != nil && s.reset { s = nil }
    return
}

// Why there is nothing to read: what a connection brought is dropped when nobody reads it.
@(private)
stream_gone :: proc(e: ^Endpoint, stream: Stream) -> Error {
    index := int(u32(stream.connection))
    if index < len(e.slots) && e.slots[index].expired == u32(stream.connection >> 32) && stream.connection != 0 { return .Expired }
    return .Gone
}

// Doubles what a stream may hold, if as much as it takes now stays free: one stream never takes all,
// however long nobody reads it.
@(private)
stream_grow :: proc(p: ^Peer, size: ^int) -> bool {
    if p.pool-size^ < size^ { return false }
    p.pool -= size^
    size^ *= 2
    return true
}

// Room for `wanted` bytes more to send, or what there is. More than the path takes in some round trips
// would only wait here.
@(private)
stream_room :: proc(p: ^Peer, s: ^Stream_State, wanted: int) -> int {
    held := int(s.out.to-s.out.from)
    for s.out_size-held < wanted && f64(s.out_size) < 2*p.congestion.window && stream_grow(p, &s.out_size) {}
    return s.out_size-held
}

// Takes what fits of bytes and says how much. When that is not all, a Stream event tells when there
// is room again.
stream_write :: proc(e: ^Endpoint, stream: Stream, bytes: []u8) -> (count: int, err: Error) {
    p, s := stream_find(e, stream)
    if s == nil || s.finished || p.state != .Connected { return 0, .Gone }
    count = min(len(bytes), stream_room(p, s, len(bytes)))
    s.wants_room ||= count < len(bytes)
    if count == 0 { return }
    if !ring_write(&s.out, s.out.to, bytes[:count], e.allocator) { return 0, .Out_Of_Memory }
    stream_ready(p, s)
    return
}

// Nothing more will be written. The other end reads the end after the last byte.
stream_finish :: proc(e: ^Endpoint, stream: Stream) -> Error {
    p, s := stream_find(e, stream)
    if s == nil || p.closed { return .Gone }
    s.finished = true
    stream_ready(p, s)
    return nil
}

// Reads what arrived in order. end: the other end finished and this was the last of it. Zero bytes
// without end: a Stream event tells when there is more.
stream_read :: proc(e: ^Endpoint, stream: Stream, buffer: []u8) -> (count: int, end: bool, err: Error) {
    p, s := stream_find(e, stream)
    if s == nil || s.end_read { return 0, false, stream_gone(e, stream) }
    count = min(len(buffer), stream_readable_bytes(s))
    if count > 0 {
        parts := ring_parts(&s.into, s.into.from, count)
        copy(buffer[copy(buffer, parts[0]):], parts[1])
        stream_consume(e, p, s, count)
    }
    if s.into.from == s.into_end {
        s.end_read, end = true, true
        stream_release(e, p, s)
    }
    return
}

// Aborts both directions. What waits to go is dropped and the other end gets a Reset event.
stream_reset :: proc(e: ^Endpoint, stream: Stream, code: u32 = 0) -> Error {
    p, s := stream_find(e, stream)
    if s == nil || p.state == .Ended { return .Gone }
    p.gaps -= len(s.received)
    stream_drop_data(e, s)
    s.reset, s.reset_due, s.code = true, true, code
    stream_ready(p, s)
    return nil
}

// A message is its size in four bytes and its bytes. Full: nothing was written, and a Stream event
// tells when to try again.
stream_send_message :: proc(e: ^Endpoint, stream: Stream, bytes: []u8) -> Error {
    p, s := stream_find(e, stream)
    if s == nil || s.finished || p.state != .Connected { return .Gone }
    // The other end reads it once it holds it whole.
    if len(bytes)+4 > min(e.desc.stream_bytes, int(p.limits.window)) { return .Too_Large }
    if len(bytes)+4 > stream_room(p, s, len(bytes)+4) { s.wants_room = true; return .Full }
    // The size and the bytes go in one step or not at all.
    end := s.out.to+4+u64(len(bytes))
    if !ring_reserve(&s.out, end, e.allocator) { return .Out_Of_Memory }
    size: [4]u8
    endian.unchecked_put_u32le(size[:], u32(len(bytes)))
    ring_put(&s.out, s.out.to, size[:])
    ring_put(&s.out, s.out.to+4, bytes)
    s.out.to = end
    stream_ready(p, s)
    return nil
}

// The next message once it is whole. Too_Large: it does not fit in buffer and was not taken. end:
// the other end finished after the last message.
stream_read_message :: proc(e: ^Endpoint, stream: Stream, buffer: []u8) -> (message: []u8, ok, end: bool, err: Error) {
    p, s := stream_find(e, stream)
    if s == nil || s.end_read { return nil, false, false, stream_gone(e, stream) }
    ready := stream_readable_bytes(s)
    if ready == 0 {
        _, end, err = stream_read(e, stream, nil)
        return
    }
    if ready < 4 { return }
    header: [4]u8
    parts := ring_parts(&s.into, s.into.from, 4)
    copy(header[copy(header[:], parts[0]):], parts[1])
    size := int(endian.unchecked_get_u32le(header[:]))
    if size > len(buffer) || size+4 > e.desc.stream_bytes { return nil, false, false, .Too_Large }
    if ready < size+4 {
        // The rest comes only with the credit for it.
        if s.into.from+4+u64(size) > s.into_limit { s.window_due = true; stream_ready(p, s) }
        return
    }
    parts = ring_parts(&s.into, s.into.from+4, size)
    copy(buffer[copy(buffer, parts[0]):], parts[1])
    stream_consume(e, p, s, 4+size)
    return buffer[:size], true, false, nil
}

@(private)
stream_readable_bytes :: proc(s: ^Stream_State) -> int {
    if len(s.received) == 0 || s.received[0].from != s.into.from { return 0 }
    return int(s.received[0].to-s.into.from)
}

@(private)
stream_consume :: proc(e: ^Endpoint, p: ^Peer, s: ^Stream_State, count: int) {
    p.read_time = e.now
    s.into.from += u64(count)
    s.received[0].from = s.into.from
    if s.received[0].from == s.received[0].to { ordered_remove(&s.received, 0); p.gaps -= 1 }
    // The window goes in quarters, as a datagram for each read would tell little, and to a slow reader
    // each second: the writer has to see that somebody reads.
    freed := int(s.into.from+u64(s.window)-s.into_limit)
    if s.into_end == max(u64) && p.state != .Ended && (freed >= s.window/4 || e.now-s.window_time >= 1) {
        // Read at more than a quarter of it a round trip, the window may be what holds the writer back:
        // a loss alone keeps what follows it here for more than one.
        if f64(freed)*p.rtt >= f64(s.window/4)*(e.now-s.window_time) { _ = stream_grow(p, &s.window) }
        s.window_due = true
        stream_ready(p, s)
    }
}

// Gives the stream back once both directions ended.
@(private)
stream_release :: proc(e: ^Endpoint, p: ^Peer, s: ^Stream_State) {
    if !s.reset && !(s.end_acked && len(s.acked) == 0 && s.out.from == s.out.to && s.end_read) { return }
    if s.reset && s.reset_due { return }
    if s.id & 1 == stream_side(p, false) {
        p.streams_released += 1
        p.streams_due = true
    } else {
        p.ours -= 1
    }
    p.pool += s.window+s.out_size-2*e.desc.stream_bytes
    if s.queued {
        i, _ := slice.linear_search(p.ready[:], s)
        ordered_remove(&p.ready, i)
    }
    delete_key(&p.streams, s.id)
    stream_free(e, s)
}

@(private)
stream_wants :: proc(s: ^Stream_State) -> bool {
    if s.reset { return s.reset_due }
    return s.window_due || len(s.resend) > 0 || s.next < min(s.out.to, s.limit) ||
           s.finished && !s.end_sent && s.next == s.out.to
}

// Little enough to go ahead of a full congestion window: a keystroke, a window, an end.
@(private)
stream_small :: proc(s: ^Stream_State) -> bool { return s.out.to-s.out.from <= PACKET_BYTES }

// A stream that waited for nothing goes first, so a small message passes the bulk streams, which
// take turns behind it.
@(private)
stream_ready :: proc(p: ^Peer, s: ^Stream_State) {
    if s.queued || !stream_wants(s) { return }
    s.queued = true
    if stream_small(s) { inject_at(&p.ready, 0, s) } else { append(&p.ready, s) }
}

// Writes what the ready streams want while the datagram has room: each a chunk in turn. small: only
// the streams that may pass a full window.
@(private)
streams_write :: proc(p: ^Peer, w: ^Writer, small: bool) -> (wrote: bool) {
    for turns := min(len(p.ready), CHUNKS_MOST); turns > 0; turns -= 1 {
        s := p.ready[0]
        if !stream_wants(s) {
            ordered_remove(&p.ready, 0)
            s.queued = false
            continue
        }
        if small && !stream_small(s) { break }
        if !stream_write_frames(p, s, w) { break }
        wrote = true
        ordered_remove(&p.ready, 0)
        s.queued = false
        if stream_wants(s) { s.queued = true; append(&p.ready, s) }
    }
    return
}

@(private)
stream_write_frames :: proc(p: ^Peer, s: ^Stream_State, w: ^Writer) -> (wrote: bool) {
    HEADER :: 1+5+10+2
    if room(w) < HEADER { return false }
    if s.reset {
        put_u8(w, u8(Frame.Reset))
        put_number(w, u64(s.id))
        put_number(w, u64(s.code))
        s.reset_due = false
        record_push(p, {kind = .Reset, stream = s.id})
        return true
    }
    if s.window_due {
        s.into_limit = s.into.from+u64(s.window)
        s.window_due, s.window_time = false, p.endpoint.now
        put_u8(w, u8(Frame.Window))
        put_number(w, u64(s.id))
        put_number(w, s.into_limit)
        record_push(p, {kind = .Window, stream = s.id})
        wrote = true
    }
    if !stream_wants(s) { return }
    if room(w) < HEADER { return }
    from, to := s.next, min(s.out.to, s.limit)
    again := len(s.resend) > 0
    if again { from, to = s.resend[0].from, s.resend[0].to }
    size := min(int(to-from), room(w)-HEADER)
    if size < min(int(to-from), CHUNK_LEAST) { return }
    to = from+u64(size)
    end := s.finished && to == s.out.to
    put_u8(w, u8(Frame.Chunk_End if end else Frame.Chunk))
    put_number(w, u64(s.id))
    put_number(w, from)
    put_u16(w, u16(size))
    for part in ring_parts(&s.out, from, size) { put_bytes(w, part) }
    if again {
        s.resend[0].from = to
        if s.resend[0].from == s.resend[0].to { ordered_remove(&s.resend, 0) }
        p.stats.bytes_resent += u64(size)
    } else {
        s.next = to
    }
    s.end_sent ||= end
    record_push(p, {kind = .Chunk, stream = s.id, offset = from, size = u16(size), end = end})
    return true
}

// The fate of a chunk, window or reset that went in a datagram.
@(private)
stream_resolve :: proc(e: ^Endpoint, p: ^Peer, r: Record, received: bool) {
    s := p.streams[r.stream]
    if s == nil { return }
    #partial switch r.kind {
    case .Reset:
        s.reset_due = !received
        if received { stream_release(e, p, s); return }
    case .Window:
        s.window_due ||= !received && !s.reset
    case .Chunk:
        if s.reset { return }
        to := r.offset+u64(r.size)
        if !received {
            // Another datagram may have brought some of them.
            from := max(r.offset, s.out.from)
            for i := ranges_find(&s.acked, from); i < len(s.acked) && s.acked[i].from < to; i += 1 {
                if s.acked[i].from > from && !ranges_add(&s.resend, from, s.acked[i].from) { p.starved = true }
                from = max(from, s.acked[i].to)
            }
            if from < to && !ranges_add(&s.resend, from, to) { p.starved = true }
            if r.end { s.end_sent = s.end_acked }
            // The end goes again with the bytes before it, or alone.
            break
        }
        s.end_acked ||= r.end
        if !p.closed { p.progress = e.now }
        if to > s.out.from {
            if !ranges_add(&s.acked, max(r.offset, s.out.from), to) || !ranges_remove(&s.resend, r.offset, to) { p.starved = true }
        }
        if len(s.acked) > 0 && s.acked[0].from == s.out.from {
            s.out.from = s.acked[0].to
            ordered_remove(&s.acked, 0)
        }
        if s.out.from == s.out.to && s.out_size > e.desc.stream_bytes {
            // Nothing waits: what it had grown is free for others.
            wipe(s.out.data, e.allocator)
            s.out.data = nil
            p.pool += s.out_size-e.desc.stream_bytes
            s.out_size = e.desc.stream_bytes
        }
        if s.wants_room && s.out_size-int(s.out.to-s.out.from) >= s.out_size/4 {
            s.wants_room = false
            stream_event(e, p, s)
        }
        stream_release(e, p, s)
        return
    }
    stream_ready(p, s)
}

@(private)
stream_event :: proc(e: ^Endpoint, p: ^Peer, s: ^Stream_State) {
    if s.event_update == e.updates { return }
    s.event_update = e.updates
    event_push(p, {kind = .Stream, stream = {peer_handle(p), s.id}})
}

// The stream a frame names, opening it and those before it that have not been heard of. gone: it
// was released. Not ok: the other end may not name it.
@(private)
stream_named :: proc(e: ^Endpoint, p: ^Peer, number: u64) -> (s: ^Stream_State, gone, ok: bool) {
    if number > u64(max(u32)) { return }
    id := u32(number)
    s = p.streams[id]
    if s != nil { return s, false, true }
    if p.state == .Ended { return nil, true, true }
    if id & 1 == stream_side(p, true) { return nil, true, id >> 1 < p.streams_opened }
    if id >> 1 < p.streams_heard { return nil, true, true }
    if id >> 1 >= p.streams_allowed { return }
    for p.streams_heard <= id >> 1 {
        s = stream_make(e, p, p.streams_heard << 1 | id & 1)
        if s == nil { p.starved = true; return }
        p.streams_heard += 1
        event_push(p, {kind = .Opened, stream = {peer_handle(p), s.id}})
    }
    return s, false, true
}

// False: the other end broke the rules, and the connection ends.
@(private)
stream_chunk_read :: proc(e: ^Endpoint, p: ^Peer, r: ^Reader, end: bool) -> bool {
    number, offset := take_number(r), take_number(r)
    bytes := take_bytes(r, int(take_u16(r)))
    if r.failed { return false }
    s, gone := stream_named(e, p, number) or_return
    if gone || s.reset { return true }
    to := offset+u64(len(bytes))
    if offset > s.into_limit || to > s.into_limit || to > s.into_end || end && s.into_end != max(u64) && to != s.into_end { return false }
    if len(s.received) > 0 && end && s.received[len(s.received)-1].to > to { return false }
    before := stream_readable_bytes(s)
    ended := end && s.into_end == max(u64)
    if end { s.into_end = to }
    // What was read already is not taken again.
    if to > s.into.from && len(bytes) > 0 {
        from := max(offset, s.into.from)
        gaps := len(s.received)
        if !ring_reserve(&s.into, max(to, s.into.to), e.allocator) || !ranges_add(&s.received, from, to) { p.starved = true; return false }
        ring_put(&s.into, from, bytes[from-offset:])
        s.into.to = max(to, s.into.to)
        p.gaps += len(s.received)-gaps
        if cap(s.received) > 64 && len(s.received) < cap(s.received)/4 { shrink(&s.received) }
        if p.closed { p.progress = e.now }
        // An honest sender leaves a gap for what it lost.
        if p.gaps > GAPS_MOST { return false }
    }
    if stream_readable_bytes(s) > before || ended && s.into.from == to { stream_event(e, p, s) }
    return true
}

@(private)
stream_window_read :: proc(e: ^Endpoint, p: ^Peer, r: ^Reader) -> bool {
    number, limit := take_number(r), take_number(r)
    if r.failed { return false }
    s, gone := stream_named(e, p, number) or_return
    if gone || s.reset { return true }
    s.limit = max(s.limit, limit)
    stream_ready(p, s)
    return true
}

@(private)
stream_reset_read :: proc(e: ^Endpoint, p: ^Peer, r: ^Reader) -> bool {
    number, code := take_number(r), take_number(r)
    if r.failed || code > u64(max(u32)) { return false }
    s, gone := stream_named(e, p, number) or_return
    if gone { return true }
    if !s.reset {
        event_push(p, {kind = .Reset, stream = {peer_handle(p), s.id}, code = u32(code)})
    }
    if !s.reset { p.gaps -= len(s.received) }
    s.reset, s.reset_due = true, false
    stream_release(e, p, s)
    return true
}
