package transport

import "core:math/rand"

// BBR (Cardwell et al., version 1): the connection measures the most bytes per second the path
// delivered in the last rounds and its shortest round trip, sends at that rate and keeps about what
// the path holds in flight. A loss changes neither, so a link that drops datagrams at random keeps
// its rate. Every eight round trips it sends a quarter faster for one, to find more, and then
// slower until no more is in flight than the path holds, as version 2 does: a queue never stays.
//
// The start doubles the rate each round until the path shows a queue. BBR alone notices three rounds
// late, with a long queue built: the round trip that grew ends the start first, as HyStart++
// (RFC 9406) judges it.

@(private) BBR_ROUNDS :: 10
@(private) BBR_START_GAIN :: 2.77
@(private) BBR_CYCLE :: [8]f64{1.25, 0.75, 1, 1, 1, 1, 1, 1}
@(private) BBR_WINDOW_GAIN :: 2.0
@(private) BBR_START_WINDOW_GAIN :: 1.7 // 2 in BBR: the start then queues at most 0.7 of a round trip
@(private) BBR_MARGIN :: 0.99 // what rounding makes the path look faster than it is
@(private) BBR_LEAST_WINDOW :: 32*PACKET_BYTES
@(private) BBR_QUANTUM :: 0.001 // seconds of the rate in flight besides, for loops that wake each millisecond
@(private) BBR_LEAST_RATE :: 4 << 10
@(private) BBR_START_RATE :: 1 << 20 // bytes per second until the first round trip is known
@(private) BBR_ROUND_TRIP_SECONDS :: 10.0 // the shortest round trip is measured anew after these
@(private) BBR_PROBE_SECONDS :: 0.2
@(private) HYSTART_SAMPLES :: 8
@(private) STEADY_ROUNDS :: 2 // the one measured was sent in the one before

@(private)
Bbr_Mode :: enum u8 { Start, Drain, Cruise, Round_Trip }

@(private)
Congestion :: struct {
    rate, window: f64, // bytes per second, and bytes in flight
    mode: Bbr_Mode,
    delivered: u64, // bytes acknowledged
    delivered_time, first_sent: f64,
    idle_until: u64, // delivered when what was sent short of data is acknowledged
    // The most delivered in each of the last rounds. A round ends when what is sent now is acknowledged.
    best: [BBR_ROUNDS]f64,
    round, round_end: u64,
    full_best: f64,
    full_rounds: int,
    min_rtt, min_rtt_time: f64,
    round_rtt, last_rtt: f64, // the shortest of this round, and of the one before
    round_samples: int,
    phase: int,
    phase_time: f64,
    steady: int, // rounds that began and ended at the rate itself
    lost, overflowed: bool, // something in this round, and to a queue that has stood since
    probe_end: f64,
}

// The state when a datagram was sent, from which its acknowledgement measures the delivery rate.
@(private)
Rate_Mark :: struct {
    delivered: u64,
    delivered_time, first_sent: f64,
    idle: bool,
}

// The newest datagram an acknowledgement took.
@(private)
Rate_Round :: struct {
    using mark: Rate_Mark,
    sent: f64,
    any: bool,
}

@(private)
congestion_init :: proc(p: ^Peer) {
    now := p.endpoint.now
    p.congestion = {rate = BBR_START_RATE, window = BBR_LEAST_WINDOW, delivered_time = now, first_sent = now}
    p.tokens = BBR_START_RATE*PACE_BURST
}

// The connection goes on over another path, of which nothing is known. What was delivered keeps its count,
// as datagrams that are out refer to it.
@(private)
congestion_restart :: proc(p: ^Peer) {
    delivered := p.congestion.delivered
    congestion_init(p)
    p.congestion.delivered, p.congestion.round_end = delivered, delivered
    p.rtt, p.rtt_variance, p.latest_rtt, p.reorder = 0, 0, 0, 0
}

@(private)
congestion_sent :: proc(p: ^Peer, sent: ^Sent) {
    c := &p.congestion
    if p.in_flight == 0 { c.first_sent, c.delivered_time = sent.time, sent.time }
    sent.rate = {c.delivered, c.delivered_time, c.first_sent, c.delivered < c.idle_until}
}

// The connection has nothing more to send: what is in flight does not measure the path.
@(private)
congestion_idle :: proc(p: ^Peer) {
    if !window_full(p) { p.congestion.idle_until = p.congestion.delivered+u64(p.in_flight)+1 }
}

@(private)
congestion_acked :: proc(p: ^Peer, sent: ^Sent, round: ^Rate_Round) {
    c := &p.congestion
    c.delivered += u64(sent.bytes)
    c.delivered_time = p.endpoint.now
    if !round.any || sent.time > round.sent {
        round^ = {mark = sent.rate, sent = sent.time, any = true}
    }
}

@(private)
congestion_rtt :: proc(p: ^Peer, sample: f64) {
    c := &p.congestion
    c.round_rtt = min(c.round_rtt, sample) if c.round_samples > 0 else sample
    c.round_samples += 1
    now := p.endpoint.now
    expired := now-c.min_rtt_time > BBR_ROUND_TRIP_SECONDS
    if c.min_rtt == 0 || sample <= c.min_rtt || expired {
        // Half of what the path holds shows the round trip without a queue of this connection's.
        if c.min_rtt > 0 && expired && sample > c.min_rtt && c.mode == .Cruise {
            c.mode = .Round_Trip
            c.probe_end = now+max(BBR_PROBE_SECONDS, p.rtt)
        }
        c.min_rtt, c.min_rtt_time = sample, now
    }
}

@(private)
bandwidth :: proc(c: ^Congestion) -> (best: f64) {
    for value in c.best { best = max(best, value) }
    return
}

// After each acknowledgement that took something.
@(private)
congestion_round :: proc(p: ^Peer, round: ^Rate_Round) {
    c := &p.congestion
    if !round.any { return }
    now := p.endpoint.now
    c.first_sent = round.sent
    starts := round.delivered >= c.round_end
    if starts {
        c.round_end = c.delivered
        // A round short of data shows what the application wrote and not what the path takes. It does not
        // push out one that did, or the rate would follow the application down.
        if !round.idle {
            c.round += 1
            c.best[c.round%BBR_ROUNDS] = 0
        }
        // A queue that lasted a whole round and overflowed says that together the connections on this
        // link claim more than there is: each kept its best rate of before, and the drops take most
        // from the smallest. Then only the last rate counts, which is this one's part. One measured
        // while sending slower or faster on purpose is not, nor is one of the round after. A queue that
        // only stands may be the work of others, and giving way to it would have no end.
        queued := c.mode == .Cruise && c.round_samples >= HYSTART_SAMPLES && c.round_rtt > c.min_rtt+queue_shown(c.min_rtt)
        c.overflowed = queued && (c.overflowed || c.lost)
        c.lost = false
        c.steady = c.steady+1 if c.mode == .Cruise && c.phase > 1 else 0
        if c.overflowed && c.steady > STEADY_ROUNDS {
            c.overflowed = false
            last := c.best[(c.round-1)%BBR_ROUNDS]
            c.best = {}
            c.best[(c.round-1)%BBR_ROUNDS] = last
        }
        p.reorder *= 15.0/16
    }
    // Acknowledgements that come together make the path look fast: the slower of sending and
    // delivering counts.
    interval := max(round.sent-round.first_sent, now-round.delivered_time)
    if interval > 0 && interval >= c.min_rtt {
        rate := f64(c.delivered-round.delivered)/interval
        if !round.idle || rate > bandwidth(c) { c.best[c.round%BBR_ROUNDS] = max(c.best[c.round%BBR_ROUNDS], rate) }
    }
    best := bandwidth(c)
    hold := best*(c.min_rtt+BBR_QUANTUM)
    switch c.mode {
    case .Start:
        queued := c.last_rtt > 0 && c.round_samples >= HYSTART_SAMPLES &&
            c.round_rtt >= c.last_rtt+queue_shown(c.last_rtt)
        if starts && !round.idle {
            if best >= c.full_best*1.25 { c.full_best, c.full_rounds = best, 0 } else { c.full_rounds += 1 }
        }
        if queued || c.full_rounds >= 3 { c.mode = .Drain }
    case .Drain:
        if f64(p.in_flight) <= hold { cruise(c, now) }
    case .Cruise:
        cycle := BBR_CYCLE
        gain := cycle[c.phase]
        elapsed := now-c.phase_time > c.min_rtt
        if gain > 1 { elapsed &&= f64(p.in_flight) >= gain*hold || round.idle || now-c.phase_time > 2*c.min_rtt }
        if gain < 1 { elapsed = f64(p.in_flight) <= hold }
        if elapsed { c.phase, c.phase_time = (c.phase+1)%len(BBR_CYCLE), now }
    case .Round_Trip:
        if now >= c.probe_end { cruise(c, now) }
    }
    if starts {
        c.last_rtt = c.round_rtt if c.round_samples >= HYSTART_SAMPLES else 0
        c.round_samples = 0
    }

    gain, window_gain := 1.0, BBR_WINDOW_GAIN
    switch c.mode {
    case .Start: gain, window_gain = BBR_START_GAIN, BBR_START_WINDOW_GAIN
    case .Drain: gain = 1/BBR_START_GAIN
    case .Cruise: cycle := BBR_CYCLE; gain = cycle[c.phase]
    case .Round_Trip: window_gain = 0.5
    }
    if best == 0 {
        c.rate = BBR_START_GAIN*BBR_LEAST_WINDOW/max(p.rtt, 0.001)
        return
    }
    c.rate = max(gain*best*BBR_MARGIN, BBR_LEAST_RATE)
    c.window = max(window_gain*hold, BBR_LEAST_WINDOW)
}

// How much longer a round trip is when it waits in a queue, by HyStart++.
@(private)
queue_shown :: proc(rtt: f64) -> f64 { return clamp(rtt/8, 0.004, 0.016) }

@(private)
cruise :: proc(c: ^Congestion, now: f64) {
    // Connections that share a path and look for more together would never even out. Any phase but
    // the one that drains.
    phase := rand.int_max(len(BBR_CYCLE)-1)
    c.mode, c.phase, c.phase_time = .Cruise, phase+1 if phase > 0 else 0, now
}
