package transport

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
world_init :: proc(w: ^World, count: int, desc := Endpoint_Desc{}, seed: u64 = 1) {
    sim_init(&w.sim, count, seed)
    w.admitted = true
    for i in 0..<count {
        append(&w.keys, key_pair())
        append(&w.endpoints, new(Endpoint))
        world_endpoint(w, i, desc)
    }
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
