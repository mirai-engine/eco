package transport

// A coordinator introduces the peers connected to it: it tells each the addresses of the other,
// which are the one its datagrams come from and those the peer advertised. The one that is asked for
// hears first, and the other only when it agrees. Both then send to all of them, which opens the way
// through their NATs. The coordinator learns keys and addresses. It
// cannot stand for either peer, whose keys the two check.
//
// It does the same for two that are connected when one of them moved. What that one sends from its new
// address the NAT of the other drops, and neither finds the other alone. The one that gets no answers asks,
// also when it is the other that moved.

@(private) ADDRESSES :: 6
@(private) INTRODUCTIONS :: 8 // different ones that a peer may ask for in INTRODUCTION_INTERVAL
@(private) INTRODUCTION_INTERVAL :: 0.2
@(private) ASKS_RATE :: 10 // that it may ask for in a second, each peer that hears of it counted, and at once
@(private) ASKS_BURST :: 40
@(private) ASKED_RATE :: 100 // that the same peer hears of in a second, from all
@(private) INTRODUCTION_BYTES :: 1+KEY_BYTES+ADDRESS_BYTES+1+ADDRESSES*ADDRESS_BYTES+8+4
@(private) RECONNECT_PADDING :: INTRODUCTION_BYTES/3

@(private)
Address_List :: struct {
    items: [ADDRESSES]Address,
    count: int,
}

@(private)
Introduction :: struct {
    key: Key,
    time: f64,
    waits: bool, // for that peer to agree
    again: bool, // the two are connected
    from: Address, // where it asked from: if it moved, the answer may come before the proof
}

@(private)
put_addresses :: proc(w: ^Writer, list: ^Address_List) {
    put_u8(w, u8(list.count))
    for address in list.items[:list.count] { put_address(w, address) }
}

@(private)
take_addresses :: proc(r: ^Reader, list: ^Address_List) -> bool {
    count := int(take_u8(r))
    if count > ADDRESSES { return false }
    list^ = {count = count}
    for &address in list.items[:count] { address = take_address(r) }
    return !r.failed
}

// Makes the other end of this connection a coordinator for this one, and tells it where else this endpoint
// can be reached: on its network, by a port its router maps, by IPv6. At most ADDRESSES, or none; again when
// they change. From then on this endpoint sends a datagram to each address of a peer that asks for it
// there, which lets that peer in through a NAT.
connection_advertise :: proc(e: ^Endpoint, c: Connection, addresses: []Address) -> Error {
    p := peer_from(e, c)
    if p == nil || p.state != .Connected { return .Gone }
    if len(addresses) > ADDRESSES { return .Too_Large }
    p.advertised = {count = len(addresses)}
    copy(p.advertised.items[:], addresses)
    p.addresses_due, p.introduces = true, true
    return nil
}

// An opener that waits asks again with each Initiate, so nothing here is sent twice for a loss.
@(private)
introduction_ask :: proc(p: ^Peer) {
    c := peer_from(p.endpoint, p.coordinator)
    if c != nil && c.state == .Connected { key_send(c, .Introduce, p.key) }
}

// Names the coordinator, over a connection to it, that this one asks where its other end is when it gets no
// answers. The one of the connect counts until then.
connection_coordinator :: proc(e: ^Endpoint, c, coordinator: Connection) -> Error {
    p := peer_from(e, c)
    if p == nil || peer_from(e, coordinator) == nil { return .Gone }
    p.coordinator = coordinator
    return nil
}

// Asks for the other end of a connection that brings no answers: the coordinator that introduced the two, or
// those that this end told its addresses.
@(private)
reconnect_ask :: proc(p: ^Peer) {
    if p.introduces || p.key == {} { return }
    e := p.endpoint
    if c := peer_from(e, p.coordinator); c != nil && c.state == .Connected { key_send(c, .Reconnect, p.key); return }
    for slot in e.slots {
        if c := slot.peer; c != nil && c != p && c.introduces && c.state == .Connected { key_send(c, .Reconnect, p.key) }
    }
}

// Sends to where the other end of a connection may be. That opens the way through the NAT here, and what
// arrives makes the other end ask for a proof of this address.
@(private)
seek :: proc(p: ^Peer, to: Address) {
    address := address_normalize(to)
    if address.kind == .None || address == p.address || p.counter-p.tail >= SENT_WINDOW-1 { return }
    w := datagram_begin(p, false)
    put_u8(&w, u8(Frame.Ping))
    datagram_send(p, &w, true, address)
}

@(private)
key_send :: proc(p: ^Peer, frame: Frame, key: Key) {
    if p.counter-p.tail >= RECORD_WINDOW { return }
    w, key := datagram_begin(p), key
    if room(&w) < 1+KEY_BYTES+RECONNECT_PADDING { return }
    put_u8(&w, u8(frame))
    put_bytes(&w, key[:])
    // The answer may go to an address not proven yet, where less than three times this may arrive.
    if frame == .Reconnect { for _ in 0..<RECONNECT_PADDING { put_u8(&w, u8(Frame.Ping)) } }
    datagram_send(p, &w, false)
}

@(private)
introduce :: proc(p: ^Peer, key: Key, again: bool) {
    e := p.endpoint
    if !e.desc.coordinator || p.key == {} || key == {} || p.state != .Connected { return }
    // Each one makes this end send to two peers, and those to addresses that others chose.
    place: ^Introduction
    for &last in p.introductions {
        recent := e.now-last.time < INTRODUCTION_INTERVAL && last.key != {}
        if recent && last.key == key { return }
        if !recent && (place == nil || last.key == key) { place = &last }
    }
    bucket_fill(&p.asks, e.now, ASKS_RATE, ASKS_BURST)
    if place == nil || p.asks.tokens < 1 { return }
    p.asks.tokens -= 1
    if again {
        // The one that has the connection knows. The same device may be here more than once.
        place^ = {key = key, time = e.now, waits = true, again = true, from = p.from}
        count := 0
        for slot in e.slots {
            q := slot.peer
            if q == nil || q == p || q.state != .Connected || q.opened || q.key != key || count == INTRODUCTIONS { continue }
            if count > 0 { if p.asks.tokens < 1 { break }; p.asks.tokens -= 1 }
            if introduction_allowed(q) { introduction_send(q, p) }
            count += 1
        }
        return
    }
    // Of the connections of that key, one that asked to be introduced, as the same device may be here to look
    // for others, and the one heard of last, as one that restarted has left its old connection behind.
    newest: ^Peer
    for slot in e.slots {
        q := slot.peer
        if q == nil || q == p || q.state != .Connected || q.opened || q.key != key || !q.announces { continue }
        if newest == nil || q.last_receive > newest.last_receive { newest = q }
    }
    place^ = {key = key, time = e.now, waits = newest != nil, from = p.address}
    // The same answer whether it is not here or does not agree. An address that follows takes its place.
    introduction_send(p, nil, key)
    if newest != nil && introduction_allowed(newest) { introduction_send(newest, p) }
}

// Who knows the key of a peer cannot keep it busy.
@(private)
introduction_allowed :: proc(q: ^Peer) -> bool {
    bucket_fill(&q.asked, q.endpoint.now, ASKED_RATE, ASKED_RATE)
    if q.asked.tokens < 1 { return false }
    q.asked.tokens -= 1
    return true
}

// The peer that was asked for lets the one of this key have its addresses.
@(private)
agreed :: proc(p: ^Peer, key: Key) {
    for slot in p.endpoint.slots {
        q := slot.peer
        if q == nil || q.state != .Connected || q.key != key { continue }
        for &asked in q.introductions {
            if !asked.waits || asked.key != p.key || !asked.again && !p.announces { continue }
            asked.waits = false
            introduction_send(q, p, relay = relay_pair(p.endpoint, q, p), to = asked.from)
        }
    }
}

// Tells p where q is, which just said something, or that nobody with this key is here. If q moved, that is where
// it says to be now: the proof is for p to ask, as for those that it advertises.
@(private)
introduction_send :: proc(p, q: ^Peer, absent := Key{}, relay: u64 = 0, to := Address{}) {
    if p.counter-p.tail >= RECORD_WINDOW { return }
    w := datagram_begin(p)
    if room(&w) < INTRODUCTION_BYTES { return }
    put_u8(&w, u8(Frame.Introduced))
    key, address, others := absent, Address{}, Address_List{}
    if q != nil { key, address, others = q.key, q.from, q.announced }
    put_bytes(&w, key[:])
    put_address(&w, address)
    put_addresses(&w, &others)
    put_u64(&w, relay)
    put_u32(&w, u32(p.endpoint.desc.relay.rate))
    datagram_send(p, &w, false, to)
}

// It counts from the coordinator that an attempt names, and from one that this end told its addresses.
@(private)
introduced :: proc(p: ^Peer, r: ^Reader) -> bool {
    e := p.endpoint
    key: Key
    copy(key[:], take_bytes(r, KEY_BYTES))
    seen := take_address(r)
    list: Address_List
    take_addresses(r, &list) or_return
    token, rate := take_u64(r), f64(take_u32(r))
    if r.failed { return false }
    relay := relay_address(p, token) if token != 0 && rate > 0 else Address{}
    if p.introduces { p.relay_rate = rate }
    for slot in e.slots {
        q := slot.peer
        if q == nil || q.state != .Connecting || q.key != key || q.coordinator != peer_handle(p) { continue }
        h := q.handshake
        p.relay_rate = rate
        if seen.kind == .None {
            if !h.introduced { h.denied = .Absent }
            continue
        }
        if h.denied == .Absent { h.denied = .None }
        first := !h.introduced
        h.introduced = true
        // What it says now takes the place of what it said before.
        before := h.candidates
        h.candidate_count = h.given
        candidate_add(h, seen)
        for address in list.items[:list.count] { candidate_add(h, address) }
        if first { h.relay_at = e.now+RELAY_AFTER }
        candidate_add(h, relay)
        for &old in h.candidates[h.candidate_count:] { old = {} }
        if first && h.candidates != before { h.next = e.now } // later ones wait their turn
    }
    if seen.kind == .None { return true }
    connected := false
    for slot in e.slots {
        q := slot.peer
        if q == nil || q == p || q.state != .Connected && q.state != .Closing || q.key != key { continue }
        if !p.introduces && q.coordinator != peer_handle(p) { continue }
        seek(q, seen)
        for address in list.items[:list.count] { seek(q, address) }
        p.relay_rate = rate
        if q.probes >= RELAY_PROBES { seek(q, relay) }
        q.ping ||= peer_waits(q) // the other NAT may be open now
        connected = true
    }
    if connected { key_send(p, .Agree, key); return true }
    a := e.desc.authorize
    if !p.introduces || a.check == nil { return true }
    // Who comes with the invitation has a key that nobody knows yet.
    if e.invitation.secret == {} && !a.check(a.data, key, nil) { return true }
    key_send(p, .Agree, key)
    punch := [1]u8{u8(Packet.Punch)}
    send_copy(e, seen, punch[:])
    for address in list.items[:list.count] { if address.kind != .None { send_copy(e, address, punch[:]) } }
    return true
}
