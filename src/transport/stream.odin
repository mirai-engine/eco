package transport

import "base:runtime"
import "core:container/queue"
import "core:encoding/endian"
import "core:slice"

// A stream takes whole messages each way, reliable and in order. Each way has places, which are numbered from 0: a
// message of some size takes MESSAGE_HEAD more than that, starts where the one before ended, and a chunk says of
// which message it is, where that starts and which of its bytes it has. So chunks arrive in any order and a lost one
// is cut again to fit the next datagram. The head of a message goes with the first chunk of it, and is what an empty
// one consists of. Every place that was sent is in flight, waiting in resend, or acknowledged. One that was taken as
// lost and only late may be acknowledged while it is in flight again, but never waits in resend then.
//
// Both ends keep the places as they are, in a ring. In that of the head of a message is its size and which frame it
// goes in.
//
// The end that opened the connection opens streams 0, 2, 4... and the other 1, 3, 5...
Stream :: struct {
    connection: Connection,
    id: u32,
}

@(private) CHUNK_LEAST :: 64 // a shorter piece of a longer stretch waits for a datagram with room
@(private) RING_LEAST :: 4 << 10
// Stretches that arrived apart, of all streams of a connection: an honest sender leaves one for each
// chunk it lost of what is in flight, and one for the head of its message.
@(private) GAPS_MOST :: 2*SENT_WINDOW
@(private) MESSAGE_HEAD :: 64
@(private) CUT_TOO_LARGE :: 1
CUT_CANCELLED :: 2 // the least code that an application may give is the one after it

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

@(private)
ranges_add :: proc(ranges: ^Ranges, from, to: u64) {
    at := ranges_find(ranges, from)
    added := Range{from, to}
    end := at
    for end < len(ranges) && ranges[end].from <= to {
        added = {min(added.from, ranges[end].from), max(added.to, ranges[end].to)}
        end += 1
    }
    if end == at { inject_at(ranges, at, added); return }
    ranges[at] = added
    remove_range(ranges, at+1, end)
}

@(private)
ranges_remove :: proc(ranges: ^Ranges, from, to: u64) {
    at := ranges_find(ranges, from+1)
    if at < len(ranges) && ranges[at].from < from {
        old := ranges[at]
        if old.to > to { inject_at(ranges, at+1, Range{to, old.to}) }
        ranges[at].to = from
        at += 1
    }
    end := at
    for end < len(ranges) && ranges[end].to <= to { end += 1 }
    if end < len(ranges) && ranges[end].from < to { ranges[end].from = to }
    remove_range(ranges, at, end)
}

// The bytes from offset `from` to `to` of a stream, at their offset modulo the size, which grows to
// hold them.
@(private)
Ring :: struct {
    data: []u8,
    from, to: u64,
}

// Makes room for the bytes up to `to`.
@(private)
ring_reserve :: proc(r: ^Ring, to: u64, allocator: runtime.Allocator) {
    if int(to-r.from) > len(r.data) {
        size := max(len(r.data), RING_LEAST)
        for size < int(to-r.from) { size *= 2 }
        grown := Ring{data = make([]u8, size, allocator), from = r.from, to = r.to}
        at := r.from
        for part in ring_parts(r, r.from, int(r.to-r.from)) {
            ring_put(&grown, at, part)
            at += u64(len(part))
        }
        wipe(r.data, allocator)
        r^ = grown
    }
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
    starts: queue.Queue(u64), // of the messages in out, also of one that is there in part
    next, limit: u64,
    resend, acked: Ranges,
    finished, wants_room: bool,
    // Receiving. received: what is in into, which starts where the application reads, always at a message.
    into: Ring,
    window: int, // how much into may hold
    into_limit, into_end: u64, // max(u64) until the end is known
    received: Ranges,
    window_due, end_read: bool,
    window_time: f64,
    // A cut leaves nothing but its code, until the other end has it.
    reset, reset_due: bool,
    code: u32,
    event_update: u64, // the update that last reported it
}

@(private)
Message :: struct { start: u64, size: int, frame: Frame }

@(private)
message_end :: proc(m: Message) -> u64 { return m.start+MESSAGE_HEAD+u64(m.size) }

@(private)
head_put :: proc(r: ^Ring, m: Message) {
    head: [5]u8
    endian.unchecked_put_u32le(head[:], u32(m.size))
    head[4] = u8(m.frame)
    ring_put(r, m.start, head[:])
}

@(private)
head_get :: proc(r: ^Ring, start: u64) -> Message {
    head: [5]u8
    parts := ring_parts(r, start, len(head))
    copy(head[copy(head[:], parts[0]):], parts[1])
    return {start, int(endian.unchecked_get_u32le(head[:])), Frame(head[4])}
}

@(private)
stream_free :: proc(e: ^Endpoint, s: ^Stream_State) {
    stream_drop_data(e, s)
    free(s, e.allocator)
}

// Of a connection that nobody reads any more.
@(private)
streams_drop :: proc(p: ^Peer) {
    for _, s in p.streams { stream_free(p.endpoint, s) }
    clear(&p.streams)
    clear(&p.ready)
}

@(private)
stream_drop_data :: proc(e: ^Endpoint, s: ^Stream_State) {
    wipe(s.out.data, e.allocator)
    wipe(s.into.data, e.allocator)
    delete(s.resend)
    delete(s.acked)
    delete(s.received)
    queue.destroy(&s.starts)
    s.out, s.into, s.starts, s.resend, s.acked, s.received = {}, {}, {}, nil, nil, nil
}

// What the other end may send ahead: a message that only starts under it has room for its head too.
@(private)
stream_window :: proc(d: ^Endpoint_Desc) -> int { return d.stream_bytes-MESSAGE_HEAD }

@(private)
stream_make :: proc(e: ^Endpoint, p: ^Peer, id: u32) -> ^Stream_State {
    s := new(Stream_State, e.allocator)
    s.id, s.limit, s.window, s.out_size = id, p.limits.window, e.desc.stream_bytes, e.desc.stream_bytes
    s.into_limit, s.into_end, s.window_time = u64(stream_window(&e.desc)), max(u64), e.now
    s.starts.data.allocator = e.allocator
    s.resend.allocator, s.acked.allocator, s.received.allocator = e.allocator, e.allocator, e.allocator
    p.streams[id] = s
    return s
}

@(private)
stream_side :: #force_inline proc(p: ^Peer, ours: bool) -> u32 { return 0 if p.opened == ours else 1 }

stream_open :: proc(e: ^Endpoint, c: Connection) -> (Stream, Error) {
    p := peer_from(e, c)
    if p == nil || p.state != .Connected { return {}, .Gone }
    if p.streams_opened >= p.limits.streams || p.ours >= e.desc.max_streams { return {}, .Full }
    id := p.streams_opened << 1 | stream_side(p, true)
    stream_make(e, p, id)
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

// The largest message is that which with two heads takes stream_bytes. Full: nothing was written, and a Stream event tells when
// to try again. last: nothing more will be written, and the other end reads the end after this message.
stream_send_message :: proc(e: ^Endpoint, stream: Stream, bytes: []u8, last := false) -> Error {
    return stream_put(e, stream, bytes, .Last if last else .Chunk)
}

// Nothing more will be written. The other end reads the end after the last message.
stream_finish :: proc(e: ^Endpoint, stream: Stream) -> Error { return stream_put(e, stream, nil, .End) }

@(private)
stream_put :: proc(e: ^Endpoint, stream: Stream, bytes: []u8, frame: Frame) -> Error {
    p, s := stream_find(e, stream)
    if s == nil || s.finished || p.state != .Connected && (frame != .End || p.state != .Closing || p.closed) { return .Gone }
    size := MESSAGE_HEAD+len(bytes)
    if frame != .End {
        // The end always has room.
        if size+MESSAGE_HEAD > e.desc.stream_bytes { return .Too_Large }
        if size+MESSAGE_HEAD > stream_room(p, s, size+MESSAGE_HEAD) { s.wants_room = true; return .Full }
    }
    start := s.out.to
    ring_reserve(&s.out, start+u64(size), e.allocator)
    head_put(&s.out, {start, len(bytes), frame})
    ring_put(&s.out, start+MESSAGE_HEAD, bytes)
    s.out.to = start+u64(size)
    queue.append(&s.starts, start)
    s.finished = frame != .Chunk
    stream_ready(p, s)
    return nil
}

// Aborts both directions. What waits to go is dropped and the other end gets a Reset event.
stream_reset :: proc(e: ^Endpoint, stream: Stream, code: u32 = CUT_CANCELLED) -> Error {
    p, s := stream_find(e, stream)
    if s == nil || p.state == .Ended { return .Gone }
    stream_abort(e, p, s, code)
    return nil
}

@(private)
stream_abort :: proc(e: ^Endpoint, p: ^Peer, s: ^Stream_State, code: u32) {
    p.gaps -= len(s.received)
    stream_drop_data(e, s)
    s.reset, s.reset_due, s.code = true, true, code
    stream_ready(p, s)
}

// The next message once it is whole; without one a Stream event tells when there is. Too_Large: it does not fit in
// buffer and was not taken. end: the other end finished after the last message.
stream_read_message :: proc(e: ^Endpoint, stream: Stream, buffer: []u8) -> (message: []u8, ok, end: bool, err: Error) {
    p, s := stream_find(e, stream)
    if s == nil || s.end_read { return nil, false, false, stream_gone(e, stream) }
    m, there := stream_first(s)
    if there && m.frame != .End {
        if m.size > len(buffer) { return nil, false, false, .Too_Large }
        parts := ring_parts(&s.into, m.start+MESSAGE_HEAD, m.size)
        copy(buffer[copy(buffer, parts[0]):], parts[1])
        stream_consume(e, p, s, MESSAGE_HEAD+m.size)
        return buffer[:m.size], true, false, nil
    }
    if there { stream_consume(e, p, s, MESSAGE_HEAD) }
    if s.into.from == s.into_end {
        s.end_read, end = true, true
        stream_release(e, p, s)
    }
    return
}

// Bytes written that the other end has not confirmed, with the heads of their messages.
stream_unacknowledged :: proc(e: ^Endpoint, stream: Stream) -> int {
    _, s := stream_find(e, stream)
    return int(s.out.to-s.out.from) if s != nil else 0
}

// How many places from where the application reads arrived without a gap.
@(private)
stream_arrived :: proc(s: ^Stream_State) -> u64 {
    if len(s.received) == 0 || s.received[0].from != s.into.from { return 0 }
    return s.received[0].to-s.into.from
}

// The first message that was not read. whole: all of it is here.
@(private)
stream_first :: proc(s: ^Stream_State) -> (m: Message, whole: bool) {
    arrived := stream_arrived(s)
    if arrived < MESSAGE_HEAD { return }
    m = head_get(&s.into, s.into.from)
    return m, arrived >= MESSAGE_HEAD+u64(m.size)
}

@(private)
stream_whole :: proc(s: ^Stream_State) -> bool { _, whole := stream_first(s); return whole }

// The room for a message that is the next to be read, when it ends past what the other end may send. False: there is
// no room for one so large.
@(private)
stream_make_room :: proc(e: ^Endpoint, p: ^Peer, s: ^Stream_State) -> bool {
    m, whole := stream_first(s)
    if whole || stream_arrived(s) < MESSAGE_HEAD || message_end(m) <= s.into_limit { return true }
    for MESSAGE_HEAD+m.size > s.window-MESSAGE_HEAD { if !stream_grow(p, &s.window) { return false } }
    s.window_due = true
    stream_ready(p, s)
    return true
}

@(private)
stream_consume :: proc(e: ^Endpoint, p: ^Peer, s: ^Stream_State, count: int) {
    p.read_time = e.now
    s.into.from += u64(count)
    s.received[0].from = s.into.from
    if s.received[0].from == s.received[0].to { ordered_remove(&s.received, 0); p.gaps -= 1 }
    if s.into_limit >= s.into_end || p.state == .Ended { return }
    // The window goes in quarters, as a datagram for each read would tell little, and to a slow reader
    // each second: the writer has to see that somebody reads.
    freed := int(s.into.from+u64(s.window-MESSAGE_HEAD)-s.into_limit)
    if freed >= s.window/4 || e.now-s.window_time >= 1 {
        // Read at more than a quarter of it a round trip, the window may be what holds the writer back:
        // a loss alone keeps what follows it here for more than one.
        if f64(freed)*p.rtt >= f64(s.window/4)*(e.now-s.window_time) { _ = stream_grow(p, &s.window) }
        s.window_due = true
        stream_ready(p, s)
    }
    if !stream_make_room(e, p, s) { stream_too_large(e, p, s) }
}

@(private)
stream_too_large :: proc(e: ^Endpoint, p: ^Peer, s: ^Stream_State) {
    event_push(p, {kind = .Reset, stream = {peer_handle(p), s.id}, code = CUT_TOO_LARGE})
    stream_abort(e, p, s, CUT_TOO_LARGE)
}

// Gives the stream back once both directions ended.
@(private)
stream_release :: proc(e: ^Endpoint, p: ^Peer, s: ^Stream_State) {
    if !s.reset && !(s.finished && s.out.from == s.out.to && s.end_read) { return }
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

// Whether something that was never sent may go. A message that starts under the limit may say so: that asks for room.
@(private)
stream_wants_next :: proc(s: ^Stream_State) -> bool {
    if s.next == s.out.to { return false }
    return s.next < s.limit || s.next == s.limit && stream_message(s, s.next).start == s.next
}

@(private)
stream_wants :: proc(s: ^Stream_State) -> bool {
    if s.reset { return s.reset_due }
    return s.window_due || len(s.resend) > 0 || stream_wants_next(s)
}

// The message in out that has this place.
@(private)
stream_message :: proc(s: ^Stream_State, place: u64) -> Message {
    low, high := 0, queue.len(s.starts)
    for high-low > 1 {
        middle := (low+high)/2
        if queue.get(&s.starts, middle) <= place { low = middle } else { high = middle }
    }
    return head_get(&s.out, queue.get(&s.starts, low))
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

// Writes what the ready streams want while the datagram has room, which each fills in turn. small: only
// the streams that may pass a full window.
@(private)
streams_write :: proc(p: ^Peer, w: ^Writer, small: bool) {
    for turns := CHUNKS_MOST; turns > 0 && len(p.ready) > 0; turns -= 1 {
        s := p.ready[0]
        if !stream_wants(s) {
            ordered_remove(&p.ready, 0)
            s.queued = false
            continue
        }
        if small && !stream_small(s) || !stream_write_frames(p, s, w) { break }
        for stream_write_frames(p, s, w) {} // the rest of the datagram is of its turn
        ordered_remove(&p.ready, 0)
        s.queued = false
        if stream_wants(s) { s.queued = true; append(&p.ready, s) }
    }
}

@(private)
stream_write_frames :: proc(p: ^Peer, s: ^Stream_State, w: ^Writer) -> (wrote: bool) {
    HEADER :: 1+5+9+5+5+2 // the longest of a chunk
    if room(w) < HEADER || !stream_wants(s) { return false }
    if s.reset {
        put_u8(w, u8(Frame.Cut))
        put_number(w, u64(s.id))
        put_number(w, u64(s.code))
        s.reset_due = false
        record_push(p, {kind = .Cut, stream = s.id})
        return true
    }
    if s.window_due {
        s.into_limit = max(s.into_limit, s.into.from+u64(s.window-MESSAGE_HEAD))
        s.window_due, s.window_time = false, p.endpoint.now
        put_u8(w, u8(Frame.Grant))
        put_number(w, u64(s.id))
        put_number(w, s.into_limit)
        record_push(p, {kind = .Grant, stream = s.id})
        wrote = true
    }
    again := len(s.resend) > 0
    if !again && !stream_wants_next(s) || room(w) < HEADER { return }
    from := s.resend[0].from if again else s.next
    m := stream_message(s, from)
    // A chunk is of one message, and has its head whole when it starts there.
    first := max(from, m.start+MESSAGE_HEAD)
    to := min(message_end(m), s.resend[0].to if again else max(s.limit, first))
    size := min(int(to-first), room(w)-HEADER)
    if size < min(int(to-first), CHUNK_LEAST) { return }
    to = first+u64(size)
    put_u8(w, u8(m.frame))
    put_number(w, u64(s.id))
    put_number(w, m.start)
    put_number(w, u64(m.size))
    put_number(w, first-m.start-MESSAGE_HEAD)
    put_number(w, u64(size))
    for part in ring_parts(&s.out, first, size) { put_bytes(w, part) }
    if again {
        s.resend[0].from = to
        if s.resend[0].from == s.resend[0].to { ordered_remove(&s.resend, 0) }
        p.stats.bytes_resent += u64(size)
    } else {
        s.next = to
    }
    record_push(p, {kind = .Chunk, stream = s.id, offset = from, size = u16(to-from)})
    return true
}

// The fate of a chunk, grant or cut that went in a datagram.
@(private)
stream_resolve :: proc(e: ^Endpoint, p: ^Peer, r: Record, received: bool) {
    s := p.streams[r.stream]
    if s == nil { return }
    #partial switch r.kind {
    case .Cut:
        s.reset_due = !received
        if received { stream_release(e, p, s); return }
    case .Grant:
        s.window_due ||= !received && !s.reset
    case .Chunk:
        if s.reset { return }
        to := r.offset+u64(r.size)
        if !received {
            // Another datagram may have brought some of them.
            from := max(r.offset, s.out.from)
            for i := ranges_find(&s.acked, from); i < len(s.acked) && s.acked[i].from < to; i += 1 {
                if s.acked[i].from > from { ranges_add(&s.resend, from, s.acked[i].from) }
                from = max(from, s.acked[i].to)
            }
            if from < to { ranges_add(&s.resend, from, to) }
            break
        }
        p.progress = e.now if !p.closed else p.progress
        if to > s.out.from {
            ranges_add(&s.acked, max(r.offset, s.out.from), to)
            ranges_remove(&s.resend, r.offset, to)
        }
        if len(s.acked) > 0 && s.acked[0].from == s.out.from {
            // The head of a message that is there in part is still needed, to send the rest again.
            done := s.acked[0].to
            for queue.len(s.starts) > 0 {
                end := message_end(head_get(&s.out, queue.get(&s.starts, 0)))
                if end > done { break }
                s.out.from = end
                queue.pop_front(&s.starts)
            }
            s.acked[0].from = s.out.from
            if s.acked[0].from >= s.acked[0].to { ordered_remove(&s.acked, 0) }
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
        p.streams_heard += 1
        event_push(p, {kind = .Opened, stream = {peer_handle(p), s.id}})
    }
    return s, false, true
}

// False: the other end broke the rules, and the connection ends.
@(private)
stream_chunk_read :: proc(e: ^Endpoint, p: ^Peer, r: ^Reader, frame: Frame) -> bool {
    number, start, size, at, count := take_number(r), take_number(r), take_number(r), take_number(r), take_number(r)
    if r.failed || count > u64(len(r.rest)) || at > size || count > size-at || frame == .End && size > 0 { return false }
    bytes := take_bytes(r, int(count))
    s, gone := stream_named(e, p, number) or_return
    // What was read already is not taken again.
    if gone || s.reset || p.state == .Ended || start < s.into.from { return true }
    from := start+MESSAGE_HEAD+at
    if start > s.into_limit || count > 0 && from+count > s.into_limit { return false }
    if size > u64(max(i32)) { stream_too_large(e, p, s); return true }
    m := Message{start, int(size), frame}
    end := message_end(m)
    if end > s.into_end || s.into_end != max(u64) && (frame == .Chunk) != (end < s.into_end) { return false }
    if frame != .Chunk && s.into_end == max(u64) {
        if len(s.received) > 0 && s.received[len(s.received)-1].to > end { return false }
        s.into_end = end
    }
    before := stream_whole(s)
    gaps := len(s.received)
    ring_reserve(&s.into, max(s.into.to, start+MESSAGE_HEAD, from+count), e.allocator)
    if i := ranges_find(&s.received, start+1); i < len(s.received) && s.received[i].from <= start {
        if head_get(&s.into, start) != m { return false }
    } else {
        head_put(&s.into, m)
        ranges_add(&s.received, start, start+MESSAGE_HEAD)
    }
    ring_put(&s.into, from, bytes)
    if count > 0 { ranges_add(&s.received, from, from+count) }
    s.into.to = max(s.into.to, start+MESSAGE_HEAD, from+count)
    p.gaps += len(s.received)-gaps
    if cap(s.received) > 64 && len(s.received) < cap(s.received)/4 { shrink(&s.received) }
    // An honest sender leaves a gap for what it lost.
    if p.gaps > GAPS_MOST { return false }
    if !before && stream_whole(s) { stream_event(e, p, s) }
    else if !stream_make_room(e, p, s) { stream_too_large(e, p, s) }
    return true
}

@(private)
stream_grant_read :: proc(e: ^Endpoint, p: ^Peer, r: ^Reader) -> bool {
    number, limit := take_number(r), take_number(r)
    if r.failed { return false }
    s, gone := stream_named(e, p, number) or_return
    if gone || s.reset { return true }
    s.limit = max(s.limit, limit)
    stream_ready(p, s)
    return true
}

@(private)
stream_cut_read :: proc(e: ^Endpoint, p: ^Peer, r: ^Reader) -> bool {
    number, code := take_number(r), take_number(r)
    if r.failed { return false }
    s, gone := stream_named(e, p, number) or_return
    if gone { return true }
    if !s.reset {
        event_push(p, {kind = .Reset, stream = {peer_handle(p), s.id}, code = u32(min(code, u64(max(u32))))})
        p.gaps -= len(s.received)
    }
    s.reset, s.reset_due = true, false
    stream_release(e, p, s)
    return true
}
