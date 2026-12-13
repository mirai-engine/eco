package eco

import "core:encoding/endian"
import "core:net"
import "core:sync"
import "core:thread"
import "core:time"

// The lease belongs to the WAN socket, not to one of its short-lived introductions.
Port_Map :: struct {
    worker: ^thread.Thread,
    stop: bool,
    lock: sync.Mutex,
    candidate: net.Endpoint,
    port: u16,
    bind_ip: net.IP4_Address,
    coordinator: net.Endpoint,
}

portmap_start :: proc(m: ^Port_Map, udp: net.UDP_Socket, coordinator: net.Endpoint) {
    if m == nil || m.worker != nil { return }
    ep, err := net.bound_endpoint(udp)
    if err != nil || ep.port == 0 || family(ep) != .IP4 { return }
    m.port, m.bind_ip, m.coordinator = u16(ep.port), ep.address.(net.IP4_Address), coordinator
    m.worker = thread.create_and_start_with_data(m, portmap_worker)
}

portmap_close :: proc(m: ^Port_Map) {
    if m.worker == nil { return }
    sync.atomic_store(&m.stop, true)
    thread.join(m.worker)
    thread.destroy(m.worker)
    m^ = {}
}

portmap_candidate :: proc(m: ^Port_Map) -> net.Endpoint {
    if m == nil { return {} }
    sync.mutex_guard(&m.lock)
    return m.candidate
}

portmap_publish :: proc(m: ^Port_Map, ep: net.Endpoint) {
    sync.mutex_guard(&m.lock)
    m.candidate = ep
}

Map_Method :: enum {PCP, NAT_PMP}
Map_Lease :: struct {
    method: Map_Method,
    nonce: [12]byte,
    external: net.Endpoint,
    seconds: u32,
}

map_request :: proc(b: ^[60]byte, lease: ^Map_Lease, ip: net.IP4_Address, port: u16, seconds: u32) -> []byte {
    b^ = {}
    b[1] = 1
    if lease.method == .NAT_PMP {
        endian.unchecked_put_u16be(b[4:], port)
        suggested := port if lease.external.port == 0 else u16(lease.external.port)
        endian.unchecked_put_u16be(b[6:], suggested if seconds != 0 else 0)
        endian.unchecked_put_u32be(b[8:], seconds)
        return b[:12]
    }
    b[0], b[36] = 2, 17
    endian.unchecked_put_u32be(b[4:], seconds)
    b[18], b[19], b[54], b[55] = 255, 255, 255, 255
    for byte, i in ip { b[20+i] = byte }
    copy(b[24:36], lease.nonce[:])
    endian.unchecked_put_u16be(b[40:], port)
    endian.unchecked_put_u16be(b[42:], u16(lease.external.port))
    if external, ok := lease.external.address.(net.IP4_Address); ok { copy(b[56:60], external[:]) }
    return b[:60]
}

Map_Reply :: enum {Ignore, Denied, Granted}
map_reply :: proc(b: []byte, lease: ^Map_Lease, port: u16) -> Map_Reply {
    ip: net.IP4_Address
    if lease.method == .PCP {
        if len(b) >= 8 && b[0] == 0 && b[1] == 0x81 && endian.unchecked_get_u16be(b[2:]) == 1 { return .Denied }
        if len(b) < 24 || len(b)%4 != 0 || b[0] != 2 || b[1] != 0x81 { return .Ignore }
        if b[3] != 0 { return .Denied }
        if len(b) != 60 || b[36] != 17 || endian.unchecked_get_u16be(b[40:]) != port ||
           string(b[24:36]) != string(lease.nonce[:]) ||
           string(b[44:56]) != "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\xff\xff" { return .Ignore }
        copy(ip[:], b[56:60])
        lease.external = {address = ip, port = int(endian.unchecked_get_u16be(b[42:]))}
        lease.seconds = endian.unchecked_get_u32be(b[4:])
    } else {
        if len(b) < 8 || b[0] != 0 || (b[1] != 128 && b[1] != 129) { return .Ignore }
        // A delayed NAT-PMP "unsupported version" reply belongs to the previous PCP attempt.
        if len(b) == 8 && endian.unchecked_get_u16be(b[2:]) == 1 { return .Ignore }
        if endian.unchecked_get_u16be(b[2:]) != 0 { return .Denied }
        if len(b) == 12 && b[1] == 128 {
            copy(ip[:], b[8:12])
            lease.external.address = ip
        } else if len(b) == 16 && b[1] == 129 && endian.unchecked_get_u16be(b[8:]) == port {
            lease.external.port = int(endian.unchecked_get_u16be(b[10:]))
            lease.seconds = endian.unchecked_get_u32be(b[12:])
        } else { return .Ignore }
    }
    if lease.seconds == 0 || lease.external.address == nil || !relay_unicast(lease.external) { return .Ignore }
    return .Granted
}

map_exchange :: proc(m: ^Port_Map, udp: net.UDP_Socket, gw: net.Endpoint,
                     local: net.IP4_Address, lease: ^Map_Lease) -> Map_Reply {
    request: [60]byte
    packet := map_request(&request, lease, local, m.port, 3600)
    result := Map_Lease{method = lease.method, nonce = lease.nonce}
    start, next := time.tick_now(), time.Duration(0)
    delay := 250*time.Millisecond
    response: [1200]byte
    for time.tick_since(start) < 1500*time.Millisecond && !sync.atomic_load(&m.stop) {
        if time.tick_since(start) >= next {
            if lease.method == .NAT_PMP { _, _ = net.send_udp(udp, []byte{0,0}, gw) }
            _, _ = net.send_udp(udp, packet, gw)
            next += delay
            delay *= 2
        }
        for _ in 0..<16 {
            n, from, err := net.recv_udp(udp, response[:])
            if err != nil { break }
            if !same_endpoint(from, gw) { continue }
            switch map_reply(response[:n], &result, m.port) {
            case .Granted: lease^ = result; return .Granted
            case .Denied: return .Denied
            case .Ignore:
            }
        }
        time.sleep(10*time.Millisecond)
    }
    return .Ignore
}

portmap_worker :: proc(data: rawptr) {
    m := cast(^Port_Map)data
    for !sync.atomic_load(&m.stop) {
        portmap_run(m)
        portmap_publish(m, {})
        for _ in 0..<600 {
            if sync.atomic_load(&m.stop) { return }
            time.sleep(100*time.Millisecond)
        }
    }
}

portmap_run :: proc(m: ^Port_Map) {
    gw := portmap_gateway(m.coordinator)
    if !relay_unicast(gw) { return }
    local := route_ip(gw)
    if local == {} || (m.bind_ip != {} && local != m.bind_ip) { return }
    udp, err := net.make_bound_udp_socket(local, 0)
    if err != nil { return }
    defer net.close(udp)
    if net.set_blocking(udp, false) != nil { return }
    lease: Map_Lease
    random_bytes(lease.nonce[:])
    for method in Map_Method {
        if sync.atomic_load(&m.stop) { return }
        lease.method = method
        reply := map_exchange(m, udp, gw, local, &lease)
        if reply == .Granted { break }
        if reply == .Denied { continue }
        // A reply may have been lost after the router created the lease.
        deletion: [60]byte
        _, _ = net.send_udp(udp, map_request(&deletion, &lease, local, m.port, 0), gw)
    }
    if lease.seconds == 0 { return }
    defer {
        deletion: [60]byte
        _, _ = net.send_udp(udp, map_request(&deletion, &lease, local, m.port, 0), gw)
    }
    portmap_publish(m, lease.external)
    start := time.tick_now()
    for !sync.atomic_load(&m.stop) {
        if time.tick_since(start) >= time.Duration(lease.seconds)*time.Second/2 {
            if map_exchange(m, udp, gw, local, &lease) != .Granted { return }
            portmap_publish(m, lease.external)
            start = time.tick_now()
        }
        time.sleep(50*time.Millisecond)
    }
}

// UDP connect chooses an interface without sending a datagram.
route_ip :: proc(ep: net.Endpoint) -> net.IP4_Address {
    ip, ok := ep.address.(net.IP4_Address)
    if !ok { return {} }
    probe, err := net.make_unbound_udp_socket(.IP4)
    if err != nil { return {} }
    defer net.close(probe)
    if !route_connect(probe, ip, ep.port) { return {} }
    local, info_err := net.bound_endpoint(probe)
    if info_err != nil { return {} }
    return local.address.(net.IP4_Address)
}
