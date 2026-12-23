package eco

import "core:c"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import "core:time"
import tp "transport"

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
    if action == "internet" && !s.relayed { return "error\tconfigure the coordinator first\n" }
    if action == "lan" && env("ECO_LAN") == "0" { return "error\tLAN discovery is disabled\n" }
    if s.pairing.active && (!s.pairing.completed || pair_pending(s.pairing)) {
        return "error\tpairing already in progress\n"
    }
    if invite_live(&s.invite) { return "error\tcancel the current code first\n" }
    s.invite = new_invite(action == "internet")
    return "ok\n"
}

invite_cli :: proc(args: []string) -> int {
    if len(args) > 1 {
        switch args[1] { case "create", "list", "revoke", "join": return unattended_cli(args[1:]) }
    }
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
    own = s.identity.public
    tag := invite_probe(v.code, h.id, key)
    if invite_identity(own, h.id) == key || string(tag[:]) != string(packet[HEADER_SIZE+32:]) ||
       !match_invite(v, h.id, key, from, false) { return }
    write_header(packet, .Found_Code, h.id, 0)
    copy(packet[HEADER_SIZE:], own[:])
    response := invite_probe(v.code, h.id, invite_identity(own, h.id))
    copy(packet[HEADER_SIZE+32:], response[:])
    _, _ = net.send_udp(s.network.udp.socket, packet, from)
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

// Advertisements live only on the authenticated connection of a listener. A short lease also removes them
// after a crash or a lost withdrawal.
publish_invite :: proc(s: ^Server) {
    r, v := &s.internet, &s.invite
    code: Invite_Code
    if invite_live(v) && v.code[0] == 'W' { code = v.code }
    if r.published == code && (code == {} || time.tick_since(r.announced) < time.Second) { return }
    r.published, r.announced = code, time.tick_now()
    message: [9]byte
    message[0] = byte(Hub_Message.Publish)
    copy(message[1:], code[:])
    _ = tp.message_send(&s.network.endpoint, r.id, 0, message[:])
}

hub_message :: proc(hub: ^Relay_Hub, peer: ^Hub_Peer, message: []byte) {
    code: Invite_Code
    if len(message) > 0 && message[0] == byte(Hub_Message.Admit) { hub_admit(hub, peer, message[1:]); return }
    // With only an invite it can be introduced to whose it is, and nothing else.
    if len(message) < 9 || !hub_admits(hub, peer.key, nil) { return }
    copy(code[:], message[1:])
    switch Hub_Message(message[0]) {
    case .Publish:
        if len(message) == 9 && (code == {} || valid_wan_code(code)) { peer.published, peer.published_at = code, time.tick_now() }
    case .Lookup:
        if len(message) == 17 && valid_wan_code(code) { introduce_invitation(hub, peer, code, get_u64(message[9:])) }
    case .Match, .Admit, .Guest:
    }
}

// Both devices must be admitted by the coordinator. Reject ambiguous codes and never introduce a peer to
// itself.
introduce_invitation :: proc(hub: ^Relay_Hub, joiner: ^Hub_Peer, code: Invite_Code, sid: u64) {
    host: ^Hub_Peer
    for &peer in hub.peers {
        if peer.id == 0 || peer.published != code || time.tick_since(peer.published_at) >= 4*time.Second { continue }
        if host != nil || peer.key == joiner.key { return }
        host = &peer
    }
    if host == nil || sid == 0 { return }
    e := &hub.net.endpoint
    for pair in ([2][2]^Hub_Peer{{host, joiner}, {joiner, host}}) {
        to, other := pair[0], pair[1]
        stats, _ := tp.connection_stats(e, other.id)
        remote, _ := tp.address_to_endpoint(stats.address)
        if !relay_unicast(remote) { return }
        message: [55]byte
        message[0] = byte(Hub_Message.Match)
        code := code
        copy(message[1:], code[:])
        put_u64(message[9:], sid)
        copy(message[17:], other.key[:])
        relay_address(message[49:], remote)
        _ = tp.message_send(e, to.id, 0, message[:])
    }
}

read_match :: proc(message: []byte) -> (code: Invite_Code, sid: u64, peer: [32]byte, ep: net.Endpoint, ok: bool) {
    if len(message) != 55 || message[0] != byte(Hub_Message.Match) { return }
    copy(code[:], message[1:])
    sid = get_u64(message[9:])
    copy(peer[:], message[17:49])
    ep = relay_endpoint(message[49:])
    return code, sid, peer, ep, ep.port != 0 && peer != {} && valid_wan_code(code)
}

receive_invite_match :: proc(s: ^Server, message: []byte) {
    code, sid, peer, ep, ok := read_match(message)
    if ok && s.invite.code == code && match_invite(&s.invite, sid, peer, ep, true) {
        // Opens the NAT for the pairing that comes next.
        _, _ = net.send_udp(s.network.outside.socket, []byte{'E', 'C', 'O'}, ep)
    }
}

// Asks the coordinator from the socket that then pairs, so that the other NAT knows its address.
find_wan_invite :: proc(udp: ^tp.Udp, fd: c.int, own: tp.Key_Pair, sid: u64, code: Invite_Code) -> (net.Endpoint, [32]byte) {
    if !load_relay_settings() { return {}, {} }
    cfg, ok := relay_config()
    if !ok || cfg.address.kind == .None { return {}, {} }
    e := new(tp.Endpoint)
    defer free(e)
    if !tp.endpoint_init(e, {transport = tp.udp_transport(udp), protocol = PROTOCOL, identity = own}) { return {}, {} }
    defer tp.endpoint_destroy(e)
    hub, _ := tp.endpoint_connect(e, {peer = cfg.key, addresses = {cfg.address}})
    lookup: [17]byte
    code := code
    lookup[0] = byte(Hub_Message.Lookup)
    copy(lookup[1:], code[:])
    put_u64(lookup[9:], sid)
    connected := false
    asked: time.Tick
    for start := time.tick_now(); time.tick_since(start) < 6*time.Second && eco_stopping() == 0; {
        for event in tp.endpoint_update(e, seconds()) {
            #partial switch event.kind {
            case .Connected: connected = true
            case .Disconnected: return {}, {}
            case .Message:
                found, session, peer, ep, valid := read_match(event.data)
                if valid && found == code && session == sid { return ep, peer }
            }
        }
        if connected && time.tick_since(asked) >= 300*time.Millisecond {
            asked = time.tick_now()
            _ = tp.message_send(e, hub, 0, lookup[:])
        }
        _ = eco_wait(fd, c.int(min(tp.endpoint_due(e), 0.1)*1000+0.999))
    }
    return {}, {}
}
