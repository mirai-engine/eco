package eco

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import "core:time"
import tp "transport"

// A coordinator introduces the devices that its trust store names, so that they connect directly. A listener
// stays connected to it, and a client as long as it looks for one or needs it for the way to it. When nothing
// gets through between two of them it passes on what they send, sealed as it is and slowly: relay_allows says
// what for.

Relay_Config :: struct {
    address: tp.Address,
    key: tp.Key,
    mapped: bool, // ask the router for a port and name it too
}

RELAY_FILE_MAX :: 256 << 10
RELAY_GRACE :: 3*time.Second // for a direct path to come back before a call is refused that was there before
RELAY_CODE :: 1 // of a stream that ended for this
RELAY_REFUSED :: "no direct path to that computer: through the coordinator Eco carries commands, terminals, jobs and files up to 256 KiB, " +
                 "and no larger files or tunnels"
RELAY_SCREEN :: "no direct path to that computer, and the coordinator does not carry its screen"

// Whether a call may go by way of the coordinator, whose bandwidth is somebody's and shared: what is small or that
// a person reads. moved is what it has carried of a file.
relay_allows :: proc(op: Op, moved: u64 = 0) -> bool {
    #partial switch op {
    case .Ping, .Stat, .List, .Hash, .Watch, .Run, .Tty, .Start, .Attach, .Jobs, .Kill, .Snapshot, .Job_Send, .Job_Wait,
         .Shares, .Request_Share, .Agent, .Request_Agents, .Redeem, .Desktop_Input, .Desktop_Query, .Desktop_Control: return true
    case .Read, .Write: return moved <= RELAY_FILE_MAX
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

relay_for_endpoint :: proc(ep: net.Endpoint) -> (Relay_Config, bool) {
    cfg, valid := relay_config()
    if family(ep) != .IP4 { return {}, valid }
    return cfg, valid
}

parse_relay :: proc(address, pin, mode: string) -> (cfg: Relay_Config, ok: bool) {
    if mode != "" && mode != "0" { return {}, false } // a direct path always comes first
    if address == "" && pin == "" { return {}, true }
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

Saved_Relay :: struct { address, key: string, mapped: bool }

// The coordinator of this computer, from the environment or relay.conf. No address: it has none.
saved_relay :: proc() -> (r: Saved_Relay, ok: bool) {
    r = {env("ECO_RELAY"), env("ECO_RELAY_PEER"), env("ECO_PORTMAP") == "1"}
    if r.address == "" && r.key == "" {
        home := eco_home()
        if home == "" { return }
        data, err := read_config(fmt.tprintf("%s/relay.conf", home), 192)
        if err == .Not_Exist { return {}, true }
        if err != nil { return }
        parts := strings.split_n(strings.trim_space(string(data)), "\t", 4, context.temp_allocator)
        if len(parts) == 3 && parts[2] == "map" { r.mapped, parts = true, parts[:2] }
        if len(parts) != 2 { return }
        r.address, r.key = parts[0], parts[1]
    }
    _, ok = parse_relay(r.address, r.key, "")
    return
}

// A single environment snapshot binds the on-demand daemon to the selected relay and pin.
load_relay_settings :: proc() -> bool {
    if env("ECO_RELAY") == "" && env("ECO_RELAY_PEER") == "" {
        saved := saved_relay() or_return
        if saved.address != "" &&
           (saved.mapped && env("ECO_PORTMAP") == "" && os.set_env("ECO_PORTMAP", "1") != nil ||
            os.set_env("ECO_RELAY", saved.address) != nil || os.set_env("ECO_RELAY_PEER", saved.key) != nil) { return false }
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
    if !valid || cfg.address.kind == .None { return error_exit("expected IPv4:port and relay key") }
    suffix := "\tmap" if mapping else ""
    text := fmt.tprintf("%s\t%s%s\n", args[1], args[2], suffix)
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

// The connection of a listener to the coordinator, on the socket that faces the internet.
Registration :: struct {
    config: Relay_Config,
    id: tp.Connection,
    connected: bool,
    tried: time.Tick,
    mapping: Mapping,
    published: Invite_Code,
    announced: time.Tick,
    admitted: [32]byte, // digest of what publish_admissions said last
    admitted_at, scanned: time.Tick,
}

tick_registration :: proc(s: ^Server) {
    r, e := &s.internet, &s.network.endpoint
    if r.id == 0 && (r.tried == {} || time.tick_since(r.tried) >= time.Second) {
        r.tried = time.tick_now()
        r.id, _ = tp.endpoint_connect(e, {peer = r.config.key, addresses = {r.config.address}})
    }
    if !r.connected { return }
    if mapping_external(&r.mapping) != r.mapping.told { mapping_advertise(&r.mapping, e, r.id, true) }
    publish_invite(s)
    publish_admissions(s)
}

registration_event :: proc(s: ^Server, event: tp.Event) {
    r, e := &s.internet, &s.network.endpoint
    #partial switch event.kind {
    case .Connected:
        r.connected = true
        mapping_advertise(&r.mapping, e, r.id, true)
    case .Disconnected:
        r.id, r.connected, r.published, r.tried = 0, false, {}, time.tick_now()
        r.admitted = {}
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

HUB_PEERS :: 128

Hub_Peer :: struct {
    id: tp.Connection,
    key: [32]byte,
    published: Invite_Code,
    published_at: time.Tick,
    tag: [32]byte, // of the invite it came with
}

Relay_Hub :: struct {
    net: Net,
    clients: string,
    peers: [HUB_PEERS]Hub_Peer,
    admissions: [HUB_ADMISSIONS]Admission,
    checked: time.Tick,
}

hub_event :: proc(hub: ^Relay_Hub, event: tp.Event) {
    peer: ^Hub_Peer
    wanted := event.connection if event.kind != .Connected else 0
    for &slot in hub.peers { if slot.id == wanted { peer = &slot; break } }
    #partial switch event.kind {
    case .Connected:
        if peer == nil { _ = tp.endpoint_abort(&hub.net.endpoint, event.connection); return }
        peer^ = {id = event.connection, key = event.peer}
        if tag, given := claim_tag(event.data); given && hub_admitted(hub, tag, false) {
            peer.tag = tag
            hub_announce(hub, peer)
        }
    case .Disconnected: if peer != nil { peer^ = {} }
    case .Message: if peer != nil { hub_message(hub, peer, event.data) }
    case .Opened: _ = tp.stream_reset(&hub.net.endpoint, event.stream)
    }
}

// Withdrawing a device from the store ends what it has here, and what it said of others.
relay_expire :: proc(hub: ^Relay_Hub) {
    if hub.checked != {} && time.tick_since(hub.checked) < time.Second { return }
    hub.checked = time.tick_now()
    for &peer in hub.peers {
        if peer.id == 0 { continue }
        if peer.tag != {} { if hub_admitted(hub, peer.tag, false) { hub_announce(hub, &peer) } else { peer.tag = {} } }
        if trust_permits(hub.clients, peer.key[:]) { continue }
        for &a in hub.admissions { if a.sponsor == peer.key { a = {} } }
        if peer.tag != {} || hub_admitted(hub, peer.key, true) { continue }
        _ = tp.endpoint_abort(&hub.net.endpoint, peer.id)
        peer = {}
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
    defer free(hub)
    hub.clients = args[2]
    own, loaded := load_identity(args[1])
    if !loaded { return error_exit("invalid relay identity") }
    if _, valid := trust_load(hub.clients); !valid {
        return error_exit("invalid relay trust store")
    }
    limits, valid_rate := relay_limits(env("ECO_RELAY_RATE"))
    if !valid_rate { return error_exit("ECO_RELAY_RATE: expected KiB per second, or 0") }
    desc := tp.Endpoint_Desc{identity = own, coordinator = true, relay = limits, max_connections = HUB_PEERS, max_per_key = HUB_PEERS}
    desc.authorize = {hub, proc(data: rawptr, peer: tp.Key, claim: []u8) -> bool {
        return hub_admits(cast(^Relay_Hub)data, peer, claim)
    }}
    if !net_open(&hub.net, ep, desc) { return error_exit("cannot listen on relay UDP") }
    defer net_close(&hub.net)
    eco_listening(c.int(ep.port))
    for eco_stopping() == 0 {
        _, _ = runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
        for event in tp.endpoint_update(&hub.net.endpoint, seconds()) { hub_event(hub, event) }
        relay_expire(hub)
        _ = eco_wait(hub.net.fd, net_wait(&hub.net, 1000))
    }
    return 0
}
