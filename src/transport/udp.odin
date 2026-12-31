package transport

import "core:net"

// Largest datagram sent to a peer, or accepted from it: under the IPv6 minimum MTU once the IP and UDP headers are
// added, so no hop fragments it.
PACKET_BYTES :: 1200

// To send: bytes go to address. To receive: bytes is the buffer to fill, of DATAGRAM_BYTES, and comes back cut
// to what arrived from address.
Datagram :: struct {
    address: Address,
    bytes: []u8,
}

// How an endpoint exchanges datagrams, a batch at a time: a socket, a Sim_Network or a Conditioner.
// Neither blocks. send drops what the system does not take. receive fills the first datagrams and
// returns how many.
Transport :: struct {
    data: rawptr,
    send: proc(data: rawptr, batch: []Datagram),
    receive: proc(data: rawptr, batch: []Datagram) -> int,
}

UDP_BUFFER_BYTES :: 8 << 20

// waker is a socket on 127.0.0.1 that udp_wake sends a byte to.
Udp :: struct {
    socket, waker: net.UDP_Socket,
    open, dual: bool,
    sent: u64, // datagrams accepted by the local socket, including discovery probes
    address: Address,
    waker_endpoint: net.Endpoint,
}

// One dual-stack socket, or IPv4 alone on a system without IPv6.
udp_open_any :: proc(u: ^Udp, port: int) -> bool {
    if port < 0 || port > 65535 { return false }
    return udp_open(u, address_any6(port)) || udp_open(u, address_ip4(0, 0, 0, 0, port))
}

// Port 0 lets the system choose: u.address holds the result.
udp_open :: proc(u: ^Udp, bind: Address) -> bool {
    u^ = {}
    endpoint, valid := address_to_endpoint(bind)
    if !valid { return false }
    socket, err := net.make_unbound_udp_socket(.IP6 if bind.kind == .IP6 else .IP4)
    if err != nil { return false }
    dual := bind.kind == .IP6 && bind.ip == {}
    if (dual && !udp_dual_stack(socket)) || net.bind(socket, endpoint) != nil ||
       net.set_blocking(socket, false) != nil {
        net.close(socket)
        return false
    }
    waker, waker_err := net.make_bound_udp_socket(net.IP4_Loopback, 0)
    if waker_err != nil { net.close(socket); return false }
    if net.set_blocking(waker, false) != nil {
        net.close(socket)
        net.close(waker)
        return false
    }
    // A bulk transfer outruns the default buffers between two updates. A system that refuses a
    // size may take a smaller one.
    for option in ([?]net.Socket_Option{.Receive_Buffer_Size, .Send_Buffer_Size}) {
        for size := UDP_BUFFER_BYTES; size >= 256 << 10; size /= 2 {
            if udp_buffer_size(socket, option, size) { break }
        }
    }
    u.socket, u.waker, u.open, u.dual, u.address = socket, waker, true, dual, bind
    if bound, bound_err := net.bound_endpoint(socket); bound_err == nil { u.address.port = u16(bound.port) }
    u.waker_endpoint, _ = net.bound_endpoint(waker)
    return true
}

udp_close :: proc(u: ^Udp) {
    if u.open {
        net.close(u.socket)
        net.close(u.waker)
    }
    u^ = {}
}

udp_transport :: proc "contextless" (u: ^Udp) -> Transport {
    return {u, proc(data: rawptr, batch: []Datagram) { udp_send_batch((^Udp)(data), batch) },
            proc(data: rawptr, batch: []Datagram) -> int { return udp_receive_batch((^Udp)(data), batch) }}
}

// Blocks until a datagram waits, udp_wake was called since the last wait, or seconds pass.
udp_wait :: proc(u: ^Udp, seconds: f64) {
    if !(seconds > 0) || !udp_poll(u, int(min(seconds, 60)*1000+0.999)) { return }
    drain: [16]u8
    for {
        if _, _, err := net.recv_udp(u.waker, drain[:]); err != nil { break }
    }
}

// From any thread.
udp_wake :: proc(u: ^Udp) {
    signal := [1]u8{1}
    _, _ = net.send_udp(u.waker, signal[:], u.waker_endpoint)
}

@(private)
udp_send :: proc(u: ^Udp, to: Address, bytes: []u8) {
    batch := [1]Datagram{{to, bytes}}
    udp_send_batch(u, batch[:])
}

@(private)
udp_receive :: proc(u: ^Udp, buffer: []u8) -> (bytes: []u8, from: Address, ok: bool) {
    batch := [1]Datagram{{bytes = buffer}}
    if udp_receive_batch(u, batch[:]) == 0 { return }
    return batch[0].bytes, batch[0].address, true
}
