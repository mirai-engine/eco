package transport

import "base:runtime"
import "core:container/priority_queue"
import "core:math/rand"
import "core:time"

// What a link does to the datagrams that enter it.
Link_Conditions :: struct {
    latency, jitter: f64, // seconds; jitter is added or removed at random
    loss, duplicate, reorder: f32, // probabilities
    reorder_delay: f64, // seconds a reordered datagram is held back
    bandwidth: f64, // bytes per second, in order; 0 has no limit
    queue: f64, // seconds of datagrams that wait for bandwidth before the link drops more; 0 is 0.2
}

Link_Stats :: struct {
    sent, delivered, lost, duplicated, reordered, dropped: u64,
}

@(private)
Held :: struct {
    time: f64,
    order: u64,
    address: Address,
    size: int,
    bytes: [DATAGRAM_BYTES]u8,
}

// One direction of a link: the datagrams on their way, by when they arrive.
@(private)
Line :: struct {
    held: priority_queue.Priority_Queue(^Held),
    free_at: f64, // when the bandwidth has carried what entered
    order: u64,
    random: rand.Xoshiro256_Random_State,
    conditions: Link_Conditions,
    stats: Link_Stats,
    allocator: runtime.Allocator,
}

@(private)
line_init :: proc(l: ^Line, seed: u64, allocator: runtime.Allocator) {
    l.allocator = allocator
    rand.reset(seed, rand.xoshiro256_random_generator(&l.random))
    priority_queue.init(&l.held, proc(a, b: ^Held) -> bool {
        return a.time < b.time || a.time == b.time && a.order < b.order
    }, priority_queue.default_swap_proc(^Held), 64, allocator)
}

@(private)
line_destroy :: proc(l: ^Line) {
    for held in l.held.queue { free(held, l.allocator) }
    priority_queue.destroy(&l.held)
}

@(private)
line_push :: proc(l: ^Line, now: f64, address: Address, bytes: []u8) {
    random := rand.xoshiro256_random_generator(&l.random)
    c := l.conditions
    l.stats.sent += 1
    if rand.float32(random) < c.loss { l.stats.lost += 1; return }
    queued: f64
    if c.bandwidth > 0 {
        start := max(now, l.free_at)
        if start-now > (c.queue if c.queue > 0 else 0.2) { l.stats.dropped += 1; return }
        l.free_at = start+f64(len(bytes))/c.bandwidth
        queued = l.free_at-now
    }
    copies := 1
    if rand.float32(random) < c.duplicate { copies = 2; l.stats.duplicated += 1 }
    for _ in 0..<copies {
        delay := queued+c.latency+c.jitter*(rand.float64(random)*2-1)
        if rand.float32(random) < c.reorder { delay += c.reorder_delay; l.stats.reordered += 1 }
        held := new(Held, l.allocator)
        held.time, held.order, held.address = now+max(delay, 0), l.order, address
        held.size = copy(held.bytes[:], bytes)
        l.order += 1
        priority_queue.push(&l.held, held)
    }
}

// The next datagram that arrived by now, for the caller to free.
@(private)
line_pop :: proc(l: ^Line, now: f64) -> ^Held {
    if priority_queue.len(l.held) == 0 || priority_queue.peek(l.held).time > now { return nil }
    l.stats.delivered += 1
    return priority_queue.pop(&l.held)
}

@(private)
line_receive :: proc(l: ^Line, now: f64, batch: []Datagram) -> int {
    for &datagram, i in batch {
        held := line_pop(l, now)
        if held == nil { return i }
        datagram = {held.address, datagram.bytes[:copy(datagram.bytes, held.bytes[:held.size])]}
        free(held, l.allocator)
    }
    return len(batch)
}

// Endpoints in memory joined by links. The same seed and calls give the same run. The conditions of
// an endpoint act on what it sends. Time is now, which the caller moves.
Sim_Network :: struct {
    now: f64,
    endpoints: []Sim_Endpoint,
    allocator: runtime.Allocator,
}

Sim_Endpoint :: struct {
    network: ^Sim_Network,
    index: int,
    line: Line, // what this endpoint sent and has not arrived
    arrived: [dynamic]^Held,
}

sim_init :: proc(n: ^Sim_Network, endpoints: int, seed: u64 = 1, allocator := context.allocator) {
    n^ = {endpoints = make([]Sim_Endpoint, endpoints, allocator), allocator = allocator}
    for &endpoint, i in n.endpoints {
        endpoint.network, endpoint.index = n, i
        endpoint.arrived.allocator = allocator
        line_init(&endpoint.line, seed+u64(i)*7919, allocator)
    }
}

sim_destroy :: proc(n: ^Sim_Network) {
    for &endpoint in n.endpoints {
        line_destroy(&endpoint.line)
        for held in endpoint.arrived { free(held, n.allocator) }
        delete(endpoint.arrived)
    }
    delete(n.endpoints, n.allocator)
    n^ = {}
}

sim_transport :: proc(n: ^Sim_Network, endpoint: int) -> Transport {
    return {&n.endpoints[endpoint], sim_send, sim_receive}
}

@(private)
sim_send :: proc(data: rawptr, batch: []Datagram) {
    source := (^Sim_Endpoint)(data)
    for datagram in batch {
        if datagram.address.kind != .Memory || int(datagram.address.port) >= len(source.network.endpoints) { continue }
        line_push(&source.line, source.network.now, datagram.address, datagram.bytes)
    }
}

@(private)
sim_receive :: proc(data: rawptr, batch: []Datagram) -> int {
    target := (^Sim_Endpoint)(data)
    n := target.network
    for &source in n.endpoints {
        for held := line_pop(&source.line, n.now); held != nil; held = line_pop(&source.line, n.now) {
            to := &n.endpoints[held.address.port]
            held.address = address_memory(source.index)
            append(&to.arrived, held)
        }
    }
    count := min(len(batch), len(target.arrived))
    for held, i in target.arrived[:count] {
        batch[i] = {held.address, batch[i].bytes[:copy(batch[i].bytes, held.bytes[:held.size])]}
        free(held, n.allocator)
    }
    remove_range(&target.arrived, 0, count)
    return count
}

// Another transport behind a link: a socket that acts like a distant one. The conditions act on each
// direction, so a round trip takes twice the latency.
Conditioner :: struct {
    inner: Transport,
    start: time.Tick,
    out, back: Line,
}

conditioner_init :: proc(c: ^Conditioner, inner: Transport, conditions: Link_Conditions, seed: u64 = 1,
                         allocator := context.allocator) {
    c^ = {inner = inner, start = time.tick_now()}
    line_init(&c.out, seed, allocator)
    line_init(&c.back, seed+1, allocator)
    c.out.conditions, c.back.conditions = conditions, conditions
}

// Sends what it still holds: the last datagram of an endpoint is its goodbye.
conditioner_destroy :: proc(c: ^Conditioner) {
    conditioner_flush(c, max(f64))
    line_destroy(&c.out)
    line_destroy(&c.back)
    c^ = {}
}

conditioner_transport :: proc(c: ^Conditioner) -> Transport {
    return {c, conditioner_send, conditioner_receive}
}

@(private)
conditioner_flush :: proc(c: ^Conditioner, now: f64) {
    for held := line_pop(&c.out, now); held != nil; held = line_pop(&c.out, now) {
        batch := [1]Datagram{{held.address, held.bytes[:held.size]}}
        c.inner.send(c.inner.data, batch[:])
        free(held, c.out.allocator)
    }
}

@(private)
conditioner_send :: proc(data: rawptr, batch: []Datagram) {
    c := (^Conditioner)(data)
    now := time.duration_seconds(time.tick_since(c.start))
    for datagram in batch { line_push(&c.out, now, datagram.address, datagram.bytes) }
    conditioner_flush(c, now)
}

@(private)
conditioner_receive :: proc(data: rawptr, batch: []Datagram) -> int {
    c := (^Conditioner)(data)
    now := time.duration_seconds(time.tick_since(c.start))
    conditioner_flush(c, now)
    buffer: [DATAGRAM_BYTES]u8
    for {
        one := [1]Datagram{{bytes = buffer[:]}}
        if c.inner.receive(c.inner.data, one[:]) == 0 { break }
        line_push(&c.back, now, one[0].address, one[0].bytes)
    }
    return line_receive(&c.back, now, batch)
}
