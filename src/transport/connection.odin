package transport

import "core:container/queue"
import "core:crypto"
import "core:encoding/endian"

// One end of a connection. A datagram names the slot of the connection at its receiver, so the
// connection follows the other end to a new address. What comes from there proves nothing about it, as
// anybody can copy a datagram, or write another's address in it. Each newest one is answered with a
// Challenge, a stamp and a cookie of that address, which takes less than three times its bytes, and all
// else goes on to the old address. The Echo with both moves the connection, unless the old address has
// brought as new a datagram as the one that was answered: then the other end is still there, and what
// came from elsewhere was a copy. See RFC 9000, 8.2 and 9.3. Of a relay the old address is worth less than any
// direct one: see relay.odin.
//
// An end that acknowledges what it never saw would make the other send ever faster, to wherever that
// goes. So now and then a counter is skipped, and who acknowledges it ends the connection: RFC 9000, 21.4.

@(private) RECORD_WINDOW :: SENT_WINDOW-256 // past this only acknowledgements and probes go
@(private) ACK_DELAY :: 0.025
@(private) ACK_EVERY :: 4 // datagrams after which an acknowledgement does not wait
@(private) ACK_TICK :: 16e-6 // seconds, the unit of the delay it says
@(private) PROBE_LONGEST :: 1.0
@(private) MOVED_PROBES :: 2 // with which the coordinator is asked where the other end is now
@(private) CHECK_PROBES :: 3 // unanswered, after which the opener asks whether it is still known
@(private) FORGOTTEN_SECONDS :: 0.5 // for an answer to come after all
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
@(private) MESSAGES_MOST :: 64 // in a datagram
@(private) CHUNKS_MOST :: 32

// Closing: nothing more is accepted to send, and what was still goes. Ended: the application has the
// outcome and may read what arrived.
@(private) Peer_State :: enum u8 { Connecting, Confirming, Connected, Closing, Ended }
@(private) Record_Kind :: enum u8 { Chunk, Window, Reset, Streams, Addresses, Close, Abort }

// What a datagram carried that must arrive.
@(private)
Record :: struct {
    kind: Record_Kind,
    end: bool,
    size: u16,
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
    extension: bool,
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
    remote: u16, // the slot at the other end
    key: Key,
    salt: u64, // of the handshake, which names the connection to who restarted
    address, observed: Address,
    from: Address, // where the datagram that is being read came from
    elsewhere: Address, // challenged last
    here: u64, // the newest datagram that came from address
    echo: [PROOF_BYTES]u8, // of the last Challenge, which waits to go back
    echo_due: bool,
    proves: bool, // the datagram that came last has a Challenge or an Echo
    secure: Secure,
    handshake: ^Handshake, // until confirmed
    stats: Connection_Stats,

    // Receiving
    heard: bool,
    newest: u64,
    bits: Arrivals,
    late: u32, // taken late without being acknowledged: the first of bits
    newest_time, last_receive: f64,
    last_arrival: u64, // the datagram that arrived last, which the other end measures by
    last_arrival_time: f64,
    // Of what came late, the oldest that the datagrams from late_from on cover, and the same for
    // those that came after: both until the other end has one that does.
    late_oldest, late_next: u64,
    late_from, late_next_from: u64,
    ack_known: u64,
    ack_count: int,
    ack_since: f64, // when the oldest datagram that waits for an acknowledgement came
    ack_now: bool,
    sequenced: [CHANNELS]u64, // one past the datagram of the last message delivered
    extended: u64, // and of the last read by the extension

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
    check: u64, // the nonce of the last Check
    forgotten: f64, // when the other end said it does not know this connection
    probes: uint,
    ping: bool,
    tokens, token_time: f64,
    rtt, rtt_variance, latest_rtt, reorder: f64,
    congestion: Congestion,

    messages: [dynamic]u8,
    extension_due: bool,

    streams: map[u32]^Stream_State,
    ready: [dynamic]^Stream_State,
    limits: Limits, // the other end's; streams grows as it releases them
    streams_opened, streams_heard, streams_allowed, streams_released: u32,
    streams_due: bool,
    ours: int, // of the open ones
    pool: int, // bytes that streams may still grow by
    gaps: int, // of all streams: stretches that arrived apart

    // Of this end, and _there of the other.
    closed, closed_there: bool,
    code, code_there: u32,
    close_due, close_acked: bool,
    progress: f64, // when a byte of this end was last acknowledged, and once it closed, when one arrived
    lingers: bool, // ended, and the other end may still repeat its last word or wait for this one's
    deaf: bool, // one end gave up: neither takes more data, so that both know what arrived
    abort_due, abort_acked: bool,
    ended, read_time: f64,

    advertised, announced: Address_List, // of this end, and of the other
    addresses_due: bool,
    coordinator: Connection, // that introduced the two, should there be one
    relay_rate: f64, // that this one, a coordinator, allows a pair each way; zero: it relays nothing
    moved_at, upgrade_at: f64, // the last move, and the next try to leave the relay
    introduces: bool, // the application chose it as a coordinator
    announces: bool,  // it chose this end as one
    introductions: [INTRODUCTIONS]Introduction, // that it asked for last
    asks, asked: Bucket, // introductions that it may ask for, and that others may ask for with it
}

@(private)
peer_free :: proc(p: ^Peer) {
    e := p.endpoint
    e.slots[p.index].peer = nil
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

// A connection ends in order when both ends have closed. An end closes when its application leaves or
// when the other end has closed: it accepts nothing more to send, and once all it had accepted is
// acknowledged it sends its Close. So who has the Close of the other end has all of its bytes, and with
// both the outcome is Closed. Anything else is a failure, which the other end hears as an Abort.
@(private)
peer_leave :: proc(p: ^Peer) {
    if p.state != .Connected { return }
    p.state, p.progress, p.extension_due = .Closing, p.endpoint.now, false
    peer_close_when_drained(p)
}

@(private)
peer_close_when_drained :: proc(p: ^Peer) {
    if p.closed || !peer_drained(p) || len(p.messages) > 0 { return }
    p.closed, p.close_due, p.progress = true, true, p.endpoint.now
}

// All that the application wrote is acknowledged.
@(private)
peer_drained :: proc(p: ^Peer) -> bool {
    for _, s in p.streams {
        if s.reset || s.out.from != s.out.to || s.finished && !s.end_acked { return false }
    }
    return true
}

// The connection is over, and this is its outcome. The application may still read what arrived.
@(private)
peer_drop :: proc(p: ^Peer, reason: Disconnect_Reason, code: u32 = 0) {
    connected := p.state == .Connected || p.state == .Closing
    event_push(p, {kind = .Disconnected, reason = reason, code = code, delivered = connected && peer_drained(p)})
    if !connected { peer_free(p); return }
    // The other end may still wait for this Close or for its acknowledgement.
    p.state, p.lingers, p.ended, p.read_time = .Ended, reason == .Closed, p.endpoint.now, p.endpoint.now
}

// Ends a connection that has failed already.
@(private)
peer_fail :: proc(p: ^Peer, reason: Disconnect_Reason) {
    abort_send(p, reason, 0)
    peer_drop(p, reason)
}

// Closing got nowhere. This end takes no more data, says so until it is acknowledged, and only then has
// the outcome: until it hears that, the other end may still take the last bytes.
@(private)
peer_give_up :: proc(p: ^Peer) {
    p.deaf, p.abort_due, p.progress = true, true, p.endpoint.now
}

// Twice, from an end that will not be there to repeat it.
@(private)
abort_send :: proc(p: ^Peer, reason: Disconnect_Reason, code: u32) {
    for _ in 0..<2 {
        if p.counter-p.tail >= SENT_WINDOW-1 { break }
        w := datagram_begin(p)
        abort_write(&w, reason, code)
        datagram_send(p, &w, true)
    }
}

@(private)
abort_write :: proc(w: ^Writer, reason: Disconnect_Reason, code: u32) {
    put_u8(w, u8(Frame.Abort))
    put_u8(w, u8(reason))
    put_number(w, u64(code))
}

// Whether the application can still read something of a connection that ended.
@(private)
peer_unread :: proc(p: ^Peer) -> bool {
    for _, s in p.streams {
        if !s.reset && !s.end_read && (stream_readable_bytes(s) > 0 || s.into.from == s.into_end) { return true }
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
        if p.deaf {
            if p.abort_acked || now-p.progress >= CLOSE_SECONDS { peer_drop(p, .Incomplete) } else { settle(p) }
            return true
        }
        peer_close_when_drained(p)
        if p.closed && p.closed_there { peer_drop(p, .Closed, p.code_there); return true }
        if now-p.progress >= e.desc.timeout { peer_give_up(p) }
    case .Ended:
        p.lingers &&= (p.deaf || !p.close_acked) && now-p.ended < CLOSE_SECONDS
        if !p.lingers {
            unread := peer_unread(p)
            if unread && now-p.read_time < e.desc.timeout { return false }
            if unread { e.slots[p.index].expired = p.generation }
            peer_free(p)
            return false
        }
        if p.deaf { return true } // it only answers
    }
    failure := Disconnect_Reason.None
    if p.forgotten > p.last_receive && now-p.forgotten >= FORGOTTEN_SECONDS { failure = .Forgotten }
    if peer_waits(p) && now-p.asked_since >= e.desc.timeout { failure = .Timeout }
    if failure != .None {
        if p.state == .Ended { p.lingers = false } else { peer_fail(p, failure) }
        return true
    }
    settle(p)
    return true
}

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
    due: f64
    switch p.state {
    case .Connecting, .Confirming: return handshake_due(p)
    case .Ended:
        if !p.lingers { return p.read_time+e.desc.timeout if peer_unread(p) else 0 }
        due = p.ended+CLOSE_SECONDS
        if p.deaf { return due }
    case .Closing:
        if p.closed && p.closed_there { return 0 }
        due = p.progress+(CLOSE_SECONDS if p.deaf else e.desc.timeout)
    case .Connected: due = max(f64)
    }
    due = min(due, upgrade_due(p))
    if p.ack_count > 0 { due = min(due, p.ack_since+ACK_DELAY) }
    if p.in_flight > 0 {
        due = min(due, probe_due(p))
        if peer_waits(p) && !p.deaf { due = min(due, p.asked_since+e.desc.timeout) }
        if p.acked_any && p.largest_acked > p.tail { due = min(due, p.sent[p.tail%SENT_WINDOW].time+loss_delay(p)) }
    } else {
        due = min(due, quiet_due(p))
    }
    if p.forgotten > p.last_receive && !p.deaf { due = min(due, p.forgotten+FORGOTTEN_SECONDS) }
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
    if p.deaf { return p.abort_due }
    if p.close_due || p.echo_due || p.streams_due || p.addresses_due || p.extension_due || len(p.messages) > 0 { return true }
    return len(p.ready) > 0 && (!small || stream_small(p.ready[0]))
}

@(private)
probe_due :: proc(p: ^Peer) -> f64 {
    wait := p.rtt+max(4*p.rtt_variance, 0.001)+ACK_DELAY if p.rtt > 0 else 0.2
    // Once something was heard after the last question, the path is back.
    if !peer_waits(p) { return p.last_asked+wait }
    if p.deaf { return max(p.asked_since, p.last_probe)+wait } // there is little time to be heard
    // What is sent in vain does not put off the next probe. The second follows as soon as the first.
    return max(p.asked_since, p.last_probe)+min(wait*f64(uint(1) << uint(clamp(int(p.probes)-1, 0, 10))), PROBE_LONGEST)
}

@(private)
peer_send :: proc(p: ^Peer) {
    e := p.endpoint
    now := e.now
    if p.state == .Connecting || p.state == .Confirming || p.state == .Ended && p.deaf { return }
    rate := pace(p)
    p.tokens = min(p.tokens+(now-p.token_time)*rate, max(rate*PACE_BURST, 2*PACKET_BYTES))
    p.token_time = now
    if p.in_flight > 0 && now >= probe_due(p) {
        p.ping, p.last_probe = true, now
        p.probes += 1
        if p.probes >= MOVED_PROBES { reconnect_ask(p) }
        if p.opened && p.probes >= CHECK_PROBES {
            if p.probes == CHECK_PROBES { crypto.rand_bytes(([^]u8)(&p.check)[:8]) }
            check_send(e, p.address, .Check, p.salt, p.check, mac_key(p.key), p.remote)
        }
    }
    if p.in_flight == 0 && now >= quiet_due(p) {
        p.ping = true
        p.quiet = min(p.quiet*QUIET_GROWTH, e.desc.keepalive)
    }
    if now >= upgrade_due(p) { p.upgrade_at = now+RELAY_UPGRADE; reconnect_ask(p) }
    // The other end answers nothing but an Abort any more.
    if p.deaf { p.abort_due, p.ping = p.abort_due || p.ping, false }
    for p.counter-p.tail < SENT_WINDOW-1 {
        full := window_full(p)
        wants := peer_wants(p, full) && p.tokens > 0 && p.counter-p.tail < RECORD_WINDOW
        ack := p.ack_now || p.ack_count >= ACK_EVERY || p.ack_count > 0 && now-p.ack_since >= ACK_DELAY
        if !wants && !p.ping && !ack { break }
        w := datagram_begin(p)
        asks := p.ping
        if p.ping { put_u8(&w, u8(Frame.Ping)) }
        extension := false
        if wants {
            header := w.used
            extension = frames_write(p, &w, full)
            if w.used > header { asks, p.quiet = true, QUIET }
        }
        if !asks && !ack { break } // the datagram had no room or nothing to say after all
        p.sent[p.counter%SENT_WINDOW].extension = extension
        p.ping = false
        datagram_send(p, &w, !asks)
        if !asks { break }
    }
    if !peer_wants(p, false) { congestion_idle(p) }
}

// The acknowledgement goes first. What this writes until datagram_send is the datagram.
@(private)
datagram_begin :: proc(p: ^Peer, acknowledges := true) -> (w: Writer) {
    out := outgoing(p.endpoint)
    out[0], out[1], out[2] = u8(Packet.Data), u8(p.counter), u8(p.counter >> 8)
    out[3], out[4] = u8(p.remote), u8(p.remote >> 8)
    w.buffer = out[DATA_HEADER:PACKET_BYTES-TAG_BYTES]
    sent := &p.sent[p.counter%SENT_WINDOW]
    sent^ = {first = p.records_from+u64(queue.len(p.records))}
    put_u8(&w, u8(p.heard && acknowledges))
    if !p.heard || !acknowledges { return }
    put_u16(&w, u16(p.newest))
    at := w.used
    w.used += 4
    from := min(p.ack_known, p.late_oldest, p.late_next)
    count := int(min(p.newest-from, ACK_WINDOW)) if p.newest > from else 0
    // The largest message still fits after it.
    budget := ACK_BYTES if len(p.messages) == 0 else room(&w)-MESSAGE_BYTES-4
    covered := runs_write(&w, &p.bits, count, budget)
    behind := p.newest-p.last_arrival
    time := p.last_arrival_time
    if behind > u64(covered) { behind, time = 0, p.newest_time }
    endian.unchecked_put_u16le(w.buffer[at:], u16(behind))
    endian.unchecked_put_u16le(w.buffer[at+2:], u16(clamp((p.endpoint.now-time)/ACK_TICK, 0, 65535)))
    sent.known = p.newest+1
    return
}

@(private)
datagram_send :: proc(p: ^Peer, w: ^Writer, quiet: bool, to := Address{}) {
    e := p.endpoint
    out := outgoing(e)
    end := DATA_HEADER+w.used
    secure_seal(&p.secure, p.counter, out[:DATA_HEADER], out[DATA_HEADER:end], out[end:][:TAG_BYTES])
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
    p.last_send = e.now
    if sent.known > 0 { p.ack_count, p.ack_now = 0, false }
    p.stats.packets_sent += 1
    p.stats.bytes_sent += u64(size)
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

// Another port is the same path, behind a NAT that started over. Another host is another path.
@(private)
path_differs :: proc(a, b: Address) -> bool { return a.kind != b.kind || a.ip != b.ip || a.kind == .Memory && a.port != b.port }

// Asks whether the other end is at this address, for a datagram that came from it. It goes at once: what
// waits for the old address is not for this one, and neither is an acknowledgement.
@(private)
challenge_send :: proc(p: ^Peer, to: Address, counter: u64) {
    if p.counter-p.tail >= SENT_WINDOW-1 { return }
    p.elsewhere = to
    // The low half of the counter, and the time in milliseconds.
    stamp := u64(u32(counter)) | u64(u32(i64(p.endpoint.now*1000))) << 32
    w := datagram_begin(p, false)
    put_u8(&w, u8(Frame.Challenge))
    put_u64(&w, stamp)
    put_u64(&w, address_hash(&p.endpoint.guard, to, ~p.salt, stamp))
    put_u8(&w, u8(path_differs(p.address, to)))
    #assert(DATA_HEADER+1+1+PROOF_BYTES+1+TAG_BYTES <= 3*(DATA_HEADER+1+TAG_BYTES))
    datagram_send(p, &w, true, to)
}

@(private)
echo_send :: proc(p: ^Peer, to: Address) {
    if p.counter-p.tail >= SENT_WINDOW-1 { return }
    p.echo_due = false
    w := datagram_begin(p, false)
    put_u8(&w, u8(Frame.Echo))
    put_bytes(&w, p.echo[:])
    datagram_send(p, &w, true, to)
}

// Whether this comes back from the Challenge to this address. counter is that of the datagram it answered.
@(private)
echo_proves :: proc(p: ^Peer, proof: []u8, address: Address) -> bool {
    r := Reader{rest = proof}
    stamp, cookie := take_u64(&r), take_u64(&r)
    age := u32(i64(p.endpoint.now*1000))-u32(stamp >> 32)
    return !r.failed && age <= COOKIE_SECONDS*1000 && cookie == address_hash(&p.endpoint.guard, address, ~p.salt, stamp)
}

@(private)
echo_receive :: proc(p: ^Peer, proof: []u8) {
    // Of two addresses that were challenged, elsewhere has the last.
    address := p.from if echo_proves(p, proof, p.from) else p.elsewhere
    if address.kind == .None || address == p.address || relay_held(p, address) || !echo_proves(p, proof, address) { return }
    upgrades := p.address.kind == .Relay && address.kind != .Relay
    counter := p.newest-u64(u32(p.newest)-endian.unchecked_get_u32le(proof))
    if p.here >= counter && !upgrades { return }
    if path_differs(p.address, address) { congestion_restart(p) }
    p.address, p.here, p.elsewhere = address, counter, {}
    p.moved_at, p.upgrade_at = p.endpoint.now, p.endpoint.now+RELAY_FIRST_UPGRADE
    if !upgrades { flight_lost(p) } // what went to the old address
}

// Fills the datagram. True when the extension put something in it.
@(private)
frames_write :: proc(p: ^Peer, w: ^Writer, small: bool) -> (extension: bool) {
    e := p.endpoint
    if p.deaf {
        if p.abort_due {
            p.abort_due = false
            abort_write(w, .Incomplete, 0)
            record_push(p, {kind = .Abort})
        }
        return
    }
    // First, as an opener that waits for it looks nowhere else.
    if p.echo_due {
        p.echo_due = false
        put_u8(w, u8(Frame.Echo))
        put_bytes(w, p.echo[:])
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
    if x := e.desc.extension; p.extension_due && room(w) > 3 {
        size := x.write(x.data, peer_handle(p), p.counter, w.buffer[w.used+3:])
        p.extension_due = size > 0
        if size > 0 {
            put_u8(w, u8(Frame.Extension))
            put_u16(w, u16(size))
            w.used += size
            extension = true
        }
    }
    streams_write(p, w, small)
    if p.close_due && room(w) >= 6 {
        p.close_due = false
        put_u8(w, u8(Frame.Close))
        put_number(w, u64(p.code))
        record_push(p, {kind = .Close})
    }
    return
}

@(private)
data_receive :: proc(e: ^Endpoint, bytes: []u8, from: Address) {
    if len(bytes) < DATA_HEADER+1+TAG_BYTES { e.stats.invalid += 1; return }
    index := int(bytes[3]) | int(bytes[4]) << 8
    p := e.slots[index].peer if index < len(e.slots) else nil
    if p == nil || p.state == .Connecting || p.state == .Confirming && !p.handshake.agreed || p.state == .Ended && !p.lingers {
        e.stats.invalid += 1
        return
    }
    // The counter nearest to the newest that has these low bits.
    counter := p.newest+u64(i64(i16(u16(bytes[1]) | u16(bytes[2]) << 8-u16(p.newest))))
    end := len(bytes)-TAG_BYTES
    body := bytes[DATA_HEADER:end]
    if counter > p.newest+32768 || !secure_open(&p.secure, counter, bytes[:DATA_HEADER], body, bytes[end:]) {
        e.stats.invalid += 1
        return
    }
    // Whoever holds the keys got them where the Response went, so that address is proven.
    if p.state == .Confirming { handshake_complete(p) }
    p.stats.packets_received += 1
    p.stats.bytes_received += u64(len(bytes))
    if from == p.address { p.here = max(p.here, counter) }
    newest := !p.heard || counter > p.newest
    p.proves, p.from = false, from
    if !body_receive(p, body, counter) {
        if p.state != .Ended { peer_fail(p, .Protocol_Error) }
        return
    }
    if from == p.address { return }
    // The other end asks from an address that is new here too, as both moved: the old one leads nowhere.
    if p.echo_due { echo_send(p, from) }
    // Not for what proves an address, or two that moved would ask each other without end.
    if newest && !p.proves && !relay_held(p, from) { challenge_send(p, from, counter) }
}

// False: it cannot be parsed. The connection may have ended when it returns true.
@(private)
body_receive :: proc(p: ^Peer, body: []u8, counter: u64) -> bool {
    e := p.endpoint
    now := e.now
    r := Reader{rest = body}
    if p.deaf {
        // What this says arrived there still counts. Data in it is not taken, nor acknowledged.
        p.last_receive = now
        if take_u8(&r) != 0 && !ack_receive(p, &r) { return false }
        if len(r.rest) == 0 || Frame(r.rest[0]) != .Abort { return true }
        r = {rest = body}
    }
    behind: u64
    gap := false
    if p.heard && counter <= p.newest {
        behind = p.newest-counter
        if behind == 0 || behind > ACK_WINDOW || arrived(&p.bits, behind) || behind <= 32 && p.late & (1 << (behind-1)) != 0 {
            p.stats.packets_repeated += 1
            return true
        }
    } else {
        shift := counter-p.newest
        if p.heard {
            arrivals_advance(&p.bits, shift)
            p.late <<= shift
            gap = shift > 1
        }
        p.newest, p.newest_time, p.heard = counter, now, true
        p.last_arrival, p.last_arrival_time = counter, now
    }
    silent := now-p.last_receive >= QUIET
    p.last_receive = now
    if take_u8(&r) != 0 && !ack_receive(p, &r) { return false }
    if p.probes >= MOVED_PROBES { flight_lost(p) }
    asks, skipped, aborted := len(r.rest) > 0, false, false
    messages, chunks, introductions := 0, 0, 0
    // The other end finds a loss sooner when it hears at once of the gap. But an acknowledgement alone is
    // never answered with another, or two ends on a path that reorders go on without end: RFC 9000, 13.2.1.
    p.ack_now ||= asks && gap
    if len(r.rest) > 1 { p.quiet = QUIET }
    else if asks {
        // Only a question. One end asks for both, and after a silence it is answered before it asks again.
        // During a transfer the answer takes its time, as the rate is measured by it.
        p.quiet = min(p.quiet*QUIET_GROWTH, e.desc.keepalive)
        p.ack_now ||= silent
    }
    reason: u8
    code: u64
    for len(r.rest) > 0 {
        frame := Frame(take_u8(&r))
        #partial switch frame {
        case .Ping:
        case .Chunk, .Chunk_End:
            chunks += 1
            if chunks > CHUNKS_MOST { return false }
            stream_chunk_read(e, p, &r, frame == .Chunk_End) or_return
        case .Challenge:
            copy(p.echo[:], take_bytes(&r, PROOF_BYTES))
            moved := take_u8(&r) != 0
            if r.failed { return false }
            p.echo_due, p.proves = true, true
            // This end moved, which it does not see itself.
            if moved { congestion_restart(p) }
        case .Echo:
            p.proves = true
            echo_receive(p, take_bytes(&r, PROOF_BYTES))
        case .Window: stream_window_read(e, p, &r) or_return
        case .Reset: stream_reset_read(e, p, &r) or_return
        case .Streams:
            // Streams freed at the other end.
            count := take_number(&r)
            if count > 1 << 31 { return false }
            p.limits.streams = max(p.limits.streams, u32(count))
        case .Message, .Sequenced:
            channel := take_u8(&r)
            bytes := take_bytes(&r, int(take_u16(&r)))
            messages += 1
            if r.failed || channel >= CHANNELS || messages > MESSAGES_MOST { return false }
            if frame == .Sequenced {
                if counter+1 < p.sequenced[channel] { continue }
                p.sequenced[channel] = counter+1
            }
            event_push(p, {kind = .Message, channel = channel, data = bytes})
        case .Extension:
            bytes := take_bytes(&r, int(take_u16(&r)))
            x := e.desc.extension
            if r.failed || x.read == nil { return false }
            // Its state goes forward only: what a newer one overtook is skipped, and the datagram
            // not acknowledged.
            if counter+1 < p.extended { skipped = true; continue }
            p.extended = counter+1
            if !x.read(x.data, peer_handle(p), counter, bytes) { return false }
        case .Addresses:
            take_addresses(&r, &p.announced) or_return
            p.announces = true
        case .Introduce:
            key: Key
            copy(key[:], take_bytes(&r, KEY_BYTES))
            introductions += 1
            if r.failed || introductions > 1 { return false }
            introduce(p, key, false)
        case .Reconnect:
            key: Key
            copy(key[:], take_bytes(&r, KEY_BYTES))
            introductions += 1
            if r.failed || introductions > 1 { return false }
            // The answer goes to where this says it comes from. Nothing proved that yet, so it may not be much larger.
            if p.from != p.address && 3*len(body) < INTRODUCTION_BYTES { continue }
            introduce(p, key, true)
        case .Agree:
            key: Key
            copy(key[:], take_bytes(&r, KEY_BYTES))
            introductions += 1
            if r.failed || introductions > 1 { return false }
            agreed(p, key)
        case .Introduced:
            introductions += 1
            if introductions > 1 { return false }
            introduced(p, &r) or_return
        case .Close:
            code = take_number(&r)
            if r.failed || code > u64(max(u32)) { return false }
            p.closed_there, p.code_there, p.ack_now = true, u32(code), true
            peer_leave(p)
        case .Abort:
            reason, code = take_u8(&r), take_number(&r)
            if r.failed || reason <= u8(Disconnect_Reason.Closed) || reason > u8(Disconnect_Reason.Protocol_Error) || code > u64(max(u32)) { return false }
            aborted = true
        case: return false
        }
    }
    if r.failed { return false }
    if asks {
        if p.ack_count == 0 { p.ack_since = now }
        p.ack_count += 1
    }
    if behind > 0 {
        if skipped {
            if behind <= 32 { p.late |= 1 << (behind-1) }
            return true
        }
        arrivals_mark(&p.bits, behind)
        p.last_arrival, p.last_arrival_time = counter, now
        if p.late_oldest == NOTHING {
            p.late_oldest, p.late_from = counter, p.counter
        } else {
            p.late_next, p.late_next_from = min(p.late_next, counter), p.counter
        }
        p.ack_now ||= asks
    }
    if aborted {
        if p.counter-p.tail < SENT_WINDOW-1 {
            w := datagram_begin(p)
            datagram_send(p, &w, true)
        }
        p.deaf, p.abort_due = true, false
        if p.state != .Ended {
            peer_drop(p, Disconnect_Reason(reason), u32(code))
            p.lingers = true
        }
    }
    return true
}

// Every datagram it says arrived. False: it names one that was never sent, or cannot be parsed.
@(private)
ack_receive :: proc(p: ^Peer, r: ^Reader) -> bool {
    now := p.endpoint.now
    low, arrival, waited := take_u16(r), u64(take_u16(r)), take_u16(r)
    delay := f64(waited)*ACK_TICK
    bits, count := runs_read(r) or_return
    if r.failed || p.counter == 0 || arrival > count || arrival > 0 && !arrived(&bits, arrival) { return false }
    last := p.counter-1
    newest := last-u64(u16(last)-low)
    if u64(u16(last)-low) > last { return false }
    round: Rate_Round
    for behind in 0..=count {
        if behind > newest || p.counter-(newest-behind) >= SENT_WINDOW { break }
        if behind > 0 && !arrived(&bits, behind) { continue }
        n := newest-behind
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
        // One that waited for longer than it can say measures nothing.
        if behind == arrival && waited < max(u16) { rtt_sample(p, max(now-sent.time-delay, 1e-6)) }
        if was == .Lost {
            // It was only late. The window grows to what it needed, so the next is not taken as lost.
            p.stats.packets_lost -= 1
            p.reorder = min(max(p.reorder, 1.25*(now-sent.time-max(p.rtt, p.latest_rtt))), 1)
            records_resolve(p, sent, true)
            continue
        }
        p.largest_acked = max(p.largest_acked, n)
        p.acked_any, p.probes = true, 0
        resolve(p, n, sent, true)
        congestion_acked(p, sent, &round)
    }
    settle(p)
    congestion_round(p, &round)
    return true
}

@(private)
rtt_sample :: proc(p: ^Peer, sample: f64) {
    p.latest_rtt = sample
    if p.rtt == 0 {
        p.rtt, p.rtt_variance = sample, sample/2
    } else {
        p.rtt_variance += (abs(sample-p.rtt)-p.rtt_variance)/4
        p.rtt += (sample-p.rtt)/8
    }
    congestion_rtt(p, sample)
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
        resolve(p, p.tail, sent, false)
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
        resolve(p, n, sent, false)
    }
    p.probes, p.ping = 0, true
    settle(p)
}

@(private)
resolve :: proc(p: ^Peer, counter: u64, sent: ^Sent, received: bool) {
    e := p.endpoint
    p.in_flight -= int(sent.bytes)
    if !received { p.stats.packets_lost += 1 }
    records_resolve(p, sent, received)
    if sent.extension { e.desc.extension.resolved(e.desc.extension.data, peer_handle(p), counter, received) }
}

// Received may come after lost, when what the datagram held was sent again.
@(private)
records_resolve :: proc(p: ^Peer, sent: ^Sent, received: bool) {
    for i in sent.first..<sent.first+u64(sent.count) {
        record := queue.get(&p.records, int(i-p.records_from))
        switch record.kind {
        case .Chunk, .Window, .Reset: stream_resolve(p.endpoint, p, record, received)
        case .Streams: p.streams_due ||= !received
        case .Addresses: p.addresses_due ||= !received
        case .Close:
            p.close_acked ||= received
            p.close_due = !p.close_acked
        case .Abort:
            p.abort_acked ||= received
            p.abort_due = !p.abort_acked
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
    header := [4]u8{u8(Frame.Sequenced if kind == .Sequenced else Frame.Message), u8(channel), u8(len(bytes)), u8(len(bytes) >> 8)}
    append(&p.messages, ..header[:])
    append(&p.messages, ..bytes)
    return nil
}

@(private)
messages_free :: proc(p: ^Peer) {
    crypto.zero_explicit(raw_data(p.messages), cap(p.messages))
    delete(p.messages)
}

// A message waits as it goes in the datagram. The size of the one at the front of waiting.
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
    for count := 0; at < len(p.messages) && count < MESSAGES_MOST; count += 1 {
        size := message_size(p.messages[at:])
        if size > room(w) { break }
        put_bytes(w, p.messages[at:][:size])
        at += size
    }
    remove_range(&p.messages, 0, at)
}
