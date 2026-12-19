package eco

import "core:c"
import "core:crypto/ecdh"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import "core:time"

// A code locates an invitation. It is never a credential. The normal pairing
// handshake and owner verification still take place directly between devices.
Invite_Code :: [8]byte
INVITE_SYMBOLS :: "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"
#assert(len(INVITE_SYMBOLS) == 32)
INVITE_LIFE :: 5*time.Minute
INVITE_MATCH :: 10*time.Second

Invitation :: struct {
    code: Invite_Code,
    started, matched: time.Tick,
    sid: u64,
    peer: [32]byte,
    from: net.Endpoint,
    wan: bool,
}

new_invite :: proc(internet: bool) -> Invitation {
    v := Invitation{started = time.tick_now()}
    random_bytes(v.code[:])
    symbols := INVITE_SYMBOLS
    for &b in v.code { b = symbols[b & 31] }
    v.code[0] = 'W' if internet else 'L'
    return v
}

invite_text :: proc(code: Invite_Code) -> string {
    code := code
    return fmt.tprintf("%s-%s", string(code[:4]), string(code[4:]))
}

parse_invite :: proc(input: string) -> (code: Invite_Code, ok: bool) {
    s := strings.trim_space(input)
    if len(s) != 8 && (len(s) != 9 || s[4] != '-') { return }
    j := 0
    for b, i in transmute([]byte)s {
        if len(s) == 9 && i == 4 { continue }
        ch := b
        if ch >= 'a' && ch <= 'z' { ch -= 'a'-'A' }
        if strings.index_byte(INVITE_SYMBOLS, ch) < 0 { return {}, false }
        code[j] = ch
        j += 1
    }
    return code, code[0] == 'L' || code[0] == 'W'
}

invite_live :: proc(v: ^Invitation) -> bool {
    return v.code != {} && time.tick_since(v.started) < INVITE_LIFE
}

invite_control :: proc(s: ^Server, action: string) -> string {
    if action == "join-info" { return net.endpoint_to_string(s.listen, context.temp_allocator) }
    if action == "cancel" {
        s.invite = {}
        if p := s.pairing; p.active && p.invited {
            if !p.completed { reset_pairing(p) }
            else if pair_pending(p) {
                pair_failed(p)
                send_pair_status(p.socket, p)
            }
        }
        return "ok\n"
    }
    if action != "lan" && action != "internet" { return "error\tunknown invitation mode\n" }
    if family(s.listen) != .IP4 || s.policy.required { return "error\tuse a regular IPv4 listener\n" }
    if action == "internet" && s.relay.port == 0 { return "error\tconfigure the coordinator first\n" }
    if action == "lan" && env("ECO_LAN") == "0" { return "error\tLAN discovery is disabled\n" }
    if s.pairing.active && (!s.pairing.completed || pair_pending(s.pairing)) {
        return "error\tpairing already in progress\n"
    }
    if invite_live(&s.invite) { return "error\tcancel the current code first\n" }
    s.invite = new_invite(action == "internet")
    return "ok\n"
}

invite_cli :: proc(args: []string) -> int {
    if len(args) > 2 { return error_exit(USAGE) }
    mode := args[1] if len(args) == 2 else "lan"
    if mode != "lan" && mode != "internet" && mode != "cancel" { return error_exit(USAGE) }
    path := tray_control_path(eco_home())
    reply, err := control_exchange(path, fmt.tprintf("invite\t%s", mode))
    if err != "" || reply != "ok\n" { return error_exit("start Eco Control and check settings", err if err != "" else reply) }
    if mode == "cancel" { return 0 }
    status, _ := control_exchange(path, "status")
    for line in strings.split_iterator(&status, "\n") {
        if strings.has_prefix(line, "invite\t") { fmt.println(line); return 0 }
    }
    return error_exit("invitation unavailable")
}

join_cli :: proc(args: []string) -> int {
    if len(args) > 3 || (len(args) > 1 && !valid_name(args[1])) { return error_exit(USAGE) }
    alias := args[1] if len(args) > 1 else ""
    home := eco_home()
    addr, err := control_exchange(tray_control_path(home), "invite\tjoin-info")
    local, ok := net.parse_endpoint(addr)
    if err != "" || !ok || family(local) != .IP4 { return error_exit("start your IPv4 Eco listener first") }
    hosts, loaded := load_hosts(fmt.tprintf("%s/hosts.conf", home))
    if !loaded { return error_exit("cannot read hosts") }
    for h in hosts { if h.name == alias { return error_exit("choose a new computer name") } }
    if env("ECO_PEER") != "" { return error_exit("clear ECO_PEER before pairing") }
    lan_port := local.port
    if len(args) == 3 {
        n, valid := decimal_seconds(args[2])
        if !valid || n == 0 || n > 65535 { return error_exit("invalid LAN port") }
        lan_port = int(n)
    }
    path := fmt.tprintf("%s/server.key", home)
    if os.set_env("ECO_KEY", path) != nil { return error_exit("cannot select server key") }
    fmt.eprintln("Enter the invitation code from the other computer")
    buffer: [32]byte
    used := 0
    for used < len(buffer) {
        n, e := os.read(os.stdin, buffer[used:])
        if n <= 0 || e != nil { break }
        used += n
        if strings.index_byte(string(buffer[:used]), '\n') >= 0 { break }
    }
    code, valid := parse_invite(string(buffer[:used]))
    if !valid { return error_exit("expected an eight-character Eco invitation code") }
    port := local.port
    local.port = lan_port
    return pair_client(addr, alias, port, code, local)
}

// Only one candidate may use the invitation during the short handshake window.
match_invite :: proc(v: ^Invitation, sid: u64, peer: [32]byte, from: net.Endpoint, wan: bool) -> bool {
    if !invite_live(v) || sid == 0 || peer == {} || !relay_unicast(from) { return false }
    if v.matched != {} && time.tick_since(v.matched) < INVITE_MATCH {
        return sid == v.sid && v.peer == peer && v.wan == wan && same_endpoint(v.from, from)
    }
    v.sid, v.peer, v.from, v.wan, v.matched = sid, peer, from, wan, time.tick_now()
    return true
}

invite_route :: proc(v: ^Invitation, sid: u64, from: net.Endpoint, wan: bool) -> bool {
    return invite_live(v) && v.matched != {} && time.tick_since(v.matched) < INVITE_MATCH &&
           v.sid == sid && v.wan == wan && same_endpoint(v.from, from)
}

// The LAN probe contains a session-specific lookup tag, never the printed
// string. Only a matching local listener responds, with an equal-size packet.
invite_probe :: proc(code: Invite_Code, sid: u64, key: [32]byte) -> [32]byte {
    code := code
    return scope_key(fmt.tprintf("eco-invite-lan-v1\t%s\t%d\t%s", string(code[:]), sid, hex_key(key)))
}

invite_identity :: proc(key: [32]byte, sid: u64) -> [32]byte {
    return scope_key(fmt.tprintf("eco-invite-id-v1\t%s\t%d", hex_key(key), sid))
}

lan_invite :: proc(s: ^Server, packet: []byte, h: Record, from: net.Endpoint) {
    v := &s.invite
    if !invite_live(v) || v.code[0] != 'L' || len(packet) != HEADER_SIZE+64 || h.nonce != 0 ||
       (!net.is_private_use(from.address) && !net.is_loopback(from.address)) || env("ECO_LAN") == "0" { return }
    key, own: [32]byte
    copy(key[:], packet[HEADER_SIZE:])
    ecdh.private_key_public_bytes(&s.own, own[:])
    tag := invite_probe(v.code, h.id, key)
    if invite_identity(own, h.id) == key || string(tag[:]) != string(packet[HEADER_SIZE+32:]) ||
       !match_invite(v, h.id, key, from, false) { return }
    write_header(packet, .Found_Code, h.id, 0)
    copy(packet[HEADER_SIZE:], own[:])
    response := invite_probe(v.code, h.id, invite_identity(own, h.id))
    copy(packet[HEADER_SIZE+32:], response[:])
    _, _ = net.send_udp(s.udp, packet, from)
}

find_lan_invite :: proc(udp: net.UDP_Socket, fd: c.int, lan: net.Endpoint,
                        key: [32]byte, sid: u64, code: Invite_Code) -> (net.Endpoint, [32]byte) {
    if env("ECO_LAN") == "0" { return {}, {} }
    loopback := net.is_loopback(lan.address)
    destination := lan
    if !loopback {
        if net.set_option(udp, .Broadcast, true) != nil { return {}, {} }
        destination.address = net.IP4_Address{255, 255, 255, 255}
    }
    packet: [HEADER_SIZE+64]byte
    write_header(packet[:], .Find_Code, sid, 0)
    identity := invite_identity(key,sid)
    copy(packet[HEADER_SIZE:], identity[:])
    tag := invite_probe(code, sid, identity)
    copy(packet[HEADER_SIZE+32:], tag[:])
    start := time.tick_now()
    sent: time.Tick
    for time.tick_since(start) < 1200*time.Millisecond && eco_stopping() == 0 {
        if sent == {} || time.tick_since(sent) >= 350*time.Millisecond {
            _, _ = net.send_udp(udp, packet[:], destination)
            sent = time.tick_now()
        }
        if eco_wait(fd, 100) == 0 { continue }
        buf: [len(packet)+1]byte
        n, from, e := net.recv_udp(udp, buf[:])
        if e != nil || n != len(packet) || from.port != destination.port ||
           (!net.is_private_use(from.address) && !net.is_loopback(from.address)) { continue }
        h, valid := parse_header(buf[:n])
        if !valid || h.kind != .Found_Code || h.id != sid || h.nonce != 0 { continue }
        peer: [32]byte
        copy(peer[:], buf[HEADER_SIZE:])
        response := invite_probe(code, sid, invite_identity(peer, sid))
        if string(buf[HEADER_SIZE+32:n]) != string(response[:]) { continue }
        if peer != {} && peer != key { return from, peer }
    }
    return {}, {}
}

valid_wan_code :: proc(code: Invite_Code) -> bool {
    code := code
    parsed, ok := parse_invite(string(code[:]))
    return ok && parsed == code && code[0] == 'W'
}

// Advertisements live only on an authenticated listener registration. A short
// lease also removes them after a crash or a lost withdrawal.
publish_invite :: proc(d: ^Relay_Dial, v: ^Invitation) {
    if !d.link.verified { return }
    code: Invite_Code
    if invite_live(v) && v.code[0] == 'W' { code = v.code }
    if d.published == code && (code == {} || time.tick_since(d.announced) < time.Second) { return }
    d.published, d.announced = code, time.tick_now()
    _ = send_record(&d.link, .Hub_Publish, code[:], d.link.remote)
}

// Lookup slots cannot route data. Both devices must independently be admitted
// by the coordinator. Reject ambiguous codes and never introduce a peer to itself.
introduce_invitation :: proc(hub: ^Relay_Hub, joiner: ^Relay_Slot) {
    joiner.last_invite = time.tick_now()
    host: ^Relay_Slot
    for &slot in hub.slots {
        if slot.sid != 0 || !slot.link.verified || slot.published != joiner.lookup ||
           time.tick_since(slot.published_at) >= 4*time.Second { continue }
        if host != nil || slot.peer == joiner.peer { return }
        host = &slot
    }
    if host == nil || !trust_permits(hub.clients, host.peer[:]) ||
       !trust_permits(hub.clients, joiner.peer[:]) { return }
    msg: [54]byte
    copy(msg[:], joiner.lookup[:])
    put_u64(msg[8:], joiner.sid)
    copy(msg[16:], joiner.peer[:])
    relay_address(msg[48:], joiner.link.remote)
    _ = send_record(&host.link, .Hub_Match, msg[:], host.link.remote)
    copy(msg[16:], host.peer[:])
    relay_address(msg[48:], host.link.remote)
    _ = send_record(&joiner.link, .Hub_Match, msg[:], joiner.link.remote)
}

receive_invite_match :: proc(d: ^Relay_Dial, v: ^Invitation, body: []byte) {
    if len(body) != 54 { return }
    code: Invite_Code
    copy(code[:], body)
    sid := get_u64(body[8:])
    peer: [32]byte
    copy(peer[:], body[16:48])
    ep := relay_endpoint(body[48:])
    if ep.port == 0 || peer == {} || !valid_wan_code(code) { return }
    if v != nil {
        if v.code == code && match_invite(v, sid, peer, ep, true) {
            _, _ = net.send_udp(d.link.udp, []byte{'E', 'C', 'O'}, ep)
        }
    } else if d.lookup == code && d.session == sid {
        d.direct, d.found = ep, peer
    }
}

find_wan_invite :: proc(udp: net.UDP_Socket, fd: c.int, own: ^ecdh.Private_Key,
                        sid: u64, code: Invite_Code) -> (net.Endpoint, [32]byte) {
    if !load_relay_settings() { return {}, {} }
    cfg, ok := relay_config()
    if !ok || cfg.endpoint.port == 0 { return {}, {} }
    d: Relay_Dial
    defer relay_clear(&d)
    if !relay_begin(&d, &cfg, udp, own, nil, sid, code) { return {}, {} }
    start := time.tick_now()
    for time.tick_since(start) < 6*time.Second && eco_stopping() == 0 {
        relay_send(&d, 300*time.Millisecond)
        if eco_wait(fd, 100) == 0 { continue }
        buf: [MAX_PACKET+1]byte
        n, from, err := net.recv_udp(udp, buf[:])
        if err != nil || !same_endpoint(from, cfg.endpoint) { continue }
        relay_input(&d, buf[:n])
        if d.direct.port != 0 && d.found != {} { return d.direct, d.found }
    }
    return {}, {}
}
