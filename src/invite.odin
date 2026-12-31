package eco

import "core:c"
import "core:crypto"
import "core:crypto/argon2id"
import "core:fmt"
import "core:net"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"
import tp "transport"

// Eight characters that the owner reads to who joins. The two computers prove to each other that they know them with
// CPace, in pace.odin, so what the owner approves is who typed them and nobody in between. Nothing on the way learns
// the code. A coordinator, which has to tell whose it is, only gets invite_tag.
Invite_Code :: [8]byte
INVITE_SYMBOLS :: "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"
#assert(len(INVITE_SYMBOLS) == 32)
INVITE_LIFE :: 5*time.Minute
INVITE_MATCH :: 10*time.Second // for who the coordinator named to come
INVITE_FIND :: 2*time.Second // in which one search, right or wrong, has the code for itself
INVITE_SEARCH :: 2500*time.Millisecond // on this network, longer than a wrong search takes the code
NEXUS_PORT :: 47000 // where Nexus OS listens
Invite_Tag :: [16]byte

Invitation :: struct {
    code: Invite_Code,
    started: time.Tick,
    tag: Invite_Tag,
    // Who asked the coordinator for the tag, and may search from outside.
    guest: struct { sid: u64, from: net.Endpoint, at: time.Tick },
    // The last search, its answer, and the key that who made it has too if its code was right.
    sid: u64,
    from: net.Endpoint,
    wan: bool, // it came from outside this network
    matched: time.Tick,
    find: [FIND_SIZE]byte,
    found: [FOUND_SIZE]byte,
    key: [32]byte,
}

new_invite :: proc() -> Invitation {
    v := Invitation{started = time.tick_now()}
    random_bytes(v.code[:])
    symbols := INVITE_SYMBOLS
    for &b in v.code { b = symbols[b & 31] }
    return v
}

invite_text :: proc(code: Invite_Code) -> string {
    code := code
    return fmt.tprintf("%s-%s", string(code[:4]), string(code[4:]))
}

// As a person writes it: in any case, with spaces and hyphens anywhere.
parse_invite :: proc(input: string) -> (code: Invite_Code, ok: bool) {
    j := 0
    for b in transmute([]byte)strings.trim_space(input) {
        if b == ' ' || b == '-' { continue }
        ch := b-('a'-'A') if b >= 'a' && b <= 'z' else b
        if j == len(code) || strings.index_byte(INVITE_SYMBOLS, ch) < 0 { return {}, false }
        code[j] = ch
        j += 1
    }
    return code, j == len(code)
}

// By what a coordinator knows a code, which it must not learn: it could stand between the two. It takes a while to
// compute, and for every code there is a few thousand years of a processor core, where one is good for five minutes. The key of the
// coordinator is in it, so nobody has them all from before for another one.
invite_tag :: proc(code: Invite_Code, coordinator: tp.Key) -> (tag: Invite_Tag, ok: bool) {
    code, salt := code, scope_key(fmt.tprintf("eco-invite-tag-v2\t%s", hex_key(coordinator)))
    work := argon2id.Parameters{memory_size = 64 << 10, passes = 2, parallelism = 1}
    ok = argon2id.derive(&work, code[:], salt[:], tag[:]) == nil
    return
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
    if action != "create" { return "error\tunknown invitation mode\n" }
    if family(s.listen) != .IP4 || s.policy.required { return "error\tuse a regular IPv4 listener\n" }
    if !s.relayed && env("ECO_LAN") == "0" { return "error\tthe coordinator and LAN discovery are both off\n" }
    if s.pairing.active && (s.pairing.invited && !s.pairing.completed || pair_pending(s.pairing)) {
        return "error\tpairing already in progress\n"
    }
    if invite_live(&s.invite) { return "error\tcancel the current code first\n" }
    v := new_invite()
    if s.relayed {
        tagged: bool
        if v.tag, tagged = invite_tag(v.code, s.internet.config.key); !tagged { return "error\tout of memory\n" }
    }
    s.invite = v
    return "ok\n"
}

invite_cli :: proc(args: []string) -> int {
    if len(args) > 1 {
        switch args[1] { case "create", "list", "revoke", "join": return unattended_cli(args[1:]) }
    }
    if len(args) > 2 { return error_exit(USAGE) }
    mode := args[1] if len(args) == 2 else "create"
    if mode != "create" && mode != "cancel" { return error_exit(USAGE) }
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
    chosen := 0
    if len(args) == 3 {
        n, valid := decimal_seconds(args[2])
        if !valid || n == 0 || n > 65535 { return error_exit("invalid LAN port") }
        chosen = int(n)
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
    return pair_client(addr, alias, local.port, code, local, chosen)
}

// Whether the coordinator said who has this session, and that it comes from here or by way of it.
invite_expected :: proc(v: ^Invitation, sid: u64, from, hub: net.Endpoint) -> bool {
    return v.guest.at != {} && time.tick_since(v.guest.at) < INVITE_MATCH && v.guest.sid == sid &&
           (same_endpoint(v.guest.from, from) || hub.port != 0 && same_endpoint(hub, from))
}

// The answer to a search, or none. What came first has the code for a moment, and only its copies are answered: that
// is how often somebody without the code may guess.
invite_answer :: proc(v: ^Invitation, own: [32]byte, packet: []byte, h: Record, from: net.Endpoint, wan: bool, hub := net.Endpoint{}) -> []byte {
    if !invite_live(v) || len(packet) != FIND_SIZE || h.nonce != 0 || !relay_unicast(from) || wan && !invite_expected(v, h.id, from, hub) { return nil }
    if v.matched != {} && time.tick_since(v.matched) < INVITE_FIND {
        copied := v.wan == wan && (wan || same_endpoint(v.from, from)) && string(packet) == string(v.find[:])
        return v.found[:] if copied else nil
    }
    scalar: [32]byte
    defer crypto.zero_explicit(&scalar, size_of(scalar))
    random_bytes(scalar[:])
    found, key, ok := found_write(packet, v.code, own, &scalar)
    if !ok { return nil }
    copy(v.find[:], packet)
    v.found, v.key, v.sid, v.from, v.wan, v.matched = found, key, h.id, from, wan, time.tick_now()
    return v.found[:]
}

// Whether a pairing may start with the key of the last search.
invite_route :: proc(v: ^Invitation, sid: u64, from: net.Endpoint, wan: bool, hub := net.Endpoint{}) -> bool {
    return invite_live(v) && v.matched != {} && time.tick_since(v.matched) < INVITE_FIND && v.sid == sid && v.wan == wan &&
           (invite_expected(v, sid, from, hub) if wan else same_endpoint(v.from, from))
}

receive_find :: proc(s: ^Server, udp: net.UDP_Socket, packet: []byte, h: Record, from: net.Endpoint, local: bool) {
    if local && (!net.is_private_use(from.address) && !net.is_loopback(from.address) || env("ECO_LAN") == "0") { return }
    p := s.pairing
    if p.active && p.invited && (!p.completed || pair_pending(p)) { return }
    if found := invite_answer(&s.invite, s.identity.public, packet, h, from, !local, registration_address(s)); found != nil {
        _, _ = net.send_udp(udp, found, from)
    }
}

// The address that reaches all of the network of each interface that is up. A router, or a computer with several
// networks, sends to 255.255.255.255 by one of them alone.
subnet_broadcasts :: proc() -> ([]net.IP4_Address, bool) {
    context.allocator = context.temp_allocator
    interfaces, err := net.enumerate_interfaces()
    if err != nil { return nil, false }
    return interface_broadcasts(interfaces), true
}

interface_broadcasts :: proc(interfaces: []net.Network_Interface) -> []net.IP4_Address {
    out := make([dynamic]net.IP4_Address, context.temp_allocator)
    for i in interfaces {
        if i.link.state != {} && .Up not_in i.link.state || .Loopback in i.link.state { continue }
        for lease in i.unicast {
            ip := lease.address.(net.IP4_Address) or_continue
            if net.is_loopback(ip) { continue }
            length := net.length_from_netmask(lease.netmask) or_continue
            all := net.broadcast_address(net.IP4_Prefix{ip, u8(length)}) or_continue
            if !slice.contains(out[:], all) { append(&out, all) }
        }
    }
    return out[:]
}

// Where a search goes. Without a port of the owner's choice, also where Nexus OS listens.
search_targets :: proc(lan: net.Endpoint, chosen: int, broadcasts: []net.IP4_Address) -> []net.Endpoint {
    out := make([dynamic]net.Endpoint, context.temp_allocator)
    ports := [2]int{chosen if chosen != 0 else lan.port, NEXUS_PORT}
    for port, i in ports {
        if i > 0 && (chosen != 0 || port == ports[0]) { continue }
        if net.is_loopback(lan.address) { append(&out, net.Endpoint{lan.address, port}); continue }
        append(&out, net.Endpoint{net.IP4_Address{255, 255, 255, 255}, port})
        for all in broadcasts { append(&out, net.Endpoint{all, port}) }
    }
    return out[:]
}

// What somebody that knows the code is found with: its address, its key, and the key of the exchange.
Found_Peer :: struct {
    at, hub: net.Endpoint, // hub: where the coordinator answers, which passes the pairing on too
    key, secret: [32]byte,
}

Discovery :: struct {
    attempted, sent, send_failed, interfaces_failed, broadcast_failed: bool,
}

discovery_error :: proc(d: Discovery) -> string {
    detail := "LAN discovery and coordinator lookup are unavailable."
    if d.sent { detail = "no response to discovery (code not found or expired)." }
    else if d.attempted { detail = "local UDP send failed for all discovery probes." }
    if d.sent && d.send_failed { detail = fmt.tprintf("Some local UDP sends failed. %s", detail) }
    if d.interfaces_failed { detail = fmt.tprintf("Local interface enumeration failed. %s", detail) }
    if d.broadcast_failed { detail = fmt.tprintf("Cannot enable local UDP broadcast. %s", detail) }
    return fmt.tprintf("%s %s", detail, DIRECT_HINT)
}

send_probe :: proc(udp: net.UDP_Socket, packet: []byte, to: net.Endpoint) -> bool {
    n, err := net.send_udp(udp, packet, to)
    return err == nil && n == len(packet)
}

// Asks all of these until who knows the code answers. hub is one of them.
search :: proc(udp: net.UDP_Socket, fd: c.int, targets: []net.Endpoint, hub: net.Endpoint, sid: u64, code: Invite_Code, wait: time.Duration, d: ^Discovery) -> (found: Found_Peer, ok: bool) {
    salt, scalar: [32]byte
    defer crypto.zero_explicit(&scalar, size_of(scalar))
    random_bytes(salt[:])
    random_bytes(scalar[:])
    find := find_write(code, sid, &salt, &scalar)
    sent: time.Tick
    for start := time.tick_now(); time.tick_since(start) < wait && eco_stopping() == 0; {
        if sent == {} || time.tick_since(sent) >= 250*time.Millisecond {
            for to in targets {
                d.attempted = true
                if send_probe(udp, find[:], to) { d.sent = true }
                else { d.send_failed = true }
            }
            sent = time.tick_now()
        }
        if eco_wait(fd, 100) == 0 { continue }
        packet: [FOUND_SIZE+1]byte
        n, from, e := net.recv_udp(udp, packet[:])
        if e != nil { continue }
        expected := false
        for to in targets {
            expected ||= from.port == to.port && (same_endpoint(from, to) || hub.port == 0 && (net.is_private_use(from.address) || net.is_loopback(from.address)))
        }
        if !expected { continue }
        if peer, secret, read := found_read(packet[:n], find[:], &scalar); read { return {at = from, hub = hub, key = peer, secret = secret}, true }
    }
    return
}

find_lan_invite :: proc(udp: net.UDP_Socket, fd: c.int, lan: net.Endpoint, chosen: int, sid: u64, code: Invite_Code, d: ^Discovery) -> (Found_Peer, bool) {
    if env("ECO_LAN") == "0" { return {}, false }
    broadcasts: []net.IP4_Address
    if !net.is_loopback(lan.address) {
        if net.set_option(udp, .Broadcast, true) != nil {
            d.broadcast_failed = true
            return {}, false
        }
        ok: bool
        broadcasts, ok = subnet_broadcasts()
        d.interfaces_failed = !ok
    }
    return search(udp, fd, search_targets(lan, chosen, broadcasts), {}, sid, code, INVITE_SEARCH, d)
}

valid_code :: proc(code: Invite_Code) -> bool {
    code := code
    parsed, ok := parse_invite(string(code[:]))
    return ok && parsed == code
}

// Advertisements live only on the authenticated connection of a listener. A short lease also removes them
// after a crash or a lost withdrawal.
publish_invite :: proc(s: ^Server) {
    r, v := &s.internet, &s.invite
    tag: Invite_Tag
    if invite_live(v) { tag = v.tag }
    if r.published == tag && (tag == {} || time.tick_since(r.announced) < time.Second) { return }
    r.published, r.announced = tag, time.tick_now()
    message: [PUBLISH_BYTES]byte
    message[0] = byte(Hub_Message.Publish)
    copy(message[1:], tag[:])
    _ = tp.message_send(&s.network.endpoint, r.id, 0, message[:])
}

PUBLISH_BYTES :: 1+size_of(Invite_Tag)
LOOKUP_BYTES :: PUBLISH_BYTES+8
MATCH_BYTES :: LOOKUP_BYTES+6

read_match :: proc(message: []byte) -> (tag: Invite_Tag, sid: u64, ep: net.Endpoint, ok: bool) {
    if len(message) != MATCH_BYTES || message[0] != byte(Hub_Message.Match) { return }
    copy(tag[:], message[1:])
    sid = get_u64(message[PUBLISH_BYTES:])
    ep = relay_endpoint(message[LOOKUP_BYTES:])
    return tag, sid, ep, ep.port != 0 && sid != 0 && tag != {}
}

receive_invite_match :: proc(s: ^Server, message: []byte) {
    tag, sid, ep, ok := read_match(message)
    v := &s.invite
    if !ok || !invite_live(v) || v.tag != tag || v.guest.at != {} && time.tick_since(v.guest.at) < INVITE_MATCH && v.guest.sid != sid { return }
    v.guest = {sid, ep, time.tick_now()}
    // Opens the NAT for the search that comes next.
    _, _ = net.send_udp(s.network.outside.socket, []byte{'E', 'C', 'O'}, ep)
}

// Asks the coordinator from the socket that then searches and pairs, so that the other NAT knows its address.
find_wan_invite :: proc(udp: ^tp.Udp, fd: c.int, lan: net.Endpoint, own: tp.Key_Pair, sid: u64, code: Invite_Code, d: ^Discovery) -> (found: Found_Peer, ok: bool) {
    if !load_relay_settings() { return }
    cfg, valid := relay_for_endpoint(lan)
    if !valid || cfg.address.kind == .None { return }
    tag := invite_tag(code, cfg.key) or_return
    e := new(tp.Endpoint)
    defer free(e)
    if !tp.endpoint_init(e, {transport = tp.udp_transport(udp), protocol = PROTOCOL, reserved = PAIR_MARKER, identity = own}) { return }
    defer tp.endpoint_destroy(e)
    addresses: [2]tp.Address
    before := udp.sent
    d.attempted = true
    defer d.sent ||= udp.sent != before
    hub, _ := tp.endpoint_connect(e, {peer = cfg.key, addresses = relay_addresses(cfg, &addresses)})
    lookup: [LOOKUP_BYTES]byte
    lookup[0] = byte(Hub_Message.Lookup)
    copy(lookup[1:], tag[:])
    put_u64(lookup[PUBLISH_BYTES:], sid)
    connected := false
    asked: time.Tick
    for start := time.tick_now(); time.tick_since(start) < 6*time.Second && eco_stopping() == 0; {
        for event in tp.endpoint_update(e, seconds()) {
            #partial switch event.kind {
            case .Connected: connected = true
            case .Disconnected: return
            case .Message:
                named, session, ep, valid := read_match(event.data)
                if !valid || named != tag || session != sid { continue }
                stats, _ := tp.connection_stats(e, hub)
                hub_at, _ := tp.address_to_endpoint(stats.address)
                found, ok = search(udp.socket, fd, {ep, hub_at}, hub_at, sid, code, PAIR_HANDSHAKE, d)
                found.at = ep // whichever way the answer came
                return
            }
        }
        if connected && time.tick_since(asked) >= 300*time.Millisecond {
            asked = time.tick_now()
            _ = tp.message_send(e, hub, 0, lookup[:])
        }
        _ = eco_wait(fd, c.int(min(tp.endpoint_due(e), 0.1)*1000+0.999))
    }
    return
}
