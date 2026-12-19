package eco

import "base:runtime"
import "core:c"
import "core:crypto/ecdh"
import "core:crypto/noise"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import "core:time"

// Standard builds only introduce peers. This switch also gates the hub and path migration.
TERMINAL_RELAY :: #config(ECO_TERMINAL_RELAY, false)

Relay_Config :: struct {
    endpoint: net.Endpoint,
    key: ecdh.Public_Key,
    only: bool,
    mapping: ^Port_Map,
}

DIRECT_REQUIRED :: "requires a direct connection (relay supports terminals only)"

using_relay :: proc(link: ^Link) -> bool {
    return link.relay.port != 0 && same_endpoint(link.remote, link.relay)
}

// Only the endpoints can classify encrypted KCP requests, including long commands.
relay_allows :: proc(message: []byte) -> bool {
    if len(message) == 0 { return false }
    op := Op(message[0])
    if op == .Command_Spec {
        if len(message) != 6 { return false }
        inner := Op(message[1])
        return inner == .Run || inner == .Tty || inner == .Start
    }
    return op == .Ping || op == .Run || op == .Tty || job_op(op)
}

relay_config :: proc() -> (Relay_Config, bool) {
    return parse_relay(env("ECO_RELAY"), env("ECO_RELAY_PEER"), env("ECO_RELAY_ONLY"))
}

relay_for_endpoint :: proc(ep: net.Endpoint) -> (Relay_Config, bool) {
    cfg, valid := relay_config()
    if family(ep) != .IP4 { return {}, valid && !cfg.only }
    return cfg, valid
}

parse_relay :: proc(address, pin, mode: string) -> (cfg: Relay_Config, ok: bool) {
    if !TERMINAL_RELAY && mode == "1" { return {}, false }
    if mode != "" && mode != "0" && mode != "1" { return {}, false }
    cfg.only = mode == "1"
    if address == "" && pin == "" { return cfg, !cfg.only }
    cfg.endpoint, ok = net.parse_endpoint(address)
    key: [32]byte
    ok = ok && relay_unicast(cfg.endpoint) &&
        decode_key(pin, key[:]) && key != {} && ecdh.public_key_set_bytes(&cfg.key, .X25519, key[:])
    return
}

relay_unicast :: proc(ep: net.Endpoint) -> bool {
    return family(ep) == .IP4 && ep.port > 0 && ep.port <= 65535 &&
           !net.is_unspecified(ep.address) && !net.is_multicast(ep.address) &&
           !net.is_limited_broadcast(ep.address)
}

// A single environment snapshot binds the on-demand daemon to the selected relay and pin.
load_relay_settings :: proc() -> bool {
    if env("ECO_RELAY") == "" && env("ECO_RELAY_PEER") == "" {
        home := eco_home()
        if home == "" { return false }
        data, err := read_config(fmt.tprintf("%s/relay.conf", home), 192)
        if err == nil {
            line := strings.trim_space(string(data))
            parts := strings.split_n(line, "\t", 4, context.temp_allocator)
            if len(parts) == 3 && parts[2] == "map" {
                if env("ECO_PORTMAP") == "" && os.set_env("ECO_PORTMAP", "1") != nil { return false }
                parts = parts[:2]
            }
            if len(parts) != 2 || !valid_field(parts[0]) || !valid_field(parts[1]) ||
               os.set_env("ECO_RELAY", parts[0]) != nil ||
               os.set_env("ECO_RELAY_PEER", parts[1]) != nil { return false }
        } else if err != .Not_Exist { return false }
    }
    mapping := env("ECO_PORTMAP")
    if mapping != "" && mapping != "1" && mapping != "0" { return false }
    _, ok := relay_config()
    return ok
}

relay_settings :: proc(args: []string) -> int {
    home := eco_home()
    if home == "" { return error_exit("cannot locate ECO_HOME") }
    path := fmt.tprintf("%s/relay.conf", home)
    if len(args) == 1 && args[0] == "status" {
        if !load_relay_settings() { return error_exit("invalid relay configuration") }
        if env("ECO_RELAY") == "" { fmt.println("off"); return 0 }
        suffix := "\tmap" if env("ECO_PORTMAP") == "1" else ""
        fmt.printfln("%s\t%s%s", env("ECO_RELAY"), env("ECO_RELAY_PEER"), suffix)
        return 0
    }
    if len(args) == 1 && args[0] == "clear" {
        if err := os.remove(path); err != nil && err != .Not_Exist {
            return error_exit("cannot clear relay settings")
        }
        return 0
    }
    mapping := len(args) == 4 && args[3] == "--map"
    if (!mapping && len(args) != 3) || args[0] != "set" { return error_exit(USAGE) }
    cfg, valid := parse_relay(args[1], args[2], "")
    if !valid || cfg.endpoint.port == 0 { return error_exit("expected IPv4:port and relay key") }
    suffix := "\tmap" if mapping else ""
    text := fmt.tprintf("%s\t%s%s\n", net.endpoint_to_string(cfg.endpoint), args[2], suffix)
    if !save_private(path, transmute([]byte)text) {
        return error_exit("cannot save relay settings")
    }
    return 0
}

relay_address :: proc(dst: []byte, ep: net.Endpoint) {
    ip := ep.address.(net.IP4_Address)
    copy(dst[:4], ip[:])
    put_u16(dst[4:], u16(ep.port))
}

relay_endpoint :: proc(b: []byte) -> net.Endpoint {
    ip: net.IP4_Address
    copy(ip[:], b[:4])
    ep := net.Endpoint{address = ip, port = int(get_u16(b[4:]))}
    if !relay_unicast(ep) { return {} }
    return ep
}

Relay_Dial :: struct {
    link: Link,
    hs: noise.Handshake_State,
    sent: time.Tick,
    direct, mapped: net.Endpoint,
    mapping: ^Port_Map,
    advertised: net.Endpoint,
    ready: time.Tick,
    session: u64,
    probe: time.Tick,
    published, lookup: Invite_Code,
    announced: time.Tick,
    found: [32]byte,
}

relay_clear :: proc(d: ^Relay_Dial) {
    noise.handshake_reset(&d.hs)
    reset_link(&d.link)
    d^ = {}
}

// A zero target registers a listener. A lookup binds one data session to a server public key.
relay_begin :: proc(d: ^Relay_Dial, cfg: ^Relay_Config, udp: net.UDP_Socket,
                    own: ^ecdh.Private_Key, target: ^ecdh.Public_Key = nil, sid: u64 = 0,
                    lookup: Invite_Code = {}) -> bool {
    relay_clear(d)
    d.session, d.mapping = sid, cfg.mapping
    portmap_start(cfg.mapping, udp, cfg.endpoint)
    link := &d.link
    id: [8]byte
    random_bytes(id[:])
    link.id, link.udp = get_u64(id[:]) | 1, udp
    link.remote, link.born = cfg.endpoint, time.tick_now()
    write_header(link.client_hello[:], .Hub_Start, link.id, 0)
    prologue := link.client_hello[:16]
    if noise.handshake_init(&d.hs, true, prologue, own, &cfg.key, NOISE_SUITE) != .Ok {
        return false
    }
    data: [41]byte
    if lookup != {} {
        if target != nil || sid == 0 { return false }
        d.lookup = lookup
        copy(data[:], d.lookup[:])
        put_u64(data[32:], sid)
        data[40] = 2
    } else if target != nil {
        ecdh.public_key_bytes(target, data[:32])
        put_u64(data[32:], sid)
        data[40] = byte(cfg.only)
    }
    m, status := noise.handshake_write_message(&d.hs, data[:], link.client_hello[HEADER_SIZE:])
    if status != .Handshake_Pending { return false }
    link.hello_len = HEADER_SIZE+len(m)
    return true
}

relay_send :: proc(d: ^Relay_Dial, interval: time.Duration) {
    link := &d.link
    if link.hello_len == 0 { return }
    mapped := portmap_candidate(d.mapping)
    if d.sent != {} && time.tick_since(d.sent) < interval &&
       (!link.verified || mapped.port == 0 && d.advertised.port == 0 ||
        same_endpoint(mapped, d.advertised)) { return }
    d.sent = time.tick_now()
    if link.verified {
        proof := [7]byte{0 = 1}
        size := 1
        if mapped.port != 0 {
            relay_address(proof[1:], mapped)
            size = len(proof)
        }
        d.advertised = mapped
        _ = send_record(link, .Hub_Proof, proof[:size], link.remote)
    } else {
        _, _ = net.send_udp(link.udp, link.client_hello[:link.hello_len], link.remote)
    }
}

relay_input :: proc(d: ^Relay_Dial, packet: []byte, clients := "", invite: ^Invitation = nil) {
    h, ok := parse_header(packet, true)
    link := &d.link
    if !ok || h.id != link.id { return }
    if !link.verified {
        if h.kind != .Hub_Ack || h.nonce != 0 || len(packet) != HEADER_SIZE+49 { return }
        candidate := d.hs
        defer noise.handshake_reset(&candidate)
        ack: [1]byte
        msg, result := noise.handshake_read_message(&candidate, packet[HEADER_SIZE:], ack[:])
        if result != .Handshake_Complete || len(msg) != 1 || ack[0] != 1 ||
           noise.handshake_split(&candidate, &link.cipher) != .Ok { return }
        noise.handshake_reset(&d.hs)
        link.verified = true
        relay_send(d, 0)
        return
    }
    scratch: [KCP_MTU]byte
    body, valid := unseal(link, h, packet, scratch[:])
    if !valid { return }
    if h.kind == .Hub_Match {
        receive_invite_match(d, invite, body)
        return
    }
    if d.lookup != {} { return }
    if clients == "" && h.kind == .Hub_Route && (len(body) == 6 || len(body) == 8) {
        if d.ready == {} { d.ready = time.tick_now() }
        d.direct = relay_endpoint(body)
        d.mapped = mapped_candidate(d.direct, body[6:])
    } else if clients != "" && h.kind == .Hub_Invite && (len(body) == 46 || len(body) == 48) &&
              trust_permits(clients, body[8:40]) {
        // Open the NAT mapping from the same socket that accepts the real handshake.
        if ep := relay_endpoint(body[40:]); ep.port != 0 {
            _, _ = net.send_udp(link.udp, []byte{'E','C','O'}, ep)
            if alt := mapped_candidate(ep, body[46:]); alt.port != 0 {
                _, _ = net.send_udp(link.udp, []byte{'E','C','O'}, alt)
            }
        }
        _ = send_record(link, .Hub_Accept, body[:8], link.remote)
    }
}

mapped_candidate :: proc(ep: net.Endpoint, port: []byte) -> net.Endpoint {
    if ep.port == 0 || len(port) != 2 { return {} }
    n := int(get_u16(port))
    if n == 0 || n == ep.port { return {} }
    return {address = ep.address, port = n}
}

Relay_Slot :: struct {
    link: Link,
    peer, target: [32]byte,
    sid: u64,
    other: net.Endpoint,
    mapped_port: u16,
    only: bool,
    last_invite: time.Tick,
    published, lookup: Invite_Code,
    published_at: time.Tick,
}

Relay_Hub :: struct {
    udp: net.UDP_Socket,
    own: ecdh.Private_Key,
    clients: string,
    slots: [128]Relay_Slot,
    checked: time.Tick,
    attempts: int,
}

relay_forget :: proc(slot: ^Relay_Slot) {
    reset_link(&slot.link)
    slot^ = {}
}

relay_expire :: proc(hub: ^Relay_Hub) {
    if hub.checked != {} && time.tick_since(hub.checked) < time.Second { return }
    hub.checked, hub.attempts = time.tick_now(), 0
    entries, valid := trust_load(hub.clients)
    now := unix_now()
    for &slot in hub.slots {
        if slot.link.id == 0 { continue }
        allowed, target := false, slot.sid == 0 || slot.lookup != {}
        if valid {
            for &entry in entries {
                if !trust_active(&entry, now) { continue }
                if entry.key == slot.peer { allowed = true }
                if entry.key == slot.target { target = true }
            }
        }
        ttl := 5*time.Second
        if slot.link.verified {
            ttl = 45*time.Second if slot.sid == 0 else 90*time.Second
            if slot.lookup != {} { ttl = INVITE_MATCH }
        }
        if !allowed || !target || time.tick_since(slot.link.seen) > ttl { relay_forget(&slot) }
    }
}

relay_start :: proc(hub: ^Relay_Hub, slot: ^Relay_Slot, h: Record, packet: []byte,
                    from: net.Endpoint) {
    if h.nonce != 0 || len(packet) != HEADER_SIZE+HELLO_OVERHEAD+41 ||
       hub.attempts >= 128 { return }
    hub.attempts += 1
    hs: noise.Handshake_State
    defer noise.handshake_reset(&hs)
    if noise.handshake_init(&hs, false, packet[:16], &hub.own, nil, NOISE_SUITE) != .Ok { return }
    request: [41]byte
    body, status := noise.handshake_read_message(&hs, packet[HEADER_SIZE:], request[:])
    if status != .Handshake_Pending || len(body) != len(request) || body[40] > 2 ||
       (!TERMINAL_RELAY && body[40] == 1) { return }
    peer, target: [32]byte
    ecdh.public_key_bytes(&hs.rs, peer[:])
    copy(target[:], body[:32])
    sid := get_u64(body[32:])
    if !trust_permits(hub.clients, peer[:]) { return }
    lookup: Invite_Code
    if body[40] == 2 {
        copy(lookup[:], target[:8])
        if !valid_wan_code(lookup) || sid == 0 { return }
        target = {}
    } else if (target == {}) != (sid == 0) || peer == target ||
              (sid != 0 && !trust_permits(hub.clients, target[:])) { return }
    link := &slot.link
    write_header(link.server_hello[:], .Hub_Ack, h.id, 0)
    ack, result := noise.handshake_write_message(&hs, []byte{1}, link.server_hello[HEADER_SIZE:])
    if result != .Handshake_Complete || noise.handshake_split(&hs, &link.cipher) != .Ok { return }
    link.id, link.remote, link.udp, link.seen = h.id, from, hub.udp, time.tick_now()
    link.hello_len = copy(link.client_hello[:], packet)
    link.welcome_len = HEADER_SIZE+len(ack)
    slot.peer, slot.target, slot.sid, slot.only = peer, target, sid, body[40] == 1
    slot.lookup = lookup
    _, _ = net.send_udp(hub.udp, link.server_hello[:link.welcome_len], from)
}

relay_control :: proc(hub: ^Relay_Hub, slot: ^Relay_Slot, h: Record, packet: []byte) {
    link := &slot.link
    if h.kind == .Hub_Start && !link.verified &&
       string(packet) == string(link.client_hello[:link.hello_len]) {
        _, _ = net.send_udp(hub.udp, link.server_hello[:link.welcome_len], link.remote)
        return
    }
    scratch: [KCP_MTU]byte
    body, ok := unseal(link, h, packet, scratch[:])
    if !ok { return }
    if h.kind == .Hub_Publish && link.verified && slot.sid == 0 && len(body) == 8 {
        code: Invite_Code
        copy(code[:], body)
        if code == {} || valid_wan_code(code) {
            slot.published, slot.published_at = code, time.tick_now()
        }
        return
    }
    if h.kind == .Hub_Proof && (len(body) == 1 || len(body) == 7) && body[0] == 1 {
        // Only advertise an alternate port on the proven source IP.
        slot.mapped_port = 0
        if len(body) == 7 {
            ep := relay_endpoint(body[1:])
            if ep.port != 0 && ep.address.(net.IP4_Address) == link.remote.address.(net.IP4_Address) &&
               ep.port != link.remote.port { slot.mapped_port = u16(ep.port) }
        }
        link.verified, link.seen = true, time.tick_now()
        if slot.sid == 0 {
            // Switch registration only after a round trip proving the new address.
            for &old in hub.slots {
                if &old != slot && old.peer == slot.peer && old.sid == 0 && old.link.verified {
                    relay_forget(&old)
                }
            }
            return
        }
        if slot.last_invite != {} &&
           time.tick_since(slot.last_invite) < 100*time.Millisecond { return }
        if slot.lookup != {} {
            introduce_invitation(hub, slot)
            return
        }
        for &host in hub.slots {
            if host.sid != 0 || host.peer != slot.target || !host.link.verified { continue }
            invite: [48]byte
            put_u64(invite[:], link.id)
            copy(invite[8:40], slot.peer[:])
            if !slot.only { relay_address(invite[40:], link.remote) }
            size := 46
            if !slot.only && slot.mapped_port != 0 {
                put_u16(invite[46:], slot.mapped_port)
                size = len(invite)
            }
            _ = send_record(&host.link, .Hub_Invite, invite[:size], host.link.remote)
            slot.last_invite = time.tick_now()
            return
        }
    } else if h.kind == .Hub_Accept && len(body) == 8 && link.verified && slot.sid == 0 {
        for &client in hub.slots {
            if client.link.id != get_u64(body) || client.target != slot.peer ||
               !client.link.verified || client.last_invite == {} { continue }
            for &other in hub.slots {
                if &other == &client || other.sid != client.sid ||
                   other.other.port == 0 { continue }
                if other.peer != client.peer || other.target != client.target { return }
                relay_forget(&other)
            }
            client.other = link.remote
            info: [8]byte
            if !client.only { relay_address(info[:], link.remote) }
            size := 6
            if !client.only && slot.mapped_port != 0 {
                put_u16(info[6:], slot.mapped_port)
                size = len(info)
            }
            _ = send_record(&client.link, .Hub_Route, info[:size], client.link.remote)
            return
        }
    }
}

relay_packet :: proc(hub: ^Relay_Hub, packet: []byte, from: net.Endpoint) {
    if h, ok := parse_header(packet, true); ok {
        empty: ^Relay_Slot
        for &slot in hub.slots {
            if slot.link.id == 0 && empty == nil { empty = &slot }
            if slot.link.id != h.id { continue }
            if same_endpoint(from, slot.link.remote) { relay_control(hub, &slot, h, packet) }
            return
        }
        if h.kind == .Hub_Start && empty != nil { relay_start(hub, empty, h, packet, from) }
        return
    }
    if !TERMINAL_RELAY { return }
    h, ok := parse_header(packet)
    if !ok || h.kind == .Pair || h.kind == .Pair_Reply || h.kind >= .Find_Code ||
       h.kind == .Desktop_Frame || h.kind == .Desktop_IDR { return }
    for &slot in hub.slots {
        if slot.sid != h.id || slot.other.port == 0 || !slot.link.verified { continue }
        to := slot.other
        if same_endpoint(from, slot.other) { to = slot.link.remote }
        else if !same_endpoint(from, slot.link.remote) { return }
        _, _ = net.send_udp(hub.udp, packet, to)
        slot.link.seen = time.tick_now()
        return
    }
}

// Reintroduce a stalled session without interrupting other streams. While relayed, a
// successful direct challenge can retire the relay path without repeating the command.
relay_recover :: proc(b: ^Bridge, link: ^Link, now: time.Tick, stalled: bool) {
    if b.relay.endpoint.port == 0 || b.link != link { return }
    d := &b.recovery
    relayed := using_relay(link)
    if !stalled && (!relayed || b.relay.only) { return }
    if d.session != link.id || time.tick_diff(d.link.born, now) >= 4*time.Second {
        if !stalled && time.tick_diff(b.checked_direct, now) < 15*time.Second { return }
        b.checked_direct = now
        // The saved address can recover even when the public NAT path is still blocked.
        if relayed && !b.relay.only && !same_endpoint(b.endpoint, link.remote) {
            _ = send_record(link, .Keepalive, []byte{0}, b.endpoint)
        }
        if !relay_begin(d, &b.relay, b.udp, b.own, b.peer, link.id) { return }
    }
    if d.ready == {} { relay_send(d, 300*time.Millisecond); return }
    if !stalled && time.tick_diff(d.ready, now) >= 600*time.Millisecond { return }
    if d.probe != {} && time.tick_diff(d.probe, now) < 300*time.Millisecond { return }
    d.probe = now
    if !b.relay.only && d.direct.port != 0 {
        _ = send_record(link, .Keepalive, []byte{0}, d.direct)
    }
    if !b.relay.only && d.mapped.port != 0 {
        _ = send_record(link, .Keepalive, []byte{0}, d.mapped)
    }
    if TERMINAL_RELAY && stalled && (b.relay.only || time.tick_diff(d.ready, now) >= 500*time.Millisecond) {
        _ = send_record(link, .Keepalive, []byte{0}, b.relay.endpoint)
    }
}

relay_cli :: proc(args: []string) -> int {
    if len(args) > 0 && (args[0] == "set" || args[0] == "clear" || args[0] == "status") {
        return relay_settings(args)
    }
    if len(args) != 3 { return error_exit(USAGE) }
    ep, ok := net.parse_endpoint(args[0])
    if !ok || family(ep) != .IP4 || ep.port <= 0 || ep.port > 65535 {
        return error_exit("expected relay IPv4:port")
    }
    hub := new(Relay_Hub)
    if hub == nil { return error_exit("cannot allocate relay") }
    defer free(hub)
    defer ecdh.private_key_clear(&hub.own)
    hub.clients = args[2]
    if !load_private(args[1], &hub.own) { return error_exit("invalid relay identity") }
    if _, valid := trust_load(hub.clients); !valid {
        return error_exit("invalid relay trust store")
    }
    udp, err := net.make_bound_udp_socket(ep.address, ep.port)
    if err != nil { return error_exit("cannot listen on relay UDP", err) }
    hub.udp = udp
    fd := eco_socket_fd(uintptr(udp))
    if fd < 0 { net.close(udp); return error_exit("cannot register relay socket") }
    defer _ = eco_close(fd)
    if eco_fd_setup(fd, 1) < 0 { return error_exit("cannot configure relay socket") }
    defer for &slot in hub.slots { relay_forget(&slot) }
    eco_listening(c.int(ep.port))
    buffer: [MAX_PACKET+1]byte
    for eco_stopping() == 0 {
        _, _ = runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
        relay_expire(hub)
        if eco_wait(fd, 500) == 0 { continue }
        for _ in 0..<64 {
            n, from, read_err := net.recv_udp(udp, buffer[:])
            if read_err != nil { break }
            relay_packet(hub, buffer[:n], from)
        }
    }
    return 0
}
