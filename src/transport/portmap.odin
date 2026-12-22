package transport

import "core:crypto"
import "core:encoding/endian"
import "core:net"
import "core:sync"
import "core:thread"
import "core:time"

// Asks the router to forward a UDP port to this machine, by PCP and then NAT-PMP, on a thread of
// its own. It renews the lease at half its life and gives it back when closed.
Port_Mapping :: struct {
    worker: ^thread.Thread,
    lock: sync.Mutex,
    status: Port_Mapping_Status,
    stop: bool,
    port: u16,
    gateway: Address,
}

Port_Mapping_Method :: enum u8 { None, Direct, PCP, NAT_PMP }
Port_Mapping_Phase :: enum u8 { Pending, Mapped, Unavailable, Closed }

Port_Mapping_Status :: struct {
    phase: Port_Mapping_Phase,
    method: Port_Mapping_Method, // Direct: this machine has a public address
    external: Address,
}

@(private) PORTMAP_LEASE :: 3600 // seconds asked for
// A router that speaks a protocol answers on its LAN within milliseconds: each request goes at 0,
// 0.1 and 0.3 s.
@(private) PORTMAP_ANSWER :: 0.4

@(private)
Lease :: struct {
    method: Port_Mapping_Method,
    external: Address,
    seconds: u32,
    nonce: [12]u8,
}

// Without a gateway, that of the default route. The mapping must stay where it is until closed.
mapping_start :: proc(m: ^Port_Mapping, port: u16, gateway := Address{}) -> bool {
    if m.worker != nil || port == 0 { return false }
    m^ = {port = port, gateway = gateway}
    m.worker = thread.create_and_start_with_data(m, proc(data: rawptr) { mapping_worker((^Port_Mapping)(data)) })
    return m.worker != nil
}

mapping_poll :: proc(m: ^Port_Mapping) -> Port_Mapping_Status {
    sync.mutex_guard(&m.lock)
    return m.status
}

mapping_close :: proc(m: ^Port_Mapping) {
    sync.atomic_store(&m.stop, true)
    if m.worker != nil {
        thread.join(m.worker)
        thread.destroy(m.worker)
    }
    m^ = {status = {phase = .Closed}}
}

@(private)
mapping_publish :: proc(m: ^Port_Mapping, status: Port_Mapping_Status) {
    sync.mutex_guard(&m.lock)
    m.status = status
}

@(private)
mapping_worker :: proc(m: ^Port_Mapping) {
    mapping_publish(m, {phase = .Unavailable} if !mapping_run(m) else {phase = .Closed})
}

// False when nothing maps the port, or the router stopped renewing it.
@(private)
mapping_run :: proc(m: ^Port_Mapping) -> bool {
    gateway := m.gateway
    if gateway.kind == .None { gateway = portmap_gateway() }
    if gateway.kind != .IP4 { return false }
    if gateway.port == 0 { gateway.port = 5351 }
    udp: Udp
    if !udp_open(&udp, address_ip4(0, 0, 0, 0, 0)) || !socket_connect(udp.socket, gateway) { udp_close(&udp); return false }
    defer udp_close(&udp)
    endpoint, err := net.bound_endpoint(udp.socket)
    local := address_from_endpoint(endpoint)
    if err != nil || local.kind != .IP4 { return false }
    if address_global(local) {
        local.port = m.port
        mapping_publish(m, {.Mapped, .Direct, local})
        for !sync.atomic_load(&m.stop) { time.sleep(50*time.Millisecond) }
        return true
    }
    lease: Lease
    crypto.rand_bytes(lease.nonce[:])
    for method in ([?]Port_Mapping_Method{.PCP, .NAT_PMP}) {
        if portmap_ask(m, &udp, local, &lease, method) { lease.method = method; break }
        // The router may have granted it and the answer been lost.
        if !sync.atomic_load(&m.stop) { portmap_release(m, &udp, local, &lease, method) }
    }
    if lease.method == .None { return sync.atomic_load(&m.stop) }
    defer portmap_release(m, &udp, local, &lease, lease.method)
    start := time.tick_now()
    expires := f64(lease.seconds)
    renew := expires/2
    for {
        // Behind a second router the mapping does not reach the internet.
        if !address_global(lease.external) { return false }
        mapping_publish(m, {.Mapped, lease.method, lease.external})
        for {
            if sync.atomic_load(&m.stop) { return true }
            time.sleep(50*time.Millisecond)
            now := time.duration_seconds(time.tick_since(start))
            if now < renew { continue }
            if portmap_ask(m, &udp, local, &lease, lease.method) {
                expires, renew = now+f64(lease.seconds), now+f64(lease.seconds)/2
                break
            }
            if now >= expires { return false }
            renew = min(expires, now+clamp((expires-now)/4, 0.1, 30))
        }
    }
}

// Asks for the lease, or for its renewal, and waits for the answer.
@(private)
portmap_ask :: proc(m: ^Port_Mapping, udp: ^Udp, local: Address, lease: ^Lease, method: Port_Mapping_Method) -> bool {
    start := time.tick_now()
    next, interval := 0.0, 0.1
    address, mapped: Address
    seconds: u32
    buffer: [PACKET_BYTES]u8
    for !sync.atomic_load(&m.stop) {
        now := time.duration_seconds(time.tick_since(start))
        if now >= PORTMAP_ANSWER { return false }
        if now >= next {
            next = now+interval
            interval *= 2
            portmap_send(m, udp, local, lease, method, PORTMAP_LEASE)
        }
        for bytes in udp_receive(udp, buffer[:]) {
            if method == .PCP {
                reply := pcp_read(bytes, m.port, lease.nonce) or_continue
                if reply.seconds == 0 { return false }
                lease.external, lease.seconds = reply.external, reply.seconds
                return true
            }
            reply := natpmp_read(bytes, m.port) or_continue
            if reply.refused { return false }
            if reply.external.kind != .None { address = reply.external }
            if reply.seconds > 0 { mapped, seconds = reply.external, reply.seconds; mapped.port = reply.port }
            if address.kind != .None && seconds > 0 {
                address.port = mapped.port
                lease.external, lease.seconds = address, seconds
                return true
            }
        }
        time.sleep(5*time.Millisecond)
    }
    return false
}

@(private)
portmap_release :: proc(m: ^Port_Mapping, udp: ^Udp, local: Address, lease: ^Lease, method: Port_Mapping_Method) {
    for _ in 0..<3 {
        portmap_send(m, udp, local, lease, method, 0)
        time.sleep(10*time.Millisecond)
    }
}

// The socket is connected to the gateway, so it only hears from it.
@(private)
portmap_send :: proc(m: ^Port_Mapping, udp: ^Udp, local: Address, lease: ^Lease, method: Port_Mapping_Method, seconds: u32) {
    if method == .PCP {
        request := pcp_request(local, m.port, lease.external, lease.nonce, seconds)
        _, _ = net.send(udp.socket, request[:])
        return
    }
    if seconds > 0 { _, _ = net.send(udp.socket, []u8{0, 0}) } // what is the public address?
    request := natpmp_request(m.port, lease.external.port if lease.external.port != 0 else m.port, seconds)
    _, _ = net.send(udp.socket, request[:])
}

@(private)
Mapping_Reply :: struct {
    external: Address,
    port: u16,
    seconds: u32, // 0 when a PCP router refused
    refused: bool,
}

// PCP, RFC 6887: a MAP request for a UDP port. Zero seconds deletes the mapping.
@(private)
pcp_request :: proc(local: Address, port: u16, external: Address, nonce: [12]u8, seconds: u32) -> (b: [60]u8) {
    nonce, client := nonce, address_map(local)
    suggested := address_map({kind = .IP4, ip = external.ip})
    b[0], b[1], b[36] = 2, 1, 17
    endian.unchecked_put_u32be(b[4:], seconds)
    copy(b[8:], client[:])
    copy(b[24:], nonce[:])
    endian.unchecked_put_u16be(b[40:], port)
    endian.unchecked_put_u16be(b[42:], external.port)
    copy(b[44:], suggested[:])
    return
}

// ok: it answers this request. seconds is zero when the router refused, or does not speak PCP.
@(private)
pcp_read :: proc(b: []u8, port: u16, nonce: [12]u8) -> (reply: Mapping_Reply, ok: bool) {
    nonce := nonce
    if len(b) < 4 || b[1] != 0x81 { return }
    if b[0] == 0 || b[0] == 2 && len(b) >= 24 && b[3] != 0 { return {}, true }
    if b[0] != 2 || len(b) < 60 || len(b)%4 != 0 || b[36] != 17 || string(b[24:36]) != string(nonce[:]) ||
       endian.unchecked_get_u16be(b[40:]) != port { return }
    ip: [16]u8
    copy(ip[:], b[44:60])
    reply.external = address_unmap(ip, endian.unchecked_get_u16be(b[42:]))
    reply.seconds = endian.unchecked_get_u32be(b[4:])
    return reply, reply.external.port != 0 && reply.seconds != 0
}

// NAT-PMP, RFC 6886.
@(private)
natpmp_request :: proc(port, external: u16, seconds: u32) -> (b: [12]u8) {
    b[1] = 1
    endian.unchecked_put_u16be(b[4:], port)
    endian.unchecked_put_u16be(b[6:], external if seconds > 0 else 0)
    endian.unchecked_put_u32be(b[8:], seconds)
    return
}

// The answer about the public address, or about the mapping of port.
@(private)
natpmp_read :: proc(b: []u8, port: u16) -> (reply: Mapping_Reply, ok: bool) {
    if len(b) < 4 || b[0] != 0 || (b[1] != 128 && b[1] != 129) { return }
    if endian.unchecked_get_u16be(b[2:]) != 0 { return {refused = true}, true }
    if b[1] == 128 && len(b) == 12 {
        reply.external = address_ip4(b[8], b[9], b[10], b[11], 0)
        return reply, true
    }
    if b[1] != 129 || len(b) != 16 || endian.unchecked_get_u16be(b[8:]) != port { return }
    reply.port, reply.seconds = endian.unchecked_get_u16be(b[10:]), endian.unchecked_get_u32be(b[12:])
    return reply, reply.port != 0 && reply.seconds != 0
}
