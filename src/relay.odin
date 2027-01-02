package eco

import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import tp "transport"

// A coordinator introduces devices, so that they connect directly. A listener stays connected to it, and a client
// as long as it looks for one or needs it for the way to it. When nothing gets through between two of them it
// passes on what they send, sealed as it is and slowly: relay_allows says what for. It decides nothing: each
// computer lets in who is in its own trust store.
//
// Eco comes with one, which this computer uses unless relay.conf names another or says "off". Its key is what
// counts. The address here works without a name server, and the name is where it would move to.
PUBLIC_RELAY_NAME :: "mirai.net.ar"
PUBLIC_RELAY :: "18.224.216.170:9443"
PUBLIC_RELAY_KEY :: "8576c3baf4945b3ab32e14c14503cb109061b55eb6983821c10a577b1dccfe3d"
RELAY_OFF :: "off"

Relay_Config :: struct {
    address: tp.Address,
    key: tp.Key,
    mapped: bool, // ask the router for a port and name it too
}

RELAY_GRACE :: 3*time.Second // for a direct path to come back before a call is refused that was there before
RELAY_CODE :: 16 // of a stream that ended for this
RELAY_REFUSED :: "no direct path to that computer: this operation is not carried through the coordinator"
RELAY_SCREEN :: "no direct path to that computer, and the coordinator does not carry its screen"

// Whether a call may go by way of the coordinator, subject to its rate limit.
// Files and TCP/UDP tunnels are carried rate-limited; screen video and captures require a direct path.
relay_allows :: proc(op: Op, moved: u64 = 0) -> bool {
    _ = moved
    #partial switch op {
    case .Ping, .Stat, .List, .Read, .Write, .Hash, .Watch, .Run, .Tty, .Tcp, .Udp,
         .Start, .Attach, .Jobs, .Kill, .Snapshot, .Job_Send, .Job_Wait,
         .Shares, .Request_Share, .Agent, .Request_Agents, .Redeem,
         .Desktop_Input, .Desktop_Query, .Desktop_Control: return true
    }
    return false
}

link_relayed :: proc(link: ^Link) -> bool {
    if link.net == nil { return false }
    stats, _ := tp.connection_stats(&link.net.endpoint, link.id)
    return stats.relayed
}

// Whether a call goes on now. One that may not waits for a direct path, and is over when none comes. What of it
// waits to go is dropped, so the reason goes with the reset.
relay_permits :: proc(stream: ^Stream, call: ^Server_Call) -> bool {
    if !link_relayed(stream.link) { call.relayed = {}; return true }
    if call.relayed == {} { call.relayed = time.tick_now() }
    if relay_allows(call.op, call.moved) { return true }
    if time.tick_since(call.relayed) >= RELAY_GRACE {
        _ = tp.stream_reset(&stream.link.net.endpoint, stream.id, RELAY_CODE)
        stream.ended = true
    }
    return false
}

// What the coordinator carries for two devices each way, from ECO_RELAY_RATE in KiB per second; 0 for nothing.
relay_limits :: proc(text: string) -> (limits: tp.Relay_Desc, ok: bool) {
    if text == "" { return {enabled = true}, true }
    rate, valid := decimal_seconds(text)
    if !valid || rate > 1 << 20 { return {}, false }
    return {enabled = rate > 0, rate = int(rate) << 10, burst = max(int(rate) << 12, 64 << 10), total = int(rate) << 13}, true
}

relay_config :: proc() -> (Relay_Config, bool) {
    cfg, ok := parse_relay(env("ECO_RELAY"), env("ECO_RELAY_PEER"), env("ECO_RELAY_ONLY"))
    cfg.mapped = env("ECO_PORTMAP") == "1"
    return cfg, ok
}

// What listens on this computer only, or is reached there, is nobody's business outside unless the owner says so.
relay_for_endpoint :: proc(ep: net.Endpoint) -> (Relay_Config, bool) {
    cfg, valid := relay_config()
    if family(ep) != .IP4 || relay_public(cfg.key) && net.is_loopback(ep.address) { return {}, valid }
    return cfg, valid
}

relay_public :: proc(key: tp.Key) -> bool {
    public: tp.Key
    return decode_key(PUBLIC_RELAY_KEY, public[:]) && key == public
}

// A one-shot join has no second attempt. Give DNS a short head start on the first dial only.
// Refresh in the background thereafter. Both candidates have to prove the same identity.
relay_addresses :: proc(cfg: Relay_Config, buffer: ^[2]tp.Address) -> []tp.Address {
    buffer[0] = cfg.address
    if !relay_public(cfg.key) { return buffer[:1] }
    @static asked: time.Tick
    first := asked == {}
    if first || time.tick_since(asked) >= 10*time.Minute {
        asked = time.tick_now()
        if thread.create_and_start(relay_resolve, self_cleanup = true) != nil && first {
            for sync.atomic_load(&relay_found) == 0 && time.tick_since(asked) < 200*time.Millisecond {
                time.sleep(2*time.Millisecond)
            }
        }
    }
    found := transmute([4]byte)sync.atomic_load(&relay_found)
    if found == {} { return buffer[:1] }
    buffer[0] = tp.address_ip4(found[0], found[1], found[2], found[3], int(cfg.address.port))
    if buffer[0] == cfg.address { return buffer[:1] }
    buffer[1] = cfg.address
    return buffer[:]
}

@(private="file") relay_found: u32

@(private="file")
relay_resolve :: proc() {
    ep, err := net.resolve_ip4(PUBLIC_RELAY_NAME + ":9443")
    if err == nil && relay_unicast(ep) { sync.atomic_store(&relay_found, transmute(u32)ep.address.(net.IP4_Address)) }
    free_all(context.temp_allocator)
}

parse_relay :: proc(address, pin, mode: string) -> (cfg: Relay_Config, ok: bool) {
    if mode != "" && mode != "0" { return {}, false } // a direct path always comes first
    if (address == "" || address == RELAY_OFF) && pin == "" { return {}, true }
    ep, parsed := net.parse_endpoint(address)
    if !parsed || !relay_unicast(ep) || !decode_key(pin, cfg.key[:]) || cfg.key == {} { return {}, false }
    cfg.address = tp.address_from_endpoint(ep)
    return cfg, true
}

relay_unicast :: proc(ep: net.Endpoint) -> bool {
    return family(ep) == .IP4 && ep.port > 0 && ep.port <= 65535 &&
           !net.is_unspecified(ep.address) && !net.is_multicast(ep.address) &&
           !net.is_limited_broadcast(ep.address)
}

Saved_Relay :: struct {
    address, key: string, // none when it is off
    mapped: bool,
    own: bool, // the owner's, and not the one that Eco comes with
}

// The coordinator of this computer, from the environment or relay.conf, or else the one that Eco comes with.
saved_relay :: proc() -> (r: Saved_Relay, ok: bool) {
    r = {address = env("ECO_RELAY"), key = env("ECO_RELAY_PEER"), mapped = env("ECO_PORTMAP") == "1"}
    if r.address == "" && r.key == "" {
        home := eco_home()
        if home == "" { return }
        data, err := read_config(fmt.tprintf("%s/relay.conf", home), 192)
        if err != nil && err != .Not_Exist { return }
        parts := strings.split_n(strings.trim_space(string(data)), "\t", 4, context.temp_allocator)
        if len(parts) == 3 && parts[2] == "map" { r.mapped, parts = true, parts[:2] }
        switch {
        case err == .Not_Exist: r.address, r.key = PUBLIC_RELAY, PUBLIC_RELAY_KEY
        case len(parts) == 1 && parts[0] == RELAY_OFF: return {}, true
        case len(parts) != 2: return
        case: r.address, r.key = parts[0], parts[1]
        }
    }
    if r.address == RELAY_OFF && r.key == "" { return {}, true }
    if strings.equal_fold(r.key, PUBLIC_RELAY_KEY) { r.address = PUBLIC_RELAY } // which may have moved since
    else { r.own = true }
    _, ok = parse_relay(r.address, r.key, "")
    return r, ok && r.address != ""
}

// A single environment snapshot binds the on-demand daemon to the selected relay and pin.
load_relay_settings :: proc() -> bool {
    if env("ECO_RELAY") == "" && env("ECO_RELAY_PEER") == "" {
        saved := saved_relay() or_return
        if saved.mapped && env("ECO_PORTMAP") == "" && os.set_env("ECO_PORTMAP", "1") != nil ||
           os.set_env("ECO_RELAY", saved.address if saved.address != "" else RELAY_OFF) != nil ||
           saved.key != "" && os.set_env("ECO_RELAY_PEER", saved.key) != nil { return false }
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
        r, ok := saved_relay()
        if !ok { return error_exit("invalid relay configuration") }
        if r.address == "" { fmt.println(RELAY_OFF); return 0 }
        fmt.printfln("%s\t%s%s", r.address if r.own else PUBLIC_RELAY_NAME, r.key, "\tmap" if r.mapped else "")
        return 0
    }
    if len(args) == 1 && args[0] == "clear" {
        if err := os.remove(path); err != nil && err != .Not_Exist {
            return error_exit("cannot clear relay settings")
        }
        return 0
    }
    text := RELAY_OFF + "\n"
    if len(args) != 1 || args[0] != RELAY_OFF {
        mapping := len(args) == 4 && args[3] == "--map"
        if (!mapping && len(args) != 3) || args[0] != "set" { return error_exit(USAGE) }
        cfg, valid := parse_relay(args[1], args[2], "")
        if !valid || cfg.address.kind == .None { return error_exit("expected IPv4:port and relay key") }
        text = fmt.tprintf("%s\t%s%s\n", args[1], args[2], "\tmap" if mapping else "")
    }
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

Mapping :: struct {
    port: tp.Port_Mapping,
    started: bool,
    told: tp.Address,
}

mapping_begin :: proc(m: ^Mapping, udp: ^tp.Udp) {
    if !m.started { m.started = tp.mapping_start(&m.port, udp.address.port) }
}

mapping_end :: proc(m: ^Mapping) { if m.started { tp.mapping_close(&m.port) }; m^ = {} }

mapping_external :: proc(m: ^Mapping) -> tp.Address {
    if !m.started { return {} }
    status := tp.mapping_poll(&m.port)
    return status.external if status.phase == .Mapped else {}
}

// Tells the coordinator of the mapped port, if there is one.
mapping_advertise :: proc(m: ^Mapping, e: ^tp.Endpoint, hub: tp.Connection, listens := false) {
    m.told = mapping_external(m)
    if m.told.kind != .None { _ = tp.connection_advertise(e, hub, {m.told}) }
    else if listens { _ = tp.connection_advertise(e, hub, nil) }
}

ADVERTISE_REFRESH :: 3*time.Second

// Private RFC 1918 and CGNAT/Tailscale IPv4 addresses that a listener may advertise to its coordinator.
is_local_advertise_ip4 :: proc(ip: net.IP4_Address) -> bool {
    return ip[0] == 10 ||
           ip[0] == 172 && ip[1] >= 16 && ip[1] <= 31 ||
           ip[0] == 192 && ip[1] == 168 ||
           ip[0] == 100 && ip[1] >= 64 && ip[1] <= 127
}

collect_advertise_addresses :: proc(listen: net.Endpoint, mapped: tp.Address, lan_enabled: bool,
                                    default_local: tp.Address, interfaces: []net.Network_Interface) -> (out: [tp.ADDRESSES]tp.Address, count: int) {
    add :: proc(out: ^[tp.ADDRESSES]tp.Address, count: ^int, addr: tp.Address) {
        if addr.kind == .None || count^ >= len(out) { return }
        for prev in out[:count^] { if prev == addr { return } }
        out[count^] = addr
        count^ += 1
    }
    add(&out, &count, mapped)
    if !lan_enabled || listen.port <= 0 || listen.port > 65535 { return }
    ip, is_ip4 := listen.address.(net.IP4_Address)
    if !is_ip4 || net.is_loopback(ip) { return }
    if net.is_unspecified(ip) {
        if default_local.kind == .IP4 {
            dip := net.IP4_Address{default_local.ip[0], default_local.ip[1], default_local.ip[2], default_local.ip[3]}
            if is_local_advertise_ip4(dip) { add(&out, &count, tp.address_ip4(dip[0], dip[1], dip[2], dip[3], listen.port)) }
        }
        for iface in interfaces {
            if iface.link.state != {} && .Up not_in iface.link.state || .Loopback in iface.link.state { continue }
            for lease in iface.unicast {
                uip := lease.address.(net.IP4_Address) or_continue
                if is_local_advertise_ip4(uip) { add(&out, &count, tp.address_ip4(uip[0], uip[1], uip[2], uip[3], listen.port)) }
            }
        }
        return
    }
    if is_local_advertise_ip4(ip) { add(&out, &count, tp.address_ip4(ip[0], ip[1], ip[2], ip[3], listen.port)) }
    return
}

server_advertise_addresses :: proc(listen: net.Endpoint, mapped: tp.Address, lan_enabled: bool) -> ([tp.ADDRESSES]tp.Address, int) {
    default_local: tp.Address
    interfaces: []net.Network_Interface
    if lan_enabled && listen.port > 0 && listen.port <= 65535 {
        if ip, is_ip4 := listen.address.(net.IP4_Address); is_ip4 && net.is_unspecified(ip) {
            context.allocator = context.temp_allocator
            default_local = tp.address_local(.IP4, listen.port)
            if found, err := net.enumerate_interfaces(); err == nil { interfaces = found }
        }
    }
    return collect_advertise_addresses(listen, mapped, lan_enabled, default_local, interfaces)
}

registration_advertise :: proc(s: ^Server, force := false) {
    r, e := &s.internet, &s.network.endpoint
    r.advertised_at = time.tick_now()
    mapped := mapping_external(&r.mapping)
    listen := s.listen
    if listen.port == 0 { listen.port = int(s.network.udp.address.port) }
    addrs, count := server_advertise_addresses(listen, mapped, env("ECO_LAN") != "0")
    changed := force || mapped != r.mapping.told || count != r.advertised_count || addrs != r.advertised
    r.mapping.told = mapped
    if !changed { return }
    r.advertised, r.advertised_count = addrs, count
    _ = tp.connection_advertise(e, r.id, addrs[:count])
}

// The connection of a listener to the coordinator, on the socket that faces the internet.
Registration :: struct {
    config: Relay_Config,
    id: tp.Connection,
    connected: bool,
    tried: time.Tick,
    mapping: Mapping,
    advertised: [tp.ADDRESSES]tp.Address,
    advertised_count: int,
    advertised_at: time.Tick,
    published: Invite_Tag,
    announced: time.Tick,
    admitted: [dynamic]byte, // what publish_admissions said last
    admitted_at, scanned: time.Tick,
    wait: time.Duration, // until the next try, longer each time that nobody answers
}

REGISTRATION_WAIT :: 16*time.Second

tick_registration :: proc(s: ^Server) {
    r, e := &s.internet, &s.network.endpoint
    if r.id == 0 && (r.tried == {} || time.tick_since(r.tried) >= r.wait) {
        addresses: [2]tp.Address
        r.tried, r.wait = time.tick_now(), clamp(2*r.wait, time.Second, REGISTRATION_WAIT)
        r.id, _ = tp.endpoint_connect(e, {peer = r.config.key, addresses = relay_addresses(r.config, &addresses)})
    }
    if !r.connected { return }
    if mapping_external(&r.mapping) != r.mapping.told || r.advertised_at == {} || time.tick_since(r.advertised_at) >= ADVERTISE_REFRESH {
        registration_advertise(s)
    }
    publish_invite(s)
    publish_admissions(s)
}

registration_address :: proc(s: ^Server) -> net.Endpoint {
    if !s.internet.connected { return {} }
    stats, _ := tp.connection_stats(&s.network.endpoint, s.internet.id)
    ep, _ := tp.address_to_endpoint(stats.address)
    return ep
}

registration_event :: proc(s: ^Server, event: tp.Event) {
    r, e := &s.internet, &s.network.endpoint
    #partial switch event.kind {
    case .Connected:
        r.connected, r.wait = true, 0
        registration_advertise(s, force = true)
    case .Disconnected:
        r.id, r.connected, r.published, r.tried = 0, false, {}, time.tick_now()
        r.advertised, r.advertised_count, r.advertised_at = {}, 0, {}
        r.wait = max(r.wait, time.Second)
        clear(&r.admitted)
        r.admitted_at = {}
    case .Message:
        receive_invite_match(s, event.data)
        receive_guest(s, event.data)
    // It introduces, and has no rights here.
    case .Opened: _ = tp.stream_reset(e, event.stream)
    }
}

// What a device and the coordinator say to each other besides, in messages that are repeated until they are
// answered.
Hub_Message :: enum u8 { Publish = 1, Lookup, Match, Admit, Guest }
