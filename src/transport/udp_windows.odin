package transport

import "core:net"
import win "core:sys/windows"

@(private)
udp_dual_stack :: proc(socket: net.UDP_Socket) -> bool {
    off: win.DWORD
    return win.setsockopt(win.SOCKET(uintptr(socket)), win.IPPROTO_IPV6, win.IPV6_V6ONLY, &off, size_of(off)) == 0
}

@(private)
udp_buffer_size :: proc(socket: net.UDP_Socket, option: net.Socket_Option, size: int) -> bool {
    value := i32(size)
    return win.setsockopt(win.SOCKET(uintptr(socket)), win.SOL_SOCKET, i32(option), &value, size_of(value)) == 0
}

@(private)
udp_poll :: proc(u: ^Udp, milliseconds: int) -> (woken: bool) {
    fds := [2]win.WSA_POLLFD{
        {fd = win.SOCKET(uintptr(u.socket)), events = win.POLLRDNORM},
        {fd = win.SOCKET(uintptr(u.waker)), events = win.POLLRDNORM},
    }
    return win.WSAPoll(&fds[0], 2, i32(milliseconds)) > 0 && fds[1].revents & win.POLLRDNORM != 0
}

@(private)
udp_sockaddr :: proc "contextless" (to: Address, dual: bool, out: ^win.SOCKADDR_STORAGE_LH) -> i32 {
    out^ = {}
    if to.kind == .IP4 && !dual {
        a := (^win.sockaddr_in)(out)
        a.sin_family, a.sin_port = u16(win.AF_INET), u16be(to.port)
        ip := to.ip
        a.sin_addr = transmute(win.in_addr)[4]u8{ip[0], ip[1], ip[2], ip[3]}
        return size_of(win.sockaddr_in)
    }
    if to.kind != .IP4 && to.kind != .IP6 { return 0 }
    a := (^win.sockaddr_in6)(out)
    a.sin6_family, a.sin6_port = u16(win.AF_INET6), u16be(to.port)
    a.sin6_scope_id = win.c_ulong(to.zone)
    a.sin6_addr.s6_addr = address_map(to)
    return size_of(win.sockaddr_in6)
}

@(private)
udp_from_sockaddr :: proc "contextless" (from: ^win.SOCKADDR_STORAGE_LH) -> Address {
    switch from.ss_family {
    case u16(win.AF_INET):
        a := (^win.sockaddr_in)(from)
        ip := transmute([4]u8)a.sin_addr
        return address_ip4(ip[0], ip[1], ip[2], ip[3], int(a.sin_port))
    case u16(win.AF_INET6):
        a := (^win.sockaddr_in6)(from)
        address := address_unmap(a.sin6_addr.s6_addr, u16(a.sin6_port))
        if address.kind == .IP6 { address.zone = u32(a.sin6_scope_id) }
        return address
    }
    return {}
}

// Windows has no call for several datagrams.
@(private)
udp_send_batch :: proc(u: ^Udp, batch: []Datagram) {
    for datagram in batch {
        name: win.SOCKADDR_STORAGE_LH
        size := udp_sockaddr(datagram.address, u.dual, &name)
        if size == 0 { continue }
        if win.sendto(win.SOCKET(uintptr(u.socket)), raw_data(datagram.bytes), i32(len(datagram.bytes)), 0, &name, size) >= 0 {
            u.sent += 1
        }
    }
}

@(private)
udp_receive_batch :: proc(u: ^Udp, batch: []Datagram) -> int {
    for &datagram, i in batch {
        // An ICMP answer to an earlier send surfaces as an error on the next receive: skip those.
        received := false
        for _ in 0..<8 {
            name: win.SOCKADDR_STORAGE_LH
            size := i32(size_of(name))
            count := win.recvfrom(win.SOCKET(uintptr(u.socket)), raw_data(datagram.bytes), i32(len(datagram.bytes)), 0, &name, &size)
            if count >= 0 {
                datagram = {udp_from_sockaddr(&name), datagram.bytes[:count]}
                received = true
                break
            }
            if err := win.WSAGetLastError(); err == i32(win.WSAEWOULDBLOCK) || err == i32(win.WSAETIMEDOUT) { break }
        }
        if !received { return i }
    }
    return len(batch)
}

// Starts connecting a socket. A datagram socket only takes the route and sends nothing.
@(private)
socket_connect :: proc(socket: net.UDP_Socket, address: Address) -> bool {
    name: win.SOCKADDR_STORAGE_LH
    size := udp_sockaddr(address, false, &name)
    return size > 0 && win.connect(win.SOCKET(uintptr(socket)), &name, size) == 0
}
