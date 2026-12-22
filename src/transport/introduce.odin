package transport

// A coordinator introduces the peers connected to it: it tells each the addresses of the other,
// which are the one its datagrams come from and those the peer advertised. Both then send to all of
// them, which opens the way through their NATs. The coordinator learns keys and addresses. It
// cannot stand for either peer, whose keys the two check.

@(private) ADDRESSES :: 6

@(private)
Address_List :: struct {
    items: [ADDRESSES]Address,
    count: int,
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

// Tells a coordinator, over the connection to it, where else this endpoint can be reached: on its
// network, by a port its router maps, by IPv6. At most ADDRESSES; again when they change.
connection_advertise :: proc(e: ^Endpoint, c: Connection, addresses: []Address) -> Error {
    p := peer_from(e, c)
    if p == nil || p.state != .Connected { return .Gone }
    if len(addresses) > ADDRESSES { return .Too_Large }
    p.advertised = {count = len(addresses)}
    copy(p.advertised.items[:], addresses)
    p.addresses_due = true
    return nil
}

// An opener that waits asks again with each Initiate, so nothing here is sent twice for a loss.
@(private)
introduction_ask :: proc(p: ^Peer) {
    c := peer_from(p.endpoint, p.handshake.coordinator)
    if c == nil || c.state != .Connected || c.counter-c.tail >= RECORD_WINDOW { return }
    w := datagram_begin(c)
    if room(&w) < 1+KEY_BYTES { return }
    put_u8(&w, u8(Frame.Introduce))
    put_bytes(&w, p.key[:])
    datagram_send(c, &w, false)
}

@(private)
introduce :: proc(p: ^Peer, key: Key) {
    e := p.endpoint
    if !e.desc.coordinator || p.key == {} || p.state != .Connected { return }
    found := false
    for slot in e.slots {
        q := slot.peer
        if q == nil || q == p || q.state != .Connected || q.opened || q.key != key { continue }
        introduction_send(p, q)
        introduction_send(q, p)
        found = true
    }
    if !found { introduction_send(p, nil, key) }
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

// Only the end that chose the coordinator listens to it.
@(private)
introduced :: proc(p: ^Peer, r: ^Reader) -> bool {
    e := p.endpoint
    key: Key
    copy(key[:], take_bytes(r, KEY_BYTES))
    seen := take_address(r)
    list: Address_List
    take_addresses(r, &list) or_return
    if r.failed { return false }
    if !p.opened { return true }
    for slot in e.slots {
        q := slot.peer
        if q == nil || q.state != .Connecting || q.key != key || q.handshake.coordinator != peer_handle(p) { continue }
        h := q.handshake
        if seen.kind == .None { h.denied = .Absent; continue }
        if h.denied == .Absent { h.denied = .None }
        h.introduced = true
        before := h.candidate_count
        candidate_add(h, seen)
        for address in list.items[:list.count] { candidate_add(h, address) }
        if h.candidate_count > before { initiate_send(q) }
    }
    if e.desc.authorize.check == nil { return true }
    punch := [1]u8{u8(Packet.Punch)}
    if seen.kind != .None { send_copy(e, seen, punch[:]) }
    for address in list.items[:list.count] { if address.kind != .None { send_copy(e, address, punch[:]) } }
    return true
}
