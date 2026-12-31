#+build linux, darwin
package transport

import "core:net"
import "core:sys/posix"

@(private) UDP_BATCH :: 64

// Before the bind, lets an IPv6 socket carry IPv4 too.
@(private)
udp_dual_stack :: proc(socket: net.UDP_Socket) -> bool {
    off: i32
    return posix.setsockopt(posix.FD(socket), i32(posix.Protocol.IPV6), posix.Sock_Option(posix.IPV6_V6ONLY),
                            &off, size_of(off)) == .OK
}

@(private)
udp_buffer_size :: proc(socket: net.UDP_Socket, option: net.Socket_Option, size: int) -> bool {
    value := i32(size)
    return posix.setsockopt(posix.FD(socket), posix.SOL_SOCKET, posix.Sock_Option(option), &value, size_of(value)) == .OK
}

@(private)
udp_poll :: proc(u: ^Udp, milliseconds: int) -> (woken: bool) {
    fds := [2]posix.pollfd{{fd = posix.FD(u.socket), events = {.IN}}, {fd = posix.FD(u.waker), events = {.IN}}}
    return posix.poll(&fds[0], 2, i32(milliseconds)) > 0 && .IN in fds[1].revents
}

@(private)
udp_sockaddr :: proc "contextless" (to: Address, dual: bool, out: ^posix.sockaddr_storage) -> posix.socklen_t {
    size: posix.socklen_t
    out^ = {}
    if to.kind == .IP4 && !dual {
        a := (^posix.sockaddr_in)(out)
        a.sin_family, a.sin_port = .INET, u16be(to.port)
        ip := to.ip
        a.sin_addr = transmute(posix.in_addr)[4]u8{ip[0], ip[1], ip[2], ip[3]}
        size = size_of(posix.sockaddr_in)
    } else if to.kind == .IP4 || to.kind == .IP6 {
        a := (^posix.sockaddr_in6)(out)
        a.sin6_family, a.sin6_port, a.sin6_scope_id = .INET6, u16be(to.port), to.zone
        a.sin6_addr = transmute(posix.in6_addr)address_map(to)
        size = size_of(posix.sockaddr_in6)
    }
    when ODIN_OS == .Darwin { out.ss_len = u8(size) }
    return size
}

@(private)
udp_from_sockaddr :: proc "contextless" (from: ^posix.sockaddr_storage) -> Address {
    #partial switch from.ss_family {
    case .INET:
        a := (^posix.sockaddr_in)(from)
        ip := transmute([4]u8)a.sin_addr
        return address_ip4(ip[0], ip[1], ip[2], ip[3], int(a.sin_port))
    case .INET6:
        a := (^posix.sockaddr_in6)(from)
        address := address_unmap(transmute([16]u8)a.sin6_addr, u16(a.sin6_port))
        if address.kind == .IP6 { address.zone = u32(a.sin6_scope_id) }
        return address
    }
    return {}
}

// The batch calls of Linux and Darwin differ in name and in the header of a message.
@(private)
udp_send_batch :: proc(u: ^Udp, batch: []Datagram) {
    names: [UDP_BATCH]posix.sockaddr_storage = ---
    vectors: [UDP_BATCH]posix.iovec = ---
    messages: [UDP_BATCH]Batch_Message = ---
    rest := batch
    for len(rest) > 0 {
        count := 0
        for datagram in rest[:min(len(rest), UDP_BATCH)] {
            size := udp_sockaddr(datagram.address, u.dual, &names[count])
            if size == 0 { break }
            vectors[count] = {raw_data(datagram.bytes), uint(len(datagram.bytes))}
            messages[count] = batch_message(&names[count], size, &vectors[count])
            count += 1
        }
        if count == 0 { rest = rest[1:]; continue }
        sent := int(batch_send(posix.FD(u.socket), &messages[0], u32(count), 0))
        // One the system refuses, as to an unreachable address, is dropped and the rest go on.
        if sent > 0 {
            u.sent += u64(sent)
        } else {
            if posix.errno() == .EWOULDBLOCK || posix.errno() == .ENOBUFS { return }
            sent = 1
        }
        rest = rest[sent:]
    }
}

@(private)
udp_receive_batch :: proc(u: ^Udp, batch: []Datagram) -> int {
    names: [UDP_BATCH]posix.sockaddr_storage = ---
    vectors: [UDP_BATCH]posix.iovec = ---
    messages: [UDP_BATCH]Batch_Message = ---
    count := min(len(batch), UDP_BATCH)
    for i in 0..<count {
        vectors[i] = {raw_data(batch[i].bytes), uint(len(batch[i].bytes))}
        messages[i] = batch_message(&names[i], size_of(posix.sockaddr_storage), &vectors[i])
    }
    // An ICMP answer to an earlier send surfaces as an error on the next receive: skip those.
    for _ in 0..<8 {
        got := int(batch_receive(posix.FD(u.socket), &messages[0], u32(count)))
        if got > 0 {
            for i in 0..<got {
                size := min(int(messages[i].length), len(batch[i].bytes))
                batch[i] = {udp_from_sockaddr(&names[i]), batch[i].bytes[:size]}
            }
            return got
        }
        if got == 0 || posix.errno() == .EWOULDBLOCK || posix.errno() == .EINTR { return 0 }
    }
    return 0
}

// Starts connecting a socket. A datagram socket only takes the route and sends nothing.
@(private)
socket_connect :: proc(socket: net.UDP_Socket, address: Address) -> bool {
    name: posix.sockaddr_storage
    size := udp_sockaddr(address, false, &name)
    return size > 0 && posix.connect(posix.FD(socket), (^posix.sockaddr)(&name), size) == .OK
}
