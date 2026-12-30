package transport

import "core:container/queue"
import "core:crypto"
import "core:encoding/endian"

// One end of a connection, which is its two ConnIDs and not an address. An authentic datagram that is newer than
// all others and comes from elsewhere moves it there at once. That proves little, as anybody can copy a datagram,
// so the new address gets a Challenge, and at most three times the bytes that came from it until the Echo is back.
// When none comes, the connection returns to the last address that was proven. Of a relay the old address is worth
// less than any direct one: see relay.odin.
//
// An end that acknowledges what it never saw would make the other send ever faster, to wherever that
// goes. So now and then a counter is skipped, and who acknowledges it ends the connection: RFC 9000, 21.4.

@(private) RECORD_WINDOW :: SENT_WINDOW-256 // past this only acknowledgements and probes go
@(private) ACK_DELAY :: 0.025
@(private) ACK_EVERY :: 2 // datagrams after which an acknowledgement does not wait
@(private) PROBE_LONGEST :: 1.0
@(private) MOVED_PROBES :: 2 // with which the coordinator is asked where the other end is now
@(private) PROOF_SECONDS :: 1.0 // and some round trips, for the Echo of a new address
@(private) PATH_LEAST :: 96 // bytes that may go to an address, under which nothing does
@(private) CLOSE_SECONDS :: 3.0 // for the Close to be acknowledged
@(private) QUIET :: 0.5
@(private) QUIET_GROWTH :: 4
@(private) BUSY_QUIET :: 2.0 // the longest silence while a stream is open
@(private) PACE_BURST :: 1.0/60 // seconds of the rate a connection may send at once
@(private) NOTHING :: max(u64)
@(private) SKIP_FIRST :: 64 // datagrams within which the first counter is skipped, and then twice as many
@(private) SKIP_MOST :: SENT_WINDOW // each time, up to these
@(private) MESSAGE_QUEUE :: 64 << 10

MESSAGE_BYTES :: 1024 // the largest message outside a stream
CHANNELS :: 16
@(private) CHUNKS_MOST :: 32 // that this end puts in a datagram

// Confirming: at the accepting end, until something under the keys comes. Closing: nothing more is accepted to send,
// and what was still goes. Ended: the application has the outcome and may read what arrived.
@(private) Peer_State :: enum u8 { Connecting, Confirming, Connected, Closing, Ended }
@(private) Record_Kind :: enum u8 { Chunk, Grant, Cut, Streams, Addresses, Challenge, Close }

// What a datagram carried that must arrive.
@(private)
Record :: struct {
    kind: Record_Kind,
    size: u16, // of the places of the stream that a chunk takes
    stream: u32,
    offset: u64,
}

// Quiet: only an acknowledgement, which nobody waits for.
// Skipped: no datagram had this counter.
@(private) Sent_State :: enum u8 { Flight, Acked, Lost, Quiet, Skipped }

@(private)
Sent :: struct {
    time: f64,
    known: u64, // once it is acknowledged, no acknowledgement needs to cover the datagrams before this
    first: u64, // its records
    count, bytes: u16,
    state: Sent_State,
    rate: Rate_Mark,
}

@(private)
Limits :: struct { window: u64, streams: u32 }

@(private)
Peer :: struct {
    endpoint: ^Endpoint,
    state: Peer_State,
    opened: bool, // by this end
    index, generation: u32,
    id, remote: u64, // the ConnID at this end and at the other
    key: Key,
    address: Address,
    // Until the Echo of token comes back from address, since when, and what came from there and went.
    proven: bool,
    token: u64,
    moved: f64,
    path_received, path_sent: int,
    before: Address, // the last that was proven
    side: struct { address: Address, token: u64, since: f64 }, // a direct one that is being proven beside a relay
    direct: f64, // when something came from address last
    echo: u64, // of the last Challenge, which waits to go back
    echo_due, challenge_due: bool,
    secure: Secure,
    handshake: ^Handshake, // until confirmed
    stats: Connection_Stats,

    // Receiving
    heard: bool,
    newest: u64,
    bits: Arrivals,
    newest_time, last_receive: f64,
    // Of what came late, the oldest that the datagrams from late_from on cover, and the same for
    // those that came after: both until the other end has one that does.
    late_oldest, late_next: u64,
    late_from, late_next_from: u64,
    ack_known: u64,
    ack_count: int,
    ack_since: f64, // when the oldest datagram that waits for an acknowledgement came
    ack_now: bool,
    sequenced: [CHANNELS]u64, // one past the datagram of the last message delivered

    // Sending
    counter, tail: u64, // the next datagram, and the oldest not settled
    skip: u64, // the next counter that no datagram gets
    kept: u64, // the oldest whose records are there
    largest_acked: u64,
    acked_any: bool,
    sent: ^[SENT_WINDOW]Sent, // once the other end proved itself
    records: queue.Queue(Record),
    records_from: u64, // the number of the first one
    in_flight: int,
    last_send, last_asked: f64, // any datagram, and one that asks for an acknowledgement
    last_probe: f64,
    asked_since: f64, // the first of those after the last datagram received
    quiet: f64, // seconds of silence before the next question
    probes: uint,
    ping: bool,
    tokens, token_time: f64,
    rtt, rtt_variance, latest_rtt, reorder: f64,
    congestion: Congestion,

    messages: [dynamic]u8,

    streams: map[u32]^Stream_State,
    ready: [dynamic]^Stream_State,
    limits: Limits, // the other end's; streams grows as it releases them
    streams_opened, streams_heard, streams_allowed, streams_released: u32,
    streams_due: bool,
    ours: int, // of the open ones
    pool: int, // bytes that streams may still grow by
    gaps: int, // of all streams: stretches that arrived apart

    code: u32,
    closed, closed_there: bool, // each end said its Close
    close_due, close_acked: bool, // of this end's
    progress: f64, // when a byte of this end was last acknowledged
    lingers: bool, // ended, and a Close is on its way or may come again
    void: bool,    // the application gave it up: its handle is no more
    ended, read_time: f64,

    advertised, announced: Address_List, // of this end, and of the other
    addresses_due: bool,
    coordinator: Connection, // that introduced the two, should there be one
    relay_rate: f64, // that this one, a coordinator, allows a pair each way; zero: it relays nothing
    upgrade_at: f64, // the next try to leave the relay
    introduces: bool, // the application chose it as a coordinator
    announces: bool,  // it chose this end as one
    introductions: [INTRODUCTIONS]Introduction, // that it asked for last
    asks, asked: Bucket, // introductions that it may ask for, and that others may ask for with it
}

@(private)
peer_free :: proc(p: ^Peer) {
    e := p.endpoint
    e.slots[p.index].peer = nil
    delete_key(&e.ids, p.id)
    for _, s in p.streams { stream_free(e, s) }
    delete(p.streams)
    delete(p.ready)
    queue.destroy(&p.records)
    messages_free(p)
    free(p.sent, e.allocator)
    handshake_free(p)
    crypto.zero_explicit(&p.secure, size_of(Secure))
    free(p, e.allocator)
}

@(private)
event_push :: proc(p: ^Peer, event: Event) {
    event := event
    event.connection = peer_handle(p)
    append(&p.endpoint.events, event)
}

@(private)
record_push :: proc(p: ^Peer, record: Record) { queue.append(&p.records, record) }

// Who receives a Close is done at once, whatever is on its way. So an end that leaves in order says it only when all
// that its application wrote is acknowledged, and repeats it until it is acknowledged too.
@(private)
peer_leave :: proc(p: ^Peer) {
    if p.state != .Connected { return }
    p.state, p.progress = .Closing, p.endpoint.now
    peer_close_when_drained(p)
}

@(private)
peer_close :: proc(p: ^Peer) { p.closed, p.close_due, p.progress = true, true, p.endpoint.now }

@(private)
peer_close_when_drained :: proc(p: ^Peer) { if !p.closed && peer_drained(p) && len(p.messages) == 0 { peer_close(p) } }

// All that the application wrote is acknowledged.
@(private)
peer_drained :: proc(p: ^Peer) -> bool {
    for _, s in p.streams { if s.reset || s.out.from != s.out.to { return false } }
    return true
}

// The connection is over, and this is its outcome. The application may still read what arrived.
@(private)
peer_drop :: proc(p: ^Peer, reason: Disconnect_Reason, code: u32 = 0) {
    connected := p.state == .Connected || p.state == .Closing
    event_push(p, {kind = .Disconnected, reason = reason, code = code, delivered = connected && peer_drained(p)})
    if connected { peer_end(p) } else { peer_free(p) }
}

// It lingers while one of the two may still have to hear that it is over.
@(private)
peer_end :: proc(p: ^Peer) {
    p.state, p.ended, p.read_time = .Ended, p.endpoint.now, p.endpoint.now
    p.lingers = p.closed && !p.close_acked || p.closed_there
}

// Ends a connection that has failed already.
@(private)
peer_fail :: proc(p: ^Peer, reason: Disconnect_Reason) {
    peer_close(p)
    peer_drop(p, reason)
}

// Twice, from an end that will not be there to repeat it.
@(private)
close_send :: proc(p: ^Peer) {
    for _ in 0..<2 {
        if p.counter-p.tail >= SENT_WINDOW-1 || path_room(p) < PATH_LEAST { break }
        w := datagram_begin(p)
        put_u8(&w, u8(Frame.Close))
        put_number(&w, u64(p.code))
        datagram_send(p, &w, true)
    }
}

// Whether the application can still read something of a connection that ended.
@(private)
peer_unread :: proc(p: ^Peer) -> bool {
    if p.void { return false }
    for _, s in p.streams {
        if !s.reset && !s.end_read && (stream_whole(s) || s.into.from == s.into_end) { return true }
    }
    return false
}

// Everything that waits on the clock. False when there is nothing more to send for this peer.
@(private)
peer_service :: proc(p: ^Peer) -> bool {
    e := p.endpoint
    now := e.now
    switch p.state {
    case .Connecting, .Confirming: return handshake_service(p)
    case .Connected:
    case .Closing:
        // Once closed all is there, whether or not the other end is heard to know that it is over.
        if p.closed && now-p.progress >= CLOSE_SECONDS { p.close_acked = true }
        if p.close_acked { peer_drop(p, .Closed, p.code); return true }
        peer_close_when_drained(p)
        if now-p.progress >= e.desc.timeout { peer_fail(p, .Incomplete) }
    case .Ended:
        p.lingers &&= !p.close_acked && now-p.ended < CLOSE_SECONDS
        if !p.lingers {
            unread := peer_unread(p)
            if unread && now-p.read_time < e.desc.timeout { return false }
            if unread { e.slots[p.index].expired = p.generation }
            peer_free(p)
            return false
        }
    }
    if p.state != .Ended && peer_waits(p) && now-p.asked_since >= e.desc.timeout { peer_fail(p, .Timeout) }
    if !p.proven && p.before.kind != .None && now >= proof_end(p) { p.address, p.proven, p.challenge_due = p.before, true, false }
    settle(p)
    return true
}

// When a new address that did not answer its Challenge is given up.
@(private)
proof_end :: proc(p: ^Peer) -> f64 { return p.moved+PROOF_SECONDS+3*probe_wait(p) }

// How many bytes may go to where the other end is said to be.
@(private)
path_room :: proc(p: ^Peer) -> int { return PACKET_BYTES if p.proven else min(PACKET_BYTES, 3*p.path_received-p.path_sent) }

// Whether the other end owes an answer, since asked_since.
@(private)
peer_waits :: proc(p: ^Peer) -> bool { return p.in_flight > 0 && p.asked_since > p.last_receive }

// When a silent connection asks whether the other end is there. A path that carried data until now is
// asked soon, for an address may have changed, and then less and less. The end that opened the
// connection asks first.
@(private)
quiet_due :: proc(p: ^Peer) -> f64 {
    wait := min(p.quiet, BUSY_QUIET if len(p.streams) > 0 else p.endpoint.desc.keepalive)
    return max(p.last_send, p.last_receive)+(wait if p.opened else wait*1.25)
}

// The next time peer_service or peer_send has something to do.
@(private)
peer_due :: proc(p: ^Peer) -> f64 {
    e := p.endpoint
    due := max(f64)
    switch p.state {
    case .Connecting, .Confirming: return handshake_due(p)
    case .Ended:
        if !p.lingers { return p.read_time+e.desc.timeout if peer_unread(p) else 0 }
        due = p.ended+CLOSE_SECONDS
    case .Closing: due = 0 if p.close_acked else p.progress+(CLOSE_SECONDS if p.closed else e.desc.timeout)
    case .Connected:
    }
    if p.state != .Ended {
        due = min(due, upgrade_due(p))
        if p.in_flight == 0 { due = min(due, quiet_due(p)) }
    }
    if !p.proven && p.before.kind != .None { due = min(due, proof_end(p)) }
    if p.ack_count > 0 { due = min(due, p.ack_since+ACK_DELAY) }
    if p.in_flight > 0 {
        due = min(due, probe_due(p))
        if peer_waits(p) && p.state != .Ended { due = min(due, p.asked_since+e.desc.timeout) }
        if p.acked_any && p.largest_acked > p.tail { due = min(due, p.sent[p.tail%SENT_WINDOW].time+loss_delay(p)) }
    }
    // With less, what comes from the new address makes room, and an update.
    if path_room(p) < PACKET_BYTES { return max(due, e.now+0.001) }
    if p.ping && p.counter-p.tail < SENT_WINDOW-1 { return 0 }
    if peer_wants(p, window_full(p)) && p.counter-p.tail < RECORD_WINDOW {
        due = min(due, p.token_time+max(0, -p.tokens)/pace(p))
    }
    return due
}

@(private)
window_full :: proc(p: ^Peer) -> bool { return f64(p.in_flight+PACKET_BYTES) > p.congestion.window }

@(private)
peer_wants :: proc(p: ^Peer, small: bool) -> bool {
    if p.close_due { return true }
    if p.state == .Ended { return false }
    if p.challenge_due || p.echo_due || p.streams_due || p.addresses_due || len(p.messages) > 0 { return true }
    return len(p.ready) > 0 && (!small || stream_small(p.ready[0]))
}

@(private)
probe_wait :: proc(p: ^Peer) -> f64 { return p.rtt+max(4*p.rtt_variance, 0.001)+ACK_DELAY if p.rtt > 0 else 0.2 }

@(private)
probe_due :: proc(p: ^Peer) -> f64 {
    wait := probe_wait(p)
    // Once something was heard after the last question, the path is back.
    if !peer_waits(p) { return p.last_asked+wait }
    // What is sent in vain does not put off the next probe. The second follows as soon as the first.
    return max(p.asked_since, p.last_probe)+min(wait*f64(uint(1) << uint(clamp(int(p.probes)-1, 0, 10))), PROBE_LONGEST)
}

@(private)
peer_send :: proc(p: ^Peer) {
    e := p.endpoint
    now := e.now
    if p.state == .Connecting || p.state == .Confirming { return }
    rate := pace(p)
    p.tokens = min(p.tokens+(now-p.token_time)*rate, max(rate*PACE_BURST, 2*PACKET_BYTES))
    p.token_time = now
    if p.in_flight > 0 && now >= probe_due(p) {
        p.ping, p.last_probe = true, now
        p.probes += 1
        p.challenge_due ||= !p.proven
        if p.state == .Ended { p.close_due ||= p.closed && !p.close_acked }
        else if p.probes >= MOVED_PROBES { reconnect_ask(p) }
    }
    if p.state != .Ended {
        if p.in_flight == 0 && now >= quiet_due(p) {
            p.ping = true
            p.quiet = min(p.quiet*QUIET_GROWTH, e.desc.keepalive)
        }
        if now >= upgrade_due(p) { p.upgrade_at = now+RELAY_UPGRADE; reconnect_ask(p) }
    }
    for p.counter-p.tail < SENT_WINDOW-1 && path_room(p) >= PATH_LEAST {
        full := window_full(p)
        wants := peer_wants(p, full) && p.tokens > 0 && p.counter-p.tail < RECORD_WINDOW
        ack := p.ack_now || p.ack_count >= ACK_EVERY || p.ack_count > 0 && now-p.ack_since >= ACK_DELAY
        if !wants && !p.ping && !ack { break }
        w := datagram_begin(p)
        asks := p.ping
        if p.ping { put_u8(&w, u8(Frame.Ping)) }
        if wants {
            header := w.used
            frames_write(p, &w, full)
            if w.used > header { asks, p.quiet = true, QUIET }
        }
        if !asks && !ack { break } // the datagram had no room or nothing to say after all
        p.ping = false
        datagram_send(p, &w, !asks)
        if !asks { break }
    }
    if !peer_wants(p, false) { congestion_idle(p) }
}

// The acknowledgement goes first, when there is one to give. What this writes until datagram_send is the datagram.
@(private)
datagram_begin :: proc(p: ^Peer, acknowledges := true) -> (w: Writer) {
    out := outgoing(p.endpoint)
    header_write(out, p.remote, .Data, p.counter)
    w.buffer = out[HEADER_BYTES:max(path_room(p), PATH_LEAST)-TAG_BYTES]
    sent := &p.sent[p.counter%SENT_WINDOW]
    sent^ = {first = p.records_from+u64(queue.len(p.records))}
    if !acknowledges || p.ack_count == 0 && !p.ack_now { return }
    put_u8(&w, u8(Frame.Ack))
    put_number(&w, p.newest)
    put_number(&w, u64(max(p.endpoint.now-p.newest_time, 0)*1e6))
    from := max(min(p.ack_known, p.late_oldest, p.late_next), 1)
    count := int(min(p.newest-from, ACK_WINDOW)) if p.newest > from else 0
    // The largest message still fits after it.
    budget := max(min(ACK_BYTES, room(&w)-(MESSAGE_BYTES+4 if room(&w) > MESSAGE_BYTES+100 && len(p.messages) > 0 else 24)), 4)
    runs_write(&w, &p.bits, count, budget)
    sent.known = p.newest+1
    return
}

@(private)
datagram_send :: proc(p: ^Peer, w: ^Writer, quiet: bool, to := Address{}) {
    e := p.endpoint
    out := outgoing(e)
    end := HEADER_BYTES+w.used
    secure_seal(&p.secure, p.counter, out[:HEADER_BYTES], out[HEADER_BYTES:end], out[end:][:TAG_BYTES])
    size := end+TAG_BYTES
    sent := &p.sent[p.counter%SENT_WINDOW]
    sent.time, sent.bytes = e.now, u16(size)
    sent.count = u16(p.records_from+u64(queue.len(p.records))-sent.first)
    sent.state = .Quiet if quiet else .Flight
    if !quiet {
        congestion_sent(p, sent)
        p.in_flight += size
        p.tokens -= f64(size)
        p.last_asked = e.now
        if p.asked_since <= p.last_receive { p.asked_since = e.now }
    }
    p.counter += 1
    if sent.known > 0 { p.ack_count, p.ack_now = 0, false }
    p.stats.packets_sent += 1
    p.stats.bytes_sent += u64(size)
    if to.kind == .None { p.last_send = e.now; p.path_sent += size }
    transport_send(e, to if to.kind != .None else p.address, size)
    // Not while little is in flight: the gap looks like a loss, which the other end tells at once.
    if p.counter >= p.skip && p.in_flight > 2*PACKET_BYTES && p.counter-p.tail < RECORD_WINDOW {
        p.sent[p.counter%SENT_WINDOW] = {first = p.records_from+u64(queue.len(p.records)), state = .Skipped}
        p.counter += 1
        p.skip = skip_next(p.counter)
    }
}

@(private)
skip_next :: proc(counter: u64) -> u64 {
    pick: u64
    crypto.rand_bytes(([^]u8)(&pick)[:8])
    return counter+1+pick%clamp(counter, SKIP_FIRST, SKIP_MOST)
}

// One frame, for an address that is not that of the connection. Nothing waits for its acknowledgement.
@(private)
aside_send :: proc(p: ^Peer, to: Address, frame: Frame, token: u64 = 0) {
    if p.counter-p.tail >= SENT_WINDOW-1 { return }
    w := datagram_begin(p, false)
    put_u8(&w, u8(frame))
    if frame != .Ping { put_u64(&w, token) }
    datagram_send(p, &w, true, to)
}
@(private) ASIDE_BYTES :: HEADER_BYTES+1+size_of(u64)+TAG_BYTES
#assert(2*ASIDE_BYTES <= 3*(HEADER_BYTES+1+TAG_BYTES)) // a Challenge and an Echo, for the least datagram

@(private)
token_make :: proc() -> (token: u64) { crypto.rand_bytes(([^]u8)(&token)[:8]); return }

// The other end is at another address, of whose path nothing is known. proven: it answered from there already.
@(private)
peer_moves :: proc(p: ^Peer, to: Address, size: int, proven: bool) {
    now := p.endpoint.now
    before := p.address if p.proven else p.before
    p.address, p.proven, p.challenge_due, p.side = to, proven || to == before, false, {}
    p.direct, p.upgrade_at = now, now+RELAY_FIRST_UPGRADE
    if !p.proven {
        p.before, p.moved, p.token, p.challenge_due = before, now, token_make(), true
        p.path_received, p.path_sent = size, 0
    }
    congestion_restart(p)
    flight_lost(p) // what went to the old address
}

@(private)
frames_write :: proc(p: ^Peer, w: ^Writer, small: bool) {
    e := p.endpoint
    if p.close_due && room(w) >= 6 {
        p.close_due = false
        put_u8(w, u8(Frame.Close))
        put_number(w, u64(p.code))
        record_push(p, {kind = .Close})
    }
    if p.state == .Ended { return }
    if p.challenge_due && room(w) >= 9 {
        p.challenge_due = false
        put_u8(w, u8(Frame.Challenge))
        put_u64(w, p.token)
        record_push(p, {kind = .Challenge})
    }
    if p.echo_due && room(w) >= 9 {
        p.echo_due = false
        put_u8(w, u8(Frame.Echo))
        put_u64(w, p.echo)
    }
    if p.streams_due && room(w) >= 6 {
        p.streams_due = false
        p.streams_allowed = u32(e.desc.max_streams)+p.streams_released
        put_u8(w, u8(Frame.Streams))
        put_number(w, u64(p.streams_allowed))
        record_push(p, {kind = .Streams})
    }
    if p.addresses_due && room(w) >= 2+len(p.advertised.items)*ADDRESS_BYTES {
        p.addresses_due = false
        put_u8(w, u8(Frame.Addresses))
        put_addresses(w, &p.advertised)
        record_push(p, {kind = .Addresses})
    }
    messages_write(p, w)
    streams_write(p, w, small)
}

@(private)
data_receive :: proc(e: ^Endpoint, bytes: []u8, from: Address) {
    p := e.ids[endian.unchecked_get_u64le(bytes)]
    if len(bytes) < HEADER_BYTES+1+TAG_BYTES || p == nil || p.state == .Connecting || p.state == .Ended && !p.lingers {
        e.stats.invalid += 1
        return
    }
    counter := endian.unchecked_get_u64le(bytes[8:]) >> 8
    newest := counter > p.newest
    if counter == 0 || !newest && (p.newest-counter > ACK_WINDOW || counter == p.newest || arrived(&p.bits, p.newest-counter)) {
        p.stats.packets_repeated += 1
        return
    }
    end := len(bytes)-TAG_BYTES
    body := bytes[HEADER_BYTES:end]
    if !secure_open(&p.secure, counter, bytes[:HEADER_BYTES], body, bytes[end:]) { e.stats.invalid += 1; return }
    // Whoever holds the keys got them where the Welcome went, so that address is proven.
    if p.state == .Confirming && !handshake_complete(p) { return }
    p.stats.packets_received += 1
    p.stats.bytes_received += u64(len(bytes))
    checks := false
    if from == p.address { p.direct = e.now; p.path_received += len(bytes) }
    else if newest {
        // A direct address takes the place of a relay once it is proven, and what comes by the relay does not lead
        // back while something comes by the direct one.
        if p.address.kind == .Relay && from.kind != .Relay { checks = p.side.address != from || e.now-p.side.since >= 0.5 }
        else if from.kind != .Relay || e.now-p.direct > RELAY_HOLD { peer_moves(p, from, len(bytes), false) }
    }
    if checks {
        p.side = {from, token_make(), e.now}
        aside_send(p, from, .Challenge, p.side.token)
    }
    if !body_receive(p, body, counter, from) && p.state != .Ended { peer_fail(p, .Protocol_Error) }
}

// False: it cannot be parsed or breaks the rules. The connection may have ended when it returns true.
@(private)
body_receive :: proc(p: ^Peer, body: []u8, counter: u64, from: Address) -> bool {
    e := p.endpoint
    now := e.now
    behind := u64(0) if counter > p.newest else p.newest-counter
    gap := false
    if behind == 0 {
        shift := counter-p.newest
        if p.newest > 0 { arrivals_advance(&p.bits, shift) }
        gap = shift > 1 && p.newest > 0
        p.newest, p.newest_time = counter, now
    } else {
        arrivals_mark(&p.bits, behind)
    }
    silent := now-p.last_receive >= QUIET
    p.last_receive = now
    if p.probes >= MOVED_PROBES { flight_lost(p) }
    r := Reader{rest = body}
    asks, says, closed, challenged := false, false, false, false
    echo, code: u64
    introductions := 0
    for len(r.rest) > 0 {
        frame := Frame(take_u8(&r))
        if frame != .Ack { says ||= frame != .Ping; asks = true }
        switch frame {
        case .Ack: ack_receive(p, &r) or_return
        case .Ping:
        case .Chunk, .Last, .End: stream_chunk_read(e, p, &r, frame) or_return
        case .Grant: stream_grant_read(e, p, &r) or_return
        case .Cut: stream_cut_read(e, p, &r) or_return
        case .Streams:
            // Streams freed at the other end.
            count := take_number(&r)
            if r.failed { return false }
            p.limits.streams = max(p.limits.streams, u32(min(count, 1 << 31)))
        case .Challenge: echo, challenged = take_u64(&r), true // only the last one is answered
        case .Echo:
            token := take_u64(&r)
            if r.failed { return false }
            if !p.proven && from == p.address && token == p.token { p.proven, p.challenge_due = true, false }
            if p.side.address.kind != .None && from == p.side.address && token == p.side.token { peer_moves(p, from, 0, true) }
        case .Unreliable, .Sequenced:
            channel, size := take_u8(&r), take_number(&r)
            if channel >= CHANNELS || size > MESSAGE_BYTES { return false }
            bytes := take_bytes(&r, int(size))
            if r.failed { return false }
            if frame == .Sequenced {
                if counter < p.sequenced[channel] { continue }
                p.sequenced[channel] = counter
            }
            if p.state != .Ended { event_push(p, {kind = .Message, channel = channel, data = bytes}) }
        case .Addresses:
            take_addresses(&r, &p.announced) or_return
            p.announces = true
        case .Introduce, .Agree:
            key: Key
            copy(key[:], take_bytes(&r, KEY_BYTES))
            if r.failed { return false }
            introductions += 1
            if introductions > INTRODUCTIONS { continue } // an honest end has no use for so many at once
            if frame == .Introduce { introduce(p, key) } else { agreed(p, key) }
        case .Introduced: introduced(p, &r) or_return
        case .Close: code, closed = take_number(&r), true
        case: return false
        }
    }
    if r.failed { return false }
    if challenged {
        // It goes back the way it came.
        if from != p.address { aside_send(p, from, .Echo, echo) }
        else {
            // The other end sees this one at a new address: it moved, which it does not see itself.
            if echo != p.echo { congestion_restart(p) }
            p.echo, p.echo_due = echo, true
        }
    }
    if says { p.quiet = QUIET }
    else if asks {
        // Only a question. One end asks for both, and after a silence it is answered before it asks again.
        // During a transfer the answer takes its time, as the rate is measured by it.
        p.quiet = min(p.quiet*QUIET_GROWTH, e.desc.keepalive)
        p.ack_now ||= silent
    }
    // Of a connection that ended nothing more is taken, and so nothing acknowledged but its end.
    if asks && (p.state != .Ended || closed) {
        if p.ack_count == 0 { p.ack_since = now }
        p.ack_count += 1
        // The other end finds a loss sooner when it hears at once of the gap. But an acknowledgement alone is
        // never answered with another, or two ends on a path that reorders go on without end: RFC 9000, 13.2.1.
        p.ack_now ||= gap || behind > 0 || closed
    }
    if behind > 0 {
        if p.late_oldest == NOTHING {
            p.late_oldest, p.late_from = counter, p.counter
        } else {
            p.late_next, p.late_next_from = min(p.late_next, counter), p.counter
        }
    }
    if closed && p.state != .Ended {
        p.closed_there = true
        peer_drop(p, .Closed, u32(min(code, u64(max(u32)))))
    }
    return true
}

// Every datagram it says arrived. False: it names one that was never sent, or cannot be parsed.
@(private)
ack_receive :: proc(p: ^Peer, r: ^Reader) -> bool {
    now := p.endpoint.now
    newest, waited := take_number(r), take_number(r)
    if r.failed || newest >= p.counter { return false }
    bits, count := runs_read(r, newest) or_return
    delay := min(f64(waited)*1e-6, ACK_DELAY)
    round: Rate_Round
    for behind in 0..=count {
        n := newest-behind
        if p.counter-n >= SENT_WINDOW { break }
        if behind > 0 && !arrived(&bits, behind) { continue }
        sent := &p.sent[n%SENT_WINDOW]
        was := sent.state
        if was == .Acked { continue }
        if was == .Skipped { return false }
        sent.state = .Acked
        p.ack_known = max(p.ack_known, sent.known)
        for p.late_oldest != NOTHING && n >= p.late_from {
            p.late_oldest, p.late_from, p.late_next = p.late_next, p.late_next_from, NOTHING
        }
        if was == .Quiet { continue }
        if behind == 0 { rtt_sample(p, max(now-sent.time, 1e-6), delay) }
        if was == .Lost {
            // It was only late. The window grows to what it needed, so the next is not taken as lost.
            p.stats.packets_lost -= 1
            p.reorder = min(max(p.reorder, 1.25*(now-sent.time-max(p.rtt, p.latest_rtt))), 1)
            records_resolve(p, sent, true)
            continue
        }
        p.largest_acked = max(p.largest_acked, n)
        p.acked_any, p.probes = true, 0
        resolve(p, sent, true)
        congestion_acked(p, sent, &round)
    }
    settle(p)
    congestion_round(p, &round)
    return true
}

// The other end may have waited longer than it needed to, or count from before the datagram came: the shortest round
// trip, which the rate is measured by, is taken as it was seen here.
@(private)
rtt_sample :: proc(p: ^Peer, seen, delay: f64) {
    sample := seen-delay if p.rtt > 0 && seen > delay else seen
    p.latest_rtt = sample
    if p.rtt == 0 {
        p.rtt, p.rtt_variance = sample, sample/2
    } else {
        p.rtt_variance += (abs(sample-p.rtt)-p.rtt_variance)/4
        p.rtt += (sample-p.rtt)/8
    }
    congestion_rtt(p, seen)
}

// How long a datagram may be out before it is lost, once one sent after it was acknowledged: a
// round trip and what its variation and the reordering seen explain, as RACK judges it.
@(private)
loss_delay :: proc(p: ^Peer) -> f64 {
    return max(p.rtt, p.latest_rtt)+max(4*p.rtt_variance, p.rtt/8, p.reorder, 0.001)
}

// Finds what was lost and moves the tail past what is settled.
@(private)
settle :: proc(p: ^Peer) {
    delay := loss_delay(p)
    for ; p.tail < p.counter; p.tail += 1 {
        sent := &p.sent[p.tail%SENT_WINDOW]
        if sent.state != .Flight { continue }
        if !p.acked_any || p.largest_acked < p.tail || p.endpoint.now-sent.time < delay { break }
        sent.state = .Lost
        resolve(p, sent, false)
        p.congestion.lost = true
    }
    // The records of a lost one stay as long as its acknowledgement can still come.
    for p.kept < p.tail && (p.counter-p.kept >= SENT_WINDOW || p.sent[p.kept%SENT_WINDOW].state != .Lost) { p.kept += 1 }
    first := p.records_from+u64(queue.len(p.records))
    if p.kept < p.counter { first = p.sent[p.kept%SENT_WINDOW].first }
    queue.consume_front(&p.records, int(first-p.records_from))
    p.records_from = first
}

// The path is back, or another one is there, and this end heard nothing of what it sent meanwhile: that goes
// again now. It says nothing about the rate.
@(private)
flight_lost :: proc(p: ^Peer) {
    for n in p.tail..<p.counter {
        sent := &p.sent[n%SENT_WINDOW]
        if sent.state != .Flight { continue }
        sent.state = .Lost
        resolve(p, sent, false)
    }
    p.probes, p.ping = 0, true
    settle(p)
}

@(private)
resolve :: proc(p: ^Peer, sent: ^Sent, received: bool) {
    p.in_flight -= int(sent.bytes)
    if !received { p.stats.packets_lost += 1 }
    records_resolve(p, sent, received)
}

// Received may come after lost, when what the datagram held was sent again.
@(private)
records_resolve :: proc(p: ^Peer, sent: ^Sent, received: bool) {
    for i in sent.first..<sent.first+u64(sent.count) {
        record := queue.get(&p.records, int(i-p.records_from))
        switch record.kind {
        case .Chunk, .Grant, .Cut: stream_resolve(p.endpoint, p, record, received)
        case .Streams: p.streams_due ||= !received
        case .Addresses: p.addresses_due ||= !received
        case .Close:
            p.close_acked ||= received
            p.close_due = !p.close_acked
        case .Challenge: p.challenge_due ||= !received && !p.proven
        }
    }
}

// Unreliable: each message arrives once or not at all. Sequenced: also never after a newer one of
// its channel, and one that still waits to go gives way to a newer one.
Message_Kind :: enum u8 { Unreliable, Sequenced }

// Full: the messages that wait for the rate of the path take all their room.
message_send :: proc(e: ^Endpoint, c: Connection, channel: int, bytes: []u8, kind := Message_Kind.Unreliable) -> Error {
    p := peer_from(e, c)
    if p == nil || p.state != .Connected { return .Gone }
    if channel < 0 || channel >= CHANNELS { return .Invalid }
    if len(bytes) > MESSAGE_BYTES { return .Too_Large }
    if kind == .Sequenced { messages_drop(p, u8(channel)) }
    need := len(p.messages)+4+len(bytes)
    if need > MESSAGE_QUEUE { return .Full }
    if need > cap(p.messages) {
        // By hand, as what it leaves is wiped.
        grown := make([dynamic]u8, len(p.messages), max(need, 2*cap(p.messages), 256), e.allocator)
        copy(grown[:], p.messages[:])
        messages_free(p)
        p.messages = grown
    }
    header := [4]u8{u8(Frame.Sequenced if kind == .Sequenced else Frame.Unreliable), u8(channel), u8(len(bytes)), u8(len(bytes) >> 8)}
    append(&p.messages, ..header[:])
    append(&p.messages, ..bytes)
    return nil
}

@(private)
messages_free :: proc(p: ^Peer) {
    crypto.zero_explicit(raw_data(p.messages), cap(p.messages))
    delete(p.messages)
}

// A message waits behind its frame, its channel and its size in two bytes. The size of the one at the front of waiting.
@(private)
message_size :: proc(waiting: []u8) -> int { return 4+(int(waiting[2]) | int(waiting[3]) << 8) }

@(private)
messages_drop :: proc(p: ^Peer, channel: u8) {
    for at := 0; at < len(p.messages); {
        size := message_size(p.messages[at:])
        if p.messages[at] == u8(Frame.Sequenced) && p.messages[at+1] == channel {
            remove_range(&p.messages, at, at+size)
            return
        }
        at += size
    }
}

@(private)
messages_write :: proc(p: ^Peer, w: ^Writer) {
    at := 0
    for at < len(p.messages) {
        size := message_size(p.messages[at:])
        if size > room(w) { break }
        put_bytes(w, p.messages[at:][:2])
        put_number(w, u64(size-4))
        put_bytes(w, p.messages[at+4:][:size-4])
        at += size
    }
    remove_range(&p.messages, 0, at)
}
