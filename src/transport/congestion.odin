package transport

import "core:math"

// The rate control of Mirai's net/: doubles until the path shows a queue, then grows by a fixed
// amount and falls when a queue shows again.

@(private) Rate_Mark :: struct {}
@(private) Rate_Round :: struct {}

@(private) CC_START :: 256 << 10
@(private) CC_LEAST :: 16 << 10
@(private) CC_MOST :: 1 << 30
@(private) CC_GROWTH :: 2 << 20
@(private) CC_QUEUE_DELAY :: 0.02
@(private) CC_WINDOW :: 60.0

@(private)
Congestion :: struct {
    rate, window: f64,
    starting, limited: bool,
    min_rtt, window_min, window_time, time, sum, squares: f64,
    samples: int,
    acked, lost, delivered: f64,
}

@(private)
congestion_init :: proc(p: ^Peer) {
    now := p.endpoint.now
    p.congestion = {rate = CC_START, window = max(f64), starting = true, window_time = now, time = now}
    p.tokens = CC_START*PACE_BURST
}
@(private)
congestion_sent :: proc(p: ^Peer, sent: ^Sent) { p.congestion.limited ||= p.tokens <= f64(sent.bytes) }
@(private)
congestion_acked :: proc(p: ^Peer, sent: ^Sent, round: ^Rate_Round) {
    p.congestion.acked += 1
    p.congestion.delivered += f64(sent.bytes)
}
@(private)
congestion_round :: proc(p: ^Peer, round: ^Rate_Round) {}
@(private)
congestion_lost :: proc(p: ^Peer, sent: ^Sent) { p.congestion.lost += 1 }
@(private)
congestion_idle :: proc(p: ^Peer) {}
@(private)
congestion_rtt :: proc(p: ^Peer, sample: f64) {
    p.congestion.sum += sample
    p.congestion.squares += sample*sample
    p.congestion.samples += 1
}

@(private)
congestion_update :: proc(p: ^Peer) {
    c := &p.congestion
    now := p.endpoint.now
    elapsed := now-c.time
    if elapsed < (max(2*p.rtt, 0.02, 4*PACKET_BYTES/c.rate) if p.rtt > 0 else 0.1) { return }
    n := f64(c.samples)
    mean := c.sum/n if n > 0 else 0
    spread := math.sqrt(max(c.squares-n*mean*mean, 0)/(n-1)/n) if n > 1 else p.rtt_variance
    if n > 0 {
        if c.min_rtt == 0 || mean+spread < c.min_rtt { c.min_rtt = mean+spread }
        if c.window_min == 0 || mean+spread < c.window_min { c.window_min = mean+spread }
    }
    queued := n > 0 && mean-spread-c.min_rtt > CC_QUEUE_DELAY+2*PACKET_BYTES/c.rate
    overrun := c.acked+c.lost >= 16 && c.lost > 0.2*(c.acked+c.lost)
    if queued || overrun {
        congested := overrun || c.lost > 0.02*(c.acked+c.lost)
        c.rate = clamp(min(c.rate, c.delivered/elapsed)*(0.7 if congested else 0.8), CC_LEAST, CC_MOST)
        c.starting = c.delivered/elapsed < CC_LEAST
        if c.starting { c.rate = CC_START }
    } else if c.limited && c.acked > 0 {
        c.rate = min(c.rate*2 if c.starting else c.rate+min(CC_GROWTH*min(elapsed, 1), c.rate/4), CC_MOST)
    }
    if now-c.window_time > CC_WINDOW {
        if c.window_min > 0 { c.min_rtt = c.window_min }
        c.window_min, c.window_time = 0, now
    }
    p.reorder -= p.reorder*min(elapsed/8, 1)
    c.time, c.sum, c.squares, c.samples, c.limited = now, 0, 0, 0, false
    c.acked, c.lost, c.delivered = 0, 0, 0
}
