package transport

import "core:strings"
import "core:testing"

// What the coordinator of a Pair sends and gets, all of it.
@(private)
Watch :: struct { tap: Tap, relayed, largest: int, readable: bool }

@(private)
watch_init :: proc(x: ^Watch, e: ^Endpoint) {
    look :: proc(data: rawptr, d: ^Datagram) -> bool {
        x := (^Watch)(data)
        if Packet(d.bytes[0]) == .Relay { x.relayed += 1 }
        x.largest = max(x.largest, len(d.bytes))
        x.readable ||= strings.contains(string(d.bytes), MARK)
        return true
    }
    x.tap = {inner = e.desc.transport, data = x, sends = look, receives = look}
    e.desc.transport = tap_transport(&x.tap)
}

@(private)
pair_relayed :: proc(p: ^Pair) -> bool { return pair_stats(p, 0).relayed && pair_stats(p, 1).relayed }

@(private)
pair_direct :: proc(p: ^Pair) -> bool { return !pair_stats(p, 0).relayed && !pair_stats(p, 1).relayed }

// The NATs let a hole be punched from now on, or no longer.
@(private)
pair_open :: proc(p: ^Pair, open: bool) {
    for &nat in p.nats {
        nat.per_destination = !open
        if !open { nat_rebind(&nat) }
    }
}

// A stream each way, and small messages, for so long. The bytes that arrived, and the longest that a message took.
@(private)
Traffic :: struct { streams: [2]Stream, sent, got: [2]int, delay: f64, intact: bool, next: f64 }

@(private)
traffic_run :: proc(t: ^testing.T, p: ^Pair, x: ^Traffic, seconds: f64, until: proc(p: ^Pair) -> bool = nil) -> f64 {
    // Every place of a stream has a known byte.
    data: [32 << 10]u8
    pattern: [2*len(data)]u8 = ---
    mark := MARK
    for &b, at in pattern { b = mark[at%len(mark)] }
    if x.streams == {} { x.intact = true; for i in 0..<2 { x.streams[i], _ = stream_open(p.w.endpoints[i+1], p.ends[i]) } }
    start := p.w.sim.now
    for p.w.sim.now-start < seconds {
        for i in 0..<2 {
            e := p.w.endpoints[i+1]
            if stats := pair_stats(p, i); stats.unacknowledged < 200 << 10 {
                n, _ := stream_write(e, x.streams[i], pattern[x.sent[i]%len(mark):][:len(data)])
                x.sent[i] += n
            }
            if p.w.sim.now >= x.next { stamp := p.w.sim.now; message_send(e, p.ends[i], 0, ([^]u8)(&stamp)[:8]) }
        }
        if p.w.sim.now >= x.next { x.next = p.w.sim.now+0.05 }
        world_step(&p.w)
        for i in 0..<2 {
            for event in p.w.endpoints[i+1].events {
                #partial switch event.kind {
                case .Disconnected: testing.expectf(t, false, "end %d lost it: %v", i, event.reason); return 0
                case .Message:
                    stamp: f64
                    copy(([^]u8)(&stamp)[:8], event.data)
                    x.delay = max(x.delay, p.w.sim.now-stamp)
                case .Stream:
                    if event.stream.id == x.streams[i].id { continue }
                    for {
                        n, _ := stream_read(p.w.endpoints[i+1], event.stream, data[:]) or_break
                        if n == 0 { break }
                        x.intact &&= string(data[:n]) == string(pattern[x.got[i]%len(mark):][:n])
                        x.got[i] += n
                    }
                }
            }
        }
        if until != nil && until(p) { break }
    }
    return p.w.sim.now-start
}

// Nothing gets through between the two, and they connect by way of the coordinator. It reads nothing, every
// datagram fits in the smallest MTU of IPv6, and what is sent keeps to the rate: nothing is dropped and small
// messages do not wait.
@(test)
the_relay_connects_who_nothing_else_does :: proc(t: ^testing.T) {
    p: Pair
    defer pair_destroy(&p)
    if !pair_init(t, &p, {relay = {enabled = true}}, per_destination = true) { return }
    testing.expect(t, pair_relayed(&p))
    hub := p.w.endpoints[0]
    watch: Watch
    watch_init(&watch, hub)
    x: Traffic
    traffic_run(t, &p, &x, 2)
    before := x.got
    x.delay = 0
    traffic_run(t, &p, &x, 10)
    for got, i in x.got {
        rate := f64(got-before[i])/10
        testing.expectf(t, rate > 0.7*64*1024 && rate < 64*1024, "end %d gets %.1f KiB/s", i, rate/1024)
    }
    testing.expect(t, x.intact)
    testing.expectf(t, x.delay < 0.15, "a message takes %.0f ms", x.delay*1e3)
    testing.expect_value(t, hub.stats.relay_dropped, 0)
    testing.expect(t, watch.relayed > 1000 && !watch.readable, "the coordinator reads nothing")
    testing.expectf(t, watch.largest > PACKET_BYTES-20 && watch.largest <= DATAGRAM_BYTES, "%d bytes", watch.largest)
    testing.expect(t, pair_stats(&p, 0).rate <= 64*1024)
    // It ends in order over the relay too.
    for i in 0..<2 { stream_reset(p.w.endpoints[i+1], x.streams[i]) }
    endpoint_disconnect(p.w.endpoints[2], p.ends[1], 7)
    event, found := world_wait(&p.w, 1, .Disconnected)
    testing.expect(t, found && event.reason == .Closed && event.code == 7)
}

// Two that send without regard for the rate get no more than it from the coordinator, and all together no
// more than the total.
@(test)
the_coordinator_holds_the_relay_to_its_rate :: proc(t: ^testing.T) {
    for total in ([]int{0, 48 << 10}) {
        limits := Relay_Desc{enabled = true, rate = 32 << 10, burst = 64 << 10, total = total}
        p: Pair
        defer pair_destroy(&p)
        if !pair_init(t, &p, {relay = limits}, per_destination = true) { return }
        for i in 0..<2 { peer_from(p.w.endpoints[i+1], p.hubs[i]).relay_rate = 1e9 }
        hub := p.w.endpoints[0]
        // An introduction tells the rate again.
        for i in 0..<2 { peer_from(p.w.endpoints[i+1], p.ends[i]).upgrade_at = 1e9 }
        start, before := p.w.sim.now, hub.stats.relayed
        x: Traffic
        traffic_run(t, &p, &x, 10)
        seconds, passed := p.w.sim.now-start, f64(hub.stats.relayed-before)
        both := f64(2*limits.rate if total == 0 else total)
        most := both*seconds+f64(2*limits.burst if total == 0 else limits.burst)
        testing.expectf(t, passed <= most, "%.0f KiB in %.0f s, of %.0f", passed/1024, seconds, most/1024)
        testing.expectf(t, passed > 0.6*both*seconds, "%.0f KiB in %.0f s: they still get their part", passed/1024, seconds)
        testing.expect(t, hub.stats.relay_dropped > 0 && x.intact)
    }
}

// A hole can be punched after all: the connection leaves the relay by itself within one try, while both send
// as fast as they may and the relay brings the newer datagrams. It stays direct, faster than the relay lets it.
@(test)
a_direct_path_takes_the_place_of_the_relay :: proc(t: ^testing.T) {
    for idle in ([2]bool{false, true}) {
        for latency in ([]f64{0.005, 0.02, 0.1}) {
            p: Pair
            defer pair_destroy(&p)
            if !pair_init(t, &p, {relay = {enabled = true}}, latency, per_destination = true) { return }
            x: Traffic
            if idle { for _ in 0..<3000 { world_step(&p.w) } } else { traffic_run(t, &p, &x, 3) }
            testing.expect(t, pair_relayed(&p), "it stays with what works")
            // The direct path is the slower one.
            for i in 3..<len(p.w.sim.endpoints) { p.w.sim.endpoints[i].line.conditions.latency = 2*latency }
            pair_open(&p, true)
            took := 0.0
            if idle {
                start := p.w.sim.now
                for p.w.sim.now-start < 8 && !pair_direct(&p) { world_step(&p.w) }
                took = p.w.sim.now-start
            } else { took = traffic_run(t, &p, &x, 8, pair_direct) }
            testing.expectf(t, pair_direct(&p) && took < RELAY_UPGRADE+1.5, "idle %v, %v s: it takes %.1f s", idle, latency, took)
            hub := p.w.endpoints[0]
            if idle { continue }
            traffic_run(t, &p, &x, 2)
            before, relayed := x.got, hub.stats.relayed
            traffic_run(t, &p, &x, 5, proc(p: ^Pair) -> bool { return !pair_direct(p) })
            testing.expect(t, pair_direct(&p), "it stays direct")
            testing.expect(t, x.intact && hub.stats.relayed == relayed)
            testing.expectf(t, f64(x.got[0]-before[0])/5 > 128 << 10, "%.0f KiB/s", f64(x.got[0]-before[0])/5/1024)
        }
    }
}

// The direct path of a connection closes for good, and it goes on over the relay before it is given up. Then
// one end changes its network while relayed.
@(test)
a_connection_falls_back_to_the_relay :: proc(t: ^testing.T) {
    p: Pair
    defer pair_destroy(&p)
    if !pair_init(t, &p, {relay = {enabled = true}}) { return }
    x: Traffic
    traffic_run(t, &p, &x, 3)
    testing.expect(t, pair_direct(&p))
    pair_open(&p, false)
    took := traffic_run(t, &p, &x, 5, pair_relayed)
    testing.expectf(t, pair_relayed(&p) && took < 2, "it takes %.2f s", took)
    traffic_run(t, &p, &x, 3)
    nat_rebind(&p.nats[1])
    before := x.got
    traffic_run(t, &p, &x, 3)
    testing.expect(t, pair_relayed(&p) && x.intact)
    testing.expectf(t, x.got[0]-before[0] > 64 << 10 && x.got[1]-before[1] > 64 << 10, "%v bytes after it moved", x.got-before)
}

// The relay serves the two it was made for, from their addresses. Others get nothing out of it, a datagram
// for a relay is not relayed again, and nobody makes an endpoint send by one that it was not told of.
@(test)
the_relay_serves_nobody_else :: proc(t: ^testing.T) {
    p: Pair
    defer pair_destroy(&p)
    if !pair_init(t, &p, {relay = {enabled = true}}, per_destination = true) { return }
    hub, client := p.w.endpoints[0], p.w.endpoints[2]
    testing.expect_value(t, pair_stats(&p, 1).address, address_memory(0))
    pair: Relay_Pair
    for r in hub.relays { if r.token != 0 { pair = r } }
    testing.expect(t, pair.token != 0)
    ends := [2]Address{peer_from(hub, pair.ends[0]).address, peer_from(hub, pair.ends[1]).address}
    send :: proc(e: ^Endpoint, token: u64, from: Address, inner: Packet) {
        bytes: [100]u8
        w := Writer{buffer = bytes[:]}
        put_u8(&w, u8(Packet.Relay))
        put_u64(&w, token)
        put_u8(&w, u8(inner))
        packet_receive(e, bytes[:], from)
    }
    was := hub.stats.relayed
    send(hub, pair.token, address_memory(90), .Data)
    send(hub, pair.token ~ 1 << 40, ends[0], .Data)
    send(hub, pair.token+1, ends[0], .Data)
    send(hub, 0, ends[0], .Data)
    testing.expect_value(t, hub.stats.relayed, was)
    send(hub, pair.token, ends[0], .Data)
    testing.expect_value(t, hub.stats.relayed, was+100)
    invalid := client.stats.invalid
    send(client, pair.token, address_memory(90), .Punch) // not from the coordinator
    send(client, pair.token, address_memory(0), .Relay)
    testing.expect_value(t, client.stats.invalid, invalid+2)
    // It says nothing on the wire, where a slot of another endpoint means nothing.
    buffer: [ADDRESS_BYTES]u8
    w := Writer{buffer = buffer[:]}
    put_address(&w, peer_from(client, p.ends[1]).address)
    r := Reader{rest = buffer[:]}
    testing.expect_value(t, take_address(&r), Address{})
    // Asked for once more, the pair is the same.
    a, b := peer_from(hub, pair.ends[0]), peer_from(hub, pair.ends[1])
    testing.expect_value(t, relay_pair(hub, b, a), pair.token)
    e: Endpoint
    for wrong in ([]Relay_Desc{{enabled = true, rate = -1}, {enabled = true, burst = 100}, {enabled = true, total = -1}}) {
        testing.expect(t, !endpoint_init(&e, {transport = client.desc.transport, coordinator = true, relay = wrong}))
    }
    testing.expect(t, !endpoint_init(&e, {transport = client.desc.transport, relay = {enabled = true}}), "only a coordinator relays")
}

// What the coordinator carries in a day ends, for one address before all the others, and comes back the next day.
@(test)
the_relay_has_so_much_for_a_day :: proc(t: ^testing.T) {
    e := Endpoint{desc = {relay = {day = 1000, address_day = 300}}, allocator = context.allocator}
    defer delete(e.relay_day.addresses)
    a, b := address_ip4(10, 0, 0, 1, 5), address_ip4(10, 0, 0, 2, 5)
    other_port := address_ip4(10, 0, 0, 1, 6)
    for _ in 0..<3 { testing.expect(t, relay_day_allows(&e, a, 100)); relay_day_spend(&e, a, 100) }
    testing.expect(t, !relay_day_allows(&e, a, 1) && !relay_day_allows(&e, other_port, 1) && relay_day_allows(&e, b, 300))
    e.relay_day.used = 900
    testing.expect(t, relay_day_allows(&e, b, 100) && !relay_day_allows(&e, b, 101))
    e.now = RELAY_DAY
    testing.expect(t, relay_day_allows(&e, a, 300))
    testing.expect_value(t, e.relay_day.used, 0)

    // Two that were connected stay without a way once it is spent.
    p: Pair
    defer pair_destroy(&p)
    if !pair_init(t, &p, {relay = {enabled = true, day = 100 << 10}}, per_destination = true) { return }
    testing.expect(t, pair_relayed(&p))
    hub := p.w.endpoints[0]
    data: [900]u8
    for i := 0; i < 5000 && hub.stats.relay_dropped == 0; i += 1 { message_send(p.w.endpoints[1], p.ends[0], 0, data[:]); world_step(&p.w) }
    testing.expectf(t, hub.stats.relay_dropped > 0 && hub.stats.relayed <= 100 << 10 && hub.stats.relayed > 90 << 10, "%d", hub.stats.relayed)
}
