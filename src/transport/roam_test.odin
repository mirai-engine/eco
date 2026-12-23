package transport

import "core:testing"

// Endpoints 1, which accepts, and 2, which opened, each behind a NAT of its own that lets in only who it
// sent to, and connected through the coordinator 0.
@(private)
Pair :: struct {
    w: World,
    nats: [2]Nat,
    hubs: [2]Connection, // to the coordinator
    ends: [2]Connection, // to each other
}

@(private)
pair_init :: proc(t: ^testing.T, p: ^Pair, desc: Endpoint_Desc, latency := 0.02, per_destination := false, seed: u64 = 1) -> bool {
    d := desc
    d.coordinator = true
    world_init(&p.w, 3, d, seed, spare = 80)
    world_conditions(&p.w, {latency = latency})
    for &nat, i in p.nats { nat_init(&nat, &p.w, i+1, 3+40*i, per_destination) }
    // Only the first is a listener.
    p.w.endpoints[2].desc.authorize = {}
    for &hub, i in p.hubs { hub, _, _ = world_connect(t, &p.w, i+1, 0) }
    connection_advertise(p.w.endpoints[1], p.hubs[0], {})
    for _ in 0..<200 { world_step(&p.w) }
    p.ends[1], _ = endpoint_connect(p.w.endpoints[2], {peer = p.w.keys[1].public, coordinator = p.hubs[1]})
    event, found := world_wait(&p.w, 1, .Connected)
    p.ends[0] = event.connection
    return testing.expect(t, found, "the two connect")
}

@(private)
pair_destroy :: proc(p: ^Pair) {
    for &nat in p.nats { nat_destroy(&nat) }
    world_destroy(&p.w)
}

@(private)
pair_stats :: proc(p: ^Pair, i: int) -> Connection_Stats {
    stats, _ := connection_stats(p.w.endpoints[i+1], p.ends[i])
    return stats
}

// Whether the two are connected where the NAT of each has its address now.
@(private)
pair_found :: proc(p: ^Pair) -> bool {
    for i in 0..<2 {
        other := p.nats[1-i]
        if len(other.mappings) == 0 || pair_stats(p, i).address != address_memory(other.mappings[0].public) { return false }
    }
    return true
}

@(private) Moves :: enum { Opener, Acceptor, Both }

// The router of one end, or of both, gives it another address while one of the two sends. The coordinator tells
// the other where it went, and a message arrives again within a second, or a little more when both moved. No datagram reaches an end behind
// a new address before it sends one itself: one with nothing to say has to hear of its network.
@(test)
two_behind_nats_find_each_other_when_one_moves :: proc(t: ^testing.T) {
    for moves in Moves {
        for sender in 0..<2 {
            for latency in ([]f64{0.005, 0.02, 0.05}) {
                p: Pair
                defer pair_destroy(&p)
                if !pair_init(t, &p, {}, latency) { return }
                for _ in 0..<1000 { world_step(&p.w) }
                testing.expect(t, pair_found(&p))
                // As for two that did not need it to connect.
                if latency == 0.02 {
                    peer_from(p.w.endpoints[2], p.ends[1]).coordinator = 0
                    testing.expect_value(t, connection_coordinator(p.w.endpoints[2], p.ends[1], p.hubs[1]), Error.None)
                }
                before := pair_stats(&p, 1-sender)
                if moves != .Opener { nat_rebind(&p.nats[0]) }
                if moves != .Acceptor { nat_rebind(&p.nats[1]) }
                silent := 1-sender
                if moves == .Both || (moves == .Opener) == (silent == 1) { endpoint_network_changed(p.w.endpoints[silent+1]) }
                start, arrived := p.w.sim.now, 0.0
                s, _ := stream_open(p.w.endpoints[sender+1], p.ends[sender])
                stream_write(p.w.endpoints[sender+1], s, {1})
                for p.w.sim.now-start < 3 {
                    world_step(&p.w)
                    for e in p.w.endpoints { testing.expect(t, !connection_ended(e)) }
                    if _, found := event_find(p.w.endpoints[2-sender], .Stream); found && arrived == 0 { arrived = p.w.sim.now-start }
                }
                testing.expectf(t, arrived > 0 && arrived < (1.5 if moves == .Both else 1), "%v moved, %d sends, %v s: it arrives after %.3f s", moves, sender, latency, arrived)
                testing.expectf(t, pair_found(&p), "%v moved, %d sends: both are where the other is", moves, sender)
                testing.expect(t, pair_stats(&p, 1-sender).packets_received-before.packets_received < 40)
            }
        }
    }
}

// A bulk stream that goes one way while an end moves again and again never stalls for long, with losses.
@(test)
a_stream_goes_on_when_an_end_behind_a_nat_moves :: proc(t: ^testing.T) {
    for moved in 0..<2 {
        p: Pair
        defer pair_destroy(&p)
        if !pair_init(t, &p, {}) { return }
        world_conditions(&p.w, {latency = 0.02, loss = 0.02, bandwidth = 2.5e6})
        s, _ := stream_open(p.w.endpoints[1], p.ends[0])
        data: [64 << 10]u8
        last, moves, stall := p.w.sim.now, p.w.sim.now+1.5, 0.0
        for end := p.w.sim.now+12; p.w.sim.now < end; {
            stream_write(p.w.endpoints[1], s, data[:])
            if p.w.sim.now >= moves { nat_rebind(&p.nats[moved]); moves += 3.0137 }
            world_step(&p.w)
            for event in p.w.endpoints[2].events {
                testing.expect(t, event.kind != .Disconnected)
                if event.kind != .Stream { continue }
                for { n, _ := stream_read(p.w.endpoints[2], event.stream, data[:]) or_break; if n == 0 { break } }
                stall = max(stall, p.w.sim.now-last)
                last = p.w.sim.now
            }
        }
        testing.expectf(t, stall > 0 && stall < 1.5, "end %d moves, and it stalls for %.2f s", moved, stall)
    }
}

// Nobody says anything. The application of the end that moved knows that its network changed, and the two are
// together again at once. Without a word from it they only are when a silence of up to 20 s is over.
@(test)
an_idle_connection_follows_a_change_of_network :: proc(t: ^testing.T) {
    for moved in 0..<2 {
        for told in ([2]bool{true, false}) {
            p: Pair
            defer pair_destroy(&p)
            if !pair_init(t, &p, {}) { return }
            for _ in 0..<40_000 { world_step(&p.w) }
            nat_rebind(&p.nats[moved])
            p.w.endpoints[0].slots[moved].peer.announced = {}
            connection_advertise(p.w.endpoints[moved+1], p.hubs[moved], {address_memory(moved+1)})
            for _ in 0..<100 { world_step(&p.w) }
            p.w.endpoints[0].slots[moved].peer.announced = {}
            nat_rebind(&p.nats[moved])
            if told {
                endpoint_network_changed(p.w.endpoints[moved+1])
                testing.expect_value(t, endpoint_due(p.w.endpoints[moved+1]), 0)
            }
            start := p.w.sim.now
            for p.w.sim.now-start < 1 && !pair_found(&p) { world_step(&p.w) }
            took := p.w.sim.now-start
            testing.expectf(t, told == (took < 0.4), "end %d moved, told %v: %.3f s", moved, told, took)
            if told { testing.expect_value(t, p.w.endpoints[0].slots[moved].peer.announced.count, 1) }
        }
    }
}

// Who asks for a peer it has no connection with, and that does not know it, learns nothing.
@(test)
a_reconnect_tells_a_stranger_nothing :: proc(t: ^testing.T) {
    w: World
    world_init(&w, 3, {coordinator = true})
    defer world_destroy(&w)
    a, _, _ := world_connect(t, &w, 1, 0)
    connection_advertise(w.endpoints[1], a, {address_memory(1)})
    b, _, _ := world_connect(t, &w, 2, 0)
    for _ in 0..<300 { world_step(&w) }
    w.admitted = false
    spent := Spent{to = address_memory(2)}
    tap, back: Tap
    spent_tap(&tap, &spent, w.endpoints[1])
    told: Spent
    spent_tap(&back, &told, w.endpoints[0])
    key_send(peer_from(w.endpoints[2], b), .Reconnect, w.keys[1].public)
    for _ in 0..<300 { world_step(&w) }
    testing.expect_value(t, spent.there, 0)
    testing.expect(t, w.peer == w.keys[2].public, "it was asked about the stranger")
    // One to the peer that it asks for, and an acknowledgement to each.
    testing.expectf(t, told.datagrams <= 3, "%d datagrams", told.datagrams)
}
