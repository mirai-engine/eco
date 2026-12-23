package transport

// A coordinator introduces the peers connected to it: it tells each the addresses of the other,
// which are the one its datagrams come from and those the peer advertised. The one that is asked for
// hears first, and the other only when it agrees. Both then send to all of them, which opens the way
// through their NATs. The coordinator learns keys and addresses. It
// cannot stand for either peer, whose keys the two check.

@(private) ADDRESSES :: 6
@(private) INTRODUCTIONS :: 8 // different ones that a peer may ask for in INTRODUCTION_INTERVAL
@(private) INTRODUCTION_INTERVAL :: 0.2

@(private)
Address_List :: struct {
    items: [ADDRESSES]Address,
    count: int,
}

@(private)
Introduction :: struct { key: Key, time: f64, waits: bool } // for that peer to agree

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
    c := peer_from(p.endpoint, p.handshake.coordinator)
    if c != nil && c.state == .Connected { key_send(c, .Introduce, p.key) }
}

@(private)
key_send :: proc(p: ^Peer, frame: Frame, key: Key) {
    if p.counter-p.tail >= RECORD_WINDOW { return }
    w, key := datagram_begin(p), key
    if room(&w) < 1+KEY_BYTES { return }
    put_u8(&w, u8(frame))
    put_bytes(&w, key[:])
    datagram_send(p, &w, false)
}

@(private)
introduce :: proc(p: ^Peer, key: Key) {
    e := p.endpoint
    if !e.desc.coordinator || p.key == {} || key == {} || p.state != .Connected { return }
    // Each one makes this end send to two peers, and those to addresses that others chose.
    place: ^Introduction
    for &last in p.introductions {
        recent := e.now-last.time < INTRODUCTION_INTERVAL && last.key != {}
        if recent && last.key == key { return }
        if !recent && (place == nil || last.key == key) { place = &last }
    }
    if place == nil { return }
    // Of the connections of that key, one that asked to be introduced, as the same device may be here to look
    // for others, and the one heard of last, as one that restarted has left its old connection behind.
    newest: ^Peer
    for slot in e.slots {
        q := slot.peer
        if q == nil || q == p || q.state != .Connected || q.opened || q.key != key || !q.announces { continue }
        if newest == nil || q.last_receive > newest.last_receive { newest = q }
    }
    place^ = {key, e.now, newest != nil}
    // The same answer whether it is not here or does not agree. An address that follows takes its place.
    introduction_send(p, nil, key)
    if newest != nil { introduction_send(newest, p) }
}

// The peer that was asked for lets the one of this key have its addresses.
@(private)
agreed :: proc(p: ^Peer, key: Key) {
    if !p.announces { return }
    for slot in p.endpoint.slots {
        q := slot.peer
        if q == nil || q.state != .Connected || q.key != key { continue }
        for &asked in q.introductions {
            if !asked.waits || asked.key != p.key { continue }
            asked.waits = false
            introduction_send(q, p)
        }
    }
}

// Tells p where q is, or that nobody with this key is here.
@(private)
introduction_send :: proc(p, q: ^Peer, absent := Key{}) {
    if p.counter-p.tail >= RECORD_WINDOW { return }
    w := datagram_begin(p)
    if room(&w) < 1+KEY_BYTES+ADDRESS_BYTES+1+ADDRESSES*ADDRESS_BYTES { return }
    put_u8(&w, u8(Frame.Introduced))
    key, address, others := absent, Address{}, Address_List{}
    if q != nil { key, address, others = q.key, q.address, q.announced }
    put_bytes(&w, key[:])
    put_address(&w, address)
    put_addresses(&w, &others)
    datagram_send(p, &w, false)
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
    if r.failed { return false }
    for slot in e.slots {
        q := slot.peer
        if q == nil || q.state != .Connecting || q.key != key || q.handshake.coordinator != peer_handle(p) { continue }
        h := q.handshake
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
        for &old in h.candidates[h.candidate_count:] { old = {} }
        if first && h.candidates != before { h.next = e.now } // later ones wait their turn
    }
    a := e.desc.authorize
    if !p.introduces || a.check == nil || seen.kind == .None { return true }
    // Who comes with the invitation has a key that nobody knows yet.
    if e.invitation.secret == {} && !a.check(a.data, key, nil) { return true }
    key_send(p, .Agree, key)
    punch := [1]u8{u8(Packet.Punch)}
    send_copy(e, seen, punch[:])
    for address in list.items[:list.count] { if address.kind != .None { send_copy(e, address, punch[:]) } }
    return true
}
