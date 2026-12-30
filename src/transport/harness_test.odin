package transport

import "core:container/priority_queue"
import "core:testing"

// Endpoints on one simulated network that move through time together.
@(private)
World :: struct {
    sim: Sim_Network,
    endpoints: [dynamic]^Endpoint,
    keys: [dynamic]Key_Pair,
    admitted: bool, // what every authorize answers
    asked: int,     // how often
    claim: string,  // the last one
    peer: Key,
}

@(private) STEP :: 0.001

@(private)
world_init :: proc(w: ^World, count: int, desc := Endpoint_Desc{}, seed: u64 = 1, spare := 0) {
    sim_init(&w.sim, count+spare, seed) // the spare addresses are for NATs
    w.admitted = true
    for i in 0..<count {
        append(&w.keys, key_pair())
        append(&w.endpoints, new(Endpoint))
        world_endpoint(w, i, desc)
    }
}

// A budget with which every stream keeps the allowance it is promised and none grows.
@(private)
without_growth :: proc(desc: Endpoint_Desc) -> Endpoint_Desc {
    d := desc
    if d.max_streams == 0 { d.max_streams = 32 }
    d.peer_bytes = 0
    d.peer_bytes = -peer_pool(&d)
    return d
}

// Starts endpoint i, or starts it over.
@(private)
world_endpoint :: proc(w: ^World, i: int, desc := Endpoint_Desc{}) {
    d := desc
    d.transport = sim_transport(&w.sim, i)
    d.identity = w.keys[i]
    if d.protocol == "" { d.protocol = "test 1" }
    d.authorize = {w, proc(data: rawptr, peer: Key, claim: []u8) -> bool {
        w := (^World)(data)
        w.asked += 1
        w.peer = peer
        delete(w.claim)
        w.claim = clone(claim)
        return w.admitted
    }}
    ensure(endpoint_init(w.endpoints[i], d))
    w.endpoints[i].now = w.sim.now
}

@(private)
clone :: proc(bytes: []u8) -> string {
    copied := make([]u8, len(bytes))
    copy(copied, bytes)
    return string(copied)
}

@(private)
world_destroy :: proc(w: ^World) {
    for e in w.endpoints { endpoint_destroy(e); free(e) }
    sim_destroy(&w.sim)
    delete(w.endpoints)
    delete(w.keys)
    delete(w.claim)
}

// Both directions of every link.
@(private)
world_conditions :: proc(w: ^World, conditions: Link_Conditions) {
    for &endpoint in w.sim.endpoints { endpoint.line.conditions = conditions }
}

// Moves time and updates every endpoint. The events of each stay in its e.events.
@(private)
world_step :: proc(w: ^World, step := STEP) {
    w.sim.now += step
    for e in w.endpoints { endpoint_update(e, w.sim.now) }
}

@(private)
event_find :: proc(e: ^Endpoint, kind: Event_Kind) -> (event: Event, ok: bool) {
    for found in e.events { if found.kind == kind { return found, true } }
    return
}

// Steps until endpoint i reports an event of this kind.
@(private)
world_wait :: proc(w: ^World, i: int, kind: Event_Kind, seconds := 10.0) -> (event: Event, ok: bool) {
    for end := w.sim.now+seconds; w.sim.now < end; {
        world_step(w)
        if event, ok = event_find(w.endpoints[i], kind); ok { return }
    }
    return
}

// Connects endpoint `from` to endpoint `to`.
@(private)
world_connect :: proc(t: ^testing.T, w: ^World, from := 1, to := 0) -> (opener, acceptor: Connection, ok: bool) {
    err: Error
    opener, err = endpoint_connect(w.endpoints[from], {peer = w.keys[to].public, addresses = {address_memory(to)}})
    testing.expect_value(t, err, Error.None) or_return
    for _ in 0..<10_000 {
        world_step(w)
        if event, found := event_find(w.endpoints[to], .Connected); found { acceptor = event.connection }
        if acceptor != 0 { break }
    }
    ok = testing.expect(t, acceptor != 0, "both ends connect")
    return
}

// Bytes on a stream, for what is tested with a flow and not with messages: a message for each of so many. Takes what fits.
@(private) PIECE :: 500

@(private)
stream_write :: proc(e: ^Endpoint, stream: Stream, bytes: []u8) -> (count: int, err: Error) {
    if p, s := stream_find(e, stream); s == nil || s.finished || p.state != .Connected { return 0, .Gone }
    for count < len(bytes) {
        size := min(PIECE, len(bytes)-count)
        err = stream_send_message(e, stream, bytes[count:][:size])
        if err != nil { return count, nil if err == .Full else err }
        count += size
    }
    return
}

@(private)
stream_read :: proc(e: ^Endpoint, stream: Stream, buffer: []u8) -> (count: int, end: bool, err: Error) {
    for {
        message: []u8
        ok: bool
        message, ok, end, err = stream_read_message(e, stream, buffer[count:])
        if err == .Too_Large { err = nil }
        if !ok { return }
        count += len(message)
    }
    return
}

// Moves time straight to the next thing that happens, as an event loop does: a datagram arrives or
// an update is due. Only the endpoints it concerns are updated.
@(private)
world_next :: proc(w: ^World, most: f64) -> (updates: int) {
    next := w.sim.now+most
    for &endpoint in w.sim.endpoints {
        if priority_queue.len(endpoint.line.held) > 0 { next = min(next, priority_queue.peek(endpoint.line.held).time) }
    }
    for e in w.endpoints { next = min(next, e.now+endpoint_due(e)) }
    w.sim.now = max(next, w.sim.now)+1e-6
    for e, i in w.endpoints {
        arrives := false
        for &endpoint in w.sim.endpoints {
            for held in endpoint.line.held.queue { arrives ||= held.time <= w.sim.now && int(held.address.port) == i }
        }
        if arrives || len(w.sim.endpoints[i].arrived) > 0 || e.now+endpoint_due(e) <= w.sim.now {
            endpoint_update(e, w.sim.now)
            updates += 1
        } else {
            events_clear(e)
        }
    }
    return
}

// A transport that shows each datagram to hook, which may change it and says whether it goes on.
@(private)
Tap :: struct {
    inner: Transport,
    data: rawptr,
    sends, receives: proc(data: rawptr, datagram: ^Datagram) -> bool,
}

@(private)
tap_transport :: proc(tap: ^Tap) -> Transport {
    return {tap, proc(data: rawptr, batch: []Datagram) {
        tap := (^Tap)(data)
        for &datagram in batch {
            one := [1]Datagram{datagram}
            if tap.sends == nil || tap.sends(tap.data, &one[0]) { tap.inner.send(tap.inner.data, one[:]) }
        }
    }, proc(data: rawptr, batch: []Datagram) -> int {
        tap := (^Tap)(data)
        count := 0
        for count < len(batch) {
            if tap.inner.receive(tap.inner.data, batch[count:][:1]) == 0 { break }
            if tap.receives == nil || tap.receives(tap.data, &batch[count]) { count += 1 }
        }
        return count
    }}
}

// A NAT in front of an endpoint. It gives what the endpoint sends a public address, one for all or
// with per_destination one for each, and lets in only what comes from where that address has sent to.
// Nothing reaches the private address.
@(private)
Nat :: struct {
    sim: ^Sim_Network,
    next: int, // of the public addresses
    per_destination: bool,
    mappings: [dynamic]struct { public: int, to: Address, allowed: [dynamic]Address },
}

@(private)
nat_init :: proc(nat: ^Nat, w: ^World, i, first: int, per_destination := false) {
    nat^ = {sim = &w.sim, next = first, per_destination = per_destination}
    w.endpoints[i].desc.transport = {nat, nat_send, nat_receive}
}

@(private)
nat_destroy :: proc(nat: ^Nat) {
    for m in nat.mappings { delete(m.allowed) }
    delete(nat.mappings)
    nat^ = {} // what the endpoint still sends goes nowhere
}

// Forgets its mappings, as a router that restarts: the next datagram leaves from a new address.
@(private)
nat_rebind :: proc(nat: ^Nat) {
    for m in nat.mappings { delete(m.allowed) }
    clear(&nat.mappings)
}

@(private)
nat_send :: proc(data: rawptr, batch: []Datagram) {
    nat := (^Nat)(data)
    if nat.sim == nil { return }
    send: for datagram in batch {
        one := [1]Datagram{datagram}
        for &m in nat.mappings {
            if nat.per_destination && m.to != datagram.address { continue }
            append(&m.allowed, datagram.address)
            sim_send(&nat.sim.endpoints[m.public], one[:])
            continue send
        }
        append(&nat.mappings, type_of(nat.mappings[0]){public = nat.next, to = datagram.address})
        append(&nat.mappings[len(nat.mappings)-1].allowed, datagram.address)
        sim_send(&nat.sim.endpoints[nat.next], one[:])
        nat.next += 1
    }
}

@(private)
nat_receive :: proc(data: rawptr, batch: []Datagram) -> (count: int) {
    nat := (^Nat)(data)
    for &m in nat.mappings {
        for count < len(batch) && sim_receive(&nat.sim.endpoints[m.public], batch[count:][:1]) == 1 {
            for address in m.allowed { if address == batch[count].address { count += 1; break } }
        }
    }
    return
}
