package eco

import "core:c"
import "core:net"
import "core:time"
import tp "transport"

// What both ends of a connection share: the socket with the transport on it, a connection with its rights,
// and a stream for each call.

PROTOCOL :: "eco 4" // of everything the two computers say to each other through the transport
STREAM_MAX :: 16
STREAM_BYTES :: 4 << 20
CONNECT_SECONDS :: 4.0
// One operation and its bytes. On a local stream its length goes before it in two bytes.
MESSAGE_MAX :: 16*1024
FRAME_MAX :: MESSAGE_MAX+2
#assert(MESSAGE_MAX < STREAM_BYTES && FRAME_MAX < 1 << 16)

Net :: struct {
    udp: tp.Udp,
    endpoint: tp.Endpoint, // stays where it is
    fd: c.int,
    pairing: ^Server, // whose pairing packets come to the same port
    // The port of a computer on this network, which may have another address by now.
    lan_port: u16,
    asked, sent, probed: time.Tick,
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
    scope_key, client_key: [32]byte,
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

// The rest of desc says who may connect and how many.
net_open :: proc(n: ^Net, bind: net.Endpoint, desc: tp.Endpoint_Desc) -> bool {
    if !tp.udp_open(&n.udp, tp.address_from_endpoint(bind)) { return false }
    n.fd = eco_socket_fd(uintptr(n.udp.socket))
    d := desc
    d.transport = {n, net_send, net_receive}
    d.protocol = PROTOCOL
    d.max_streams, d.stream_bytes = STREAM_MAX, STREAM_BYTES
    d.peer_bytes = (4*STREAM_MAX+2)*STREAM_BYTES
    d.connect_timeout = CONNECT_SECONDS
    if n.fd < 0 || eco_fd_setup(n.fd, 1) < 0 || eco_fd_setup(eco_socket_fd(uintptr(n.udp.waker)), 1) < 0 ||
       !tp.endpoint_init(&n.endpoint, d) {
        tp.udp_close(&n.udp)
        return false
    }
    return true
}

net_close :: proc(n: ^Net) {
    if !n.udp.open { return }
    tp.endpoint_destroy(&n.endpoint)
    tp.udp_close(&n.udp)
}

// How long a loop may sleep, in milliseconds.
net_wait :: proc(n: ^Net, most: c.int) -> c.int {
    return min(most, c.int(min(tp.endpoint_due(&n.endpoint), 60)*1000+0.999))
}

// While a computer of this network does not answer at its address, what goes there also goes to every
// address of the network. Only the one with the pinned key can do anything with it, and the connection
// follows it to where it answers from.
net_send :: proc(data: rawptr, batch: []tp.Datagram) {
    n := cast(^Net)data
    tp.udp_transport(&n.udp).send(&n.udp, batch)
    if n.lan_port == 0 { return }
    for datagram in batch {
        if datagram.address.port != n.lan_port { continue }
        now := time.tick_now()
        if n.asked == {} || time.tick_diff(n.sent, now) > 2*time.Second { n.asked = now }
        n.sent = now
        if time.tick_diff(n.asked, now) < 400*time.Millisecond || time.tick_diff(n.probed, now) < 100*time.Millisecond { continue }
        n.probed = now
        copied := [1]tp.Datagram{{tp.address_ip4(255, 255, 255, 255, int(n.lan_port)), datagram.bytes}}
        tp.udp_transport(&n.udp).send(&n.udp, copied[:])
    }
}

net_receive :: proc(data: rawptr, batch: []tp.Datagram) -> int {
    n := cast(^Net)data
    count := tp.udp_transport(&n.udp).receive(&n.udp, batch)
    kept := 0
    for datagram in batch[:count] {
        if n.lan_port != 0 && datagram.address.port == n.lan_port { n.asked = {} }
        if n.pairing != nil && len(datagram.bytes) >= 4 && string(datagram.bytes[:4]) == PAIR_MARKER {
            from, _ := tp.address_to_endpoint(datagram.address)
            receive_pairing(n.pairing, n.udp.socket, datagram.bytes, from)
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
