package transport

import "core:net"

Address_Kind :: enum u8 { None, IP4, IP6, Memory, Relay }

// A Relay address is by way of a coordinator: see relay.odin. Only this package makes them. A Memory address names an endpoint of a Sim_Network by its index in port. zone is the interface
// of a link-local or multicast IPv6 address, zero for any other.
Address :: struct {
    kind: Address_Kind,
    port: u16,
    ip: [16]u8,
    zone: u32,
}

address_ip4 :: proc "contextless" (a, b, c, d: u8, port: int) -> Address {
    return {kind = .IP4, port = u16(port), ip = {0 = a, 1 = b, 2 = c, 3 = d}}
}

// Every interface. A socket bound to it takes IPv6 and IPv4 peers.
address_any6 :: proc "contextless" (port: int) -> Address {
    return {kind = .IP6, port = u16(port)}
}

address_memory :: proc "contextless" (endpoint: int) -> Address {
    return {kind = .Memory, port = u16(endpoint)}
}

// "1.2.3.4:7777" or "[2001:db8::1]:7777".
address_parse :: proc(text: string) -> (Address, bool) {
    endpoint, ok := net.parse_endpoint(text)
    if !ok { return {}, false }
    return address_from_endpoint(endpoint), true
}

address_from_endpoint :: proc "contextless" (endpoint: net.Endpoint) -> Address {
    switch ip in endpoint.address {
    case net.IP4_Address: return address_ip4(ip[0], ip[1], ip[2], ip[3], endpoint.port)
    case net.IP6_Address: return address_unmap(transmute([16]u8)ip, u16(endpoint.port))
    }
    return {}
}

address_to_endpoint :: proc "contextless" (address: Address) -> (endpoint: net.Endpoint, ok: bool) {
    ip := address.ip
    #partial switch address.kind {
    case .IP4: return {net.IP4_Address{ip[0], ip[1], ip[2], ip[3]}, int(address.port)}, true
    case .IP6: return {transmute(net.IP6_Address)ip, int(address.port)}, true
    }
    return {}, false
}

// Without the port, and of IPv6 only the network, as one end has all the addresses of its own.
@(private)
address_network :: proc "contextless" (address: Address) -> Address {
    a := address
    if a.kind != .Memory { a.port = 0 }
    if a.kind == .IP6 { for &b in a.ip[8:] { b = 0 } }
    return a
}

// A dual-stack socket shows an IPv4 peer as ::ffff:a.b.c.d: that is its IPv4 address.
@(private)
address_unmap :: proc "contextless" (ip: [16]u8, port: u16) -> Address {
    mapped := ip[10] == 0xff && ip[11] == 0xff
    for i in 0..<10 { mapped &&= ip[i] == 0 }
    if mapped { return address_ip4(ip[12], ip[13], ip[14], ip[15], int(port)) }
    return {kind = .IP6, port = port, ip = ip}
}

// The IPv4 address as its 16 bytes in IPv6.
@(private)
address_map :: proc "contextless" (address: Address) -> [16]u8 {
    if address.kind != .IP4 { return address.ip }
    ip := address.ip
    return {10 = 0xff, 11 = 0xff, 12 = ip[0], 13 = ip[1], 14 = ip[2], 15 = ip[3]}
}

// One spelling for each destination; .None for what no datagram can be sent to.
@(private)
address_normalize :: proc "contextless" (address: Address) -> Address {
    a := address
    #partial switch a.kind {
    case .Memory: return address_memory(int(a.port))
    case .Relay: return a
    case .IP4: a = address_ip4(a.ip[0], a.ip[1], a.ip[2], a.ip[3], int(a.port))
    case .IP6:
        a = address_unmap(a.ip, a.port)
        if a.ip[0] == 0xfe && a.ip[1] & 0xc0 == 0x80 || a.ip[0] == 0xff { a.zone = address.zone }
    }
    if a.port == 0 || a.ip == {} { return {} }
    return a
}

// Of a network at home or at work.
@(private)
address_private :: proc "contextless" (address: Address) -> bool {
    ip := address.ip
    return address.kind == .IP4 && (ip[0] == 10 || ip[0] == 172 && ip[1] & 0xf0 == 16 || ip[0] == 192 && ip[1] == 168) || address.kind == .Memory
}

// Reachable across the internet: a public IPv4 address or a global unicast IPv6 one.
address_global :: proc "contextless" (address: Address) -> bool {
    ip := address.ip
    if address.kind == .IP4 {
        return ip[0] != 0 && ip[0] != 10 && ip[0] != 127 && ip[0] < 224 &&
            !(ip[0] == 100 && ip[1] >= 64 && ip[1] <= 127) && !(ip[0] == 169 && ip[1] == 254) &&
            !(ip[0] == 172 && ip[1] >= 16 && ip[1] <= 31) && !(ip[0] == 192 && ip[1] == 168) &&
            !(ip[0] == 192 && ip[1] == 0 && (ip[2] == 0 || ip[2] == 2)) &&
            !(ip[0] == 198 && (ip[1] == 18 || ip[1] == 19 || (ip[1] == 51 && ip[2] == 100))) &&
            !(ip[0] == 203 && ip[1] == 0 && ip[2] == 113)
    }
    return address.kind == .IP6 && ip[0] & 0xe0 == 0x20
}

// The address of this machine that the system routes to the internet from, for each family, with a
// port: the private IPv4 one behind a router, the global IPv6 one. .None without a route.
address_local :: proc(family: Address_Kind, port: int) -> Address {
    if family == .IP6 {
        outside := Address{kind = .IP6, port = 53, ip = {0 = 0x26, 1 = 0x06, 2 = 0x47, 4 = 0x47, 14 = 0x11, 15 = 0x11}}
        return address_toward(outside, port)
    }
    return address_toward(address_ip4(1, 1, 1, 1, 53), port)
}

// The address of this machine that its datagrams to another leave from.
@(private)
address_toward :: proc(other: Address, port: int) -> Address {
    probe, err := net.make_unbound_udp_socket(.IP6 if other.kind == .IP6 else .IP4)
    if err != nil { return {} }
    defer net.close(probe)
    // Connecting a datagram socket sends nothing: it asks the routing table.
    if !socket_connect(probe, other) { return {} }
    endpoint, bound_err := net.bound_endpoint(probe)
    if bound_err != nil { return {} }
    address := address_from_endpoint(endpoint)
    address.port = u16(port)
    return address_normalize(address)
}
