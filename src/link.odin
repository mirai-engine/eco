package eco

import "core:c"
import "core:net"
import "core:time"
import tp "transport"

// What both ends of a connection share: the socket with the transport on it, a connection with its rights,
// and a stream for each call.

PROTOCOL :: "eco 5" // of everything the two computers say to each other through the transport, which is NX-WAN
BINARY_VERSION :: #config(ECO_VERSION, "dev")
VERSION_TEXT :: "Eco " + BINARY_VERSION + " (protocol " + PROTOCOL + ")"
STREAM_MAX :: 16
STREAM_BYTES :: 4 << 20
CONNECT_SECONDS :: 4.0
INSIDE :: 1
LAN_BROADCASTS_MAX :: 32
LAN_BROADCAST_DELAY :: 200*time.Millisecond
LAN_BROADCAST_REFRESH :: 2*time.Second
// One operation and its bytes. On a local stream its length goes before it in two bytes.
MESSAGE_MAX :: 16*1024
FRAME_MAX :: MESSAGE_MAX+2
#assert(MESSAGE_MAX < STREAM_BYTES && FRAME_MAX < 1 << 16)

Net :: struct {
    udp: tp.Udp,
    endpoint: tp.Endpoint, // stays where it is
    fd: c.int,
    // A listener with a coordinator has a second socket for the internet, and a connection may move from one
    // to the other. An address that the first heard from has INSIDE as its zone, and what goes there leaves by
    // it. Both sockets are IPv4, whose addresses have no zone of their own.
    // Keep LAN replies off the outbound mapping. On macOS a local exchange can make later sends to the public
    // relay on the same socket fail with EHOSTUNREACH.
    outside: tp.Udp,
    outside_fd: c.int,
    outside_first: bool,
    pairing: ^Server, // whose pairing packets come to the same ports
    // The port of a computer on this network, which may have another address by now.
    lan_port: u16,
    asked, sent, probed: time.Tick,
    broadcasts: [LAN_BROADCASTS_MAX]net.IP4_Address,
    broadcast_count: int,
    broadcasts_at: time.Tick,
    local: tp.Address, // that this computer reaches the internet from
    looked: time.Tick,
}

Link :: struct {
    net: ^Net,
    id: tp.Connection,
    closing: bool,
    streams: [STREAM_MAX]^Stream,
    // At the serving end, what the device at the other one may do.
    scope: c.int,
    binding: Binding,
    grant_expiry: u64,
    rights: u8,
    confined: bool,
    screen_used: Screen, // by the last single command, at screen_at
    screen_at: time.Tick,
    scope_key, client_key: [32]byte,
    invite: [32]byte, // it came to use this one, and does nothing else
}

Stream :: struct {
    id: tp.Stream,
    link: ^Link,
    began: time.Tick,
    application: rawptr,
    finished: bool, // the call is over and its last message on its way
    ended: bool,    // nothing more goes or comes
    pending: [dynamic]byte, // messages that found no room, each after its length in four bytes
}

seconds :: proc() -> f64 { return f64(time.tick_now()._nsec)/1e9 }

socket_open :: proc(udp: ^tp.Udp, bind: net.Endpoint) -> c.int {
    if !tp.udp_open(udp, tp.address_from_endpoint(bind)) { return -1 }
    fd := eco_socket_fd(uintptr(udp.socket))
    if fd < 0 || eco_fd_setup(fd, 1) < 0 || eco_fd_setup(eco_socket_fd(uintptr(udp.waker)), 1) < 0 {
        tp.udp_close(udp)
        return -1
    }
    return fd
}

// The rest of desc says who may connect and how many.
net_open :: proc(n: ^Net, bind: net.Endpoint, desc: tp.Endpoint_Desc) -> bool {
    n.fd = socket_open(&n.udp, bind)
    if n.fd < 0 { return false }
    d := desc
    d.transport = {n, net_send, net_receive}
    d.protocol, d.reserved = PROTOCOL, PAIR_MARKER
    // A coordinator has no streams: the least that the transport takes.
    if d.coordinator { d.max_streams, d.stream_bytes, d.peer_bytes = 1, 4 << 10, 2 << 20 }
    else { d.max_streams, d.stream_bytes, d.peer_bytes = STREAM_MAX, STREAM_BYTES, (4*STREAM_MAX+2)*STREAM_BYTES }
    d.connect_timeout = CONNECT_SECONDS
    if !tp.endpoint_init(&n.endpoint, d) { tp.udp_close(&n.udp); return false }
    return true
}

net_close :: proc(n: ^Net) {
    if !n.udp.open { return }
    tp.endpoint_destroy(&n.endpoint)
    tp.udp_close(&n.udp)
    tp.udp_close(&n.outside)
}

// Whether this computer is in another network now, or slept.
net_changed :: proc(n: ^Net) -> bool {
    first, slept := n.looked == {}, time.tick_since(n.looked) >= 10*time.Second
    if !first && time.tick_since(n.looked) < time.Second { return false }
    n.looked = time.tick_now()
    was := n.local
    n.local = tp.address_local(n.udp.address.kind, 1)
    changed := !first && n.local.kind != .None && (slept || n.local != was)
    if changed { n.broadcasts_at = {} }
    return changed
}

lan_broadcast_targets :: proc(port: u16, subnets: []net.IP4_Address, out: ^[LAN_BROADCASTS_MAX+1]tp.Address) -> []tp.Address {
    if port == 0 { return nil }
    all := tp.address_ip4(255, 255, 255, 255, int(port))
    out[0] = all
    count := 1
    for ip in subnets {
        if count >= len(out) { break }
        addr := tp.address_ip4(ip[0], ip[1], ip[2], ip[3], int(port))
        dup := false
        for prev in out[:count] { if prev == addr { dup = true; break } }
        if dup { continue }
        out[count] = addr
        count += 1
    }
    return out[:count]
}

net_broadcast_refresh :: proc(n: ^Net, now: time.Tick) {
    if n.broadcasts_at != {} && time.tick_diff(n.broadcasts_at, now) < LAN_BROADCAST_REFRESH { return }
    n.broadcasts_at = now
    if subnets, ok := subnet_broadcasts(); ok {
        n.broadcast_count = copy(n.broadcasts[:], subnets)
    }
}

net_inside :: proc(address: tp.Address) -> bool { return address.kind == .IP4 && address.zone == INSIDE }

// How long a loop may sleep, in milliseconds.
net_wait :: proc(n: ^Net, most: c.int) -> c.int {
    return min(most, c.int(min(tp.endpoint_due(&n.endpoint), 60)*1000+0.999))
}

// While a computer of this network does not answer at its address, what goes there also goes to every
// address of the network. Only the one with the pinned key can do anything with it, and the connection
// follows it to where it answers from.
net_send :: proc(data: rawptr, batch: []tp.Datagram) {
    n := cast(^Net)data
    if n.outside.open {
        for start := 0; start < len(batch); {
            inside := net_inside(batch[start].address)
            end := start+1
            for end < len(batch) && net_inside(batch[end].address) == inside { end += 1 }
            udp := &n.udp if inside else &n.outside
            tp.udp_transport(udp).send(udp, batch[start:end])
            start = end
        }
        return
    }
    tp.udp_transport(&n.udp).send(&n.udp, batch)
    if n.lan_port == 0 { return }
    now := time.tick_now()
    copies := n.probed == {} || time.tick_diff(n.probed, now) >= 100*time.Millisecond // a batch at a time, whole
    for datagram in batch {
        if datagram.address.port != n.lan_port { continue }
        if n.asked == {} || time.tick_diff(n.sent, now) > 2*time.Second { n.asked = now }
        n.sent = now
        if !copies || time.tick_diff(n.asked, now) < LAN_BROADCAST_DELAY { continue }
        n.probed = now
        net_broadcast_refresh(n, now)
        targets: [LAN_BROADCASTS_MAX+1]tp.Address
        copied: [LAN_BROADCASTS_MAX+1]tp.Datagram
        dests := lan_broadcast_targets(n.lan_port, n.broadcasts[:n.broadcast_count], &targets)
        for addr, i in dests { copied[i] = {addr, datagram.bytes} }
        tp.udp_transport(&n.udp).send(&n.udp, copied[:len(dests)])
    }
}

net_receive :: proc(data: rawptr, batch: []tp.Datagram) -> int {
    n := cast(^Net)data
    if !n.outside.open { return socket_receive(n, &n.udp, batch) }
    // Each in turn takes what it has first, so that neither keeps the other waiting.
    n.outside_first = !n.outside_first
    first, second := &n.udp, &n.outside
    if n.outside_first { first, second = second, first }
    count := socket_receive(n, first, batch)
    return count+socket_receive(n, second, batch[count:])
}

socket_receive :: proc(n: ^Net, udp: ^tp.Udp, batch: []tp.Datagram) -> int {
    if len(batch) == 0 { return 0 }
    count := tp.udp_transport(udp).receive(udp, batch)
    kept := 0
    for &datagram in batch[:count] {
        if n.outside.open && udp == &n.udp && datagram.address.kind == .IP4 { datagram.address.zone = INSIDE }
        if n.lan_port != 0 && datagram.address.port == n.lan_port { n.asked = {} }
        if n.pairing != nil && len(datagram.bytes) >= 4 && string(datagram.bytes[:4]) == PAIR_MARKER {
            from, _ := tp.address_to_endpoint(datagram.address)
            receive_pairing(n.pairing, udp.socket, datagram.bytes, from)
            continue
        }
        batch[kept] = datagram
        kept += 1
    }
    return kept
}

link_remote :: proc(link: ^Link) -> net.Endpoint {
    stats, _ := tp.connection_stats(&link.net.endpoint, link.id)
    remote, _ := tp.address_to_endpoint(stats.address)
    return remote
}

new_stream :: proc(link: ^Link, id: tp.Stream) -> ^Stream {
    return new_clone(Stream{id = id, link = link, began = time.tick_now()})
}

// The other end hears that it is over, unless both said so.
free_stream :: proc(stream: ^Stream) {
    if stream.link.net != nil { _ = tp.stream_reset(&stream.link.net.endpoint, stream.id) }
    delete(stream.pending)
    free(stream)
}

send_message :: proc(stream: ^Stream, opcode: u8, payload: []byte = nil) -> bool {
    if len(payload) >= MESSAGE_MAX { return false }
    message: [4+MESSAGE_MAX]byte = ---
    size := 1+len(payload)
    message[4] = opcode
    copy(message[5:], payload)
    if len(stream.pending) == 0 && stream.link.net != nil {
        err := tp.stream_send_message(&stream.link.net.endpoint, stream.id, message[4:][:size])
        if err == nil { return true }
        if err != .Full { stream.ended = true; return false }
    }
    put_u32(message[:], u32(size))
    append(&stream.pending, ..message[:4+size])
    return true
}

// Whether there is room for more: a source is only read then.
stream_ready :: proc(stream: ^Stream) -> bool {
    used := 0
    for used < len(stream.pending) && stream.link.net != nil {
        size := int(get_u32(stream.pending[used:]))
        err := tp.stream_send_message(&stream.link.net.endpoint, stream.id, stream.pending[used+4:][:size])
        if err == .Full { break }
        if err != nil { stream.ended = true; break }
        used += 4+size
    }
    remove_range(&stream.pending, 0, used)
    return len(stream.pending) == 0 && !stream.ended
}

// Nil when none is whole yet. A peer that breaks the format ends its stream.
read_message :: proc(stream: ^Stream, buffer: []byte) -> []byte {
    if stream.link.net == nil { return nil }
    message, ok, end, err := tp.stream_read_message(&stream.link.net.endpoint, stream.id, buffer)
    if end || err != nil || ok && len(message) == 0 { stream.ended = true; return nil }
    return message if ok else nil
}
