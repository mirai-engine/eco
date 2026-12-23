package eco

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import "core:time"
import tp "transport"

// A coordinator introduces the devices that its trust store names, so that they connect directly. It
// carries none of their traffic. A listener stays connected to it, and a client connects while it looks
// for one.

Relay_Config :: struct {
    address: tp.Address,
    key: tp.Key,
    mapped: bool, // ask the router for a port and name it too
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
    if mode != "" && mode != "0" { return {}, false } // a coordinator carries nothing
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

mapping_begin :: proc(m: ^Mapping, n: ^Net) {
    if !m.started { m.started = tp.mapping_start(&m.port, n.udp.address.port) }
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
    net: Net,
    config: Relay_Config,
    id: tp.Connection,
    connected: bool,
    tried: time.Tick,
    mapping: Mapping,
    published: Invite_Code,
    announced: time.Tick,
}

tick_registration :: proc(r: ^Registration, invite: ^Invitation) {
    e := &r.net.endpoint
    if r.id == 0 && (r.tried == {} || time.tick_since(r.tried) >= time.Second) {
        r.tried = time.tick_now()
        r.id, _ = tp.endpoint_connect(e, {peer = r.config.key, addresses = {r.config.address}})
    }
    if !r.connected { return }
    if mapping_external(&r.mapping) != r.mapping.told { mapping_advertise(&r.mapping, e, r.id, true) }
    publish_invite(r, invite)
}

registration_event :: proc(s: ^Server, r: ^Registration, event: tp.Event) {
    #partial switch event.kind {
    case .Connected:
        r.connected = true
        mapping_advertise(&r.mapping, &r.net.endpoint, r.id, true)
    case .Disconnected:
        r.id, r.connected, r.published, r.tried = 0, false, {}, time.tick_now()
    case .Message: receive_invite_match(s, r, event.data)
    // It introduces, and has no rights here.
    case .Opened: _ = tp.stream_reset(&r.net.endpoint, event.stream)
    }
}

// What a device and the coordinator say to each other besides, in messages that are repeated until they are
// answered.
Hub_Message :: enum u8 { Publish = 1, Lookup, Match }

HUB_PEERS :: 128

Hub_Peer :: struct {
    id: tp.Connection,
    key: [32]byte,
    published: Invite_Code,
    published_at: time.Tick,
}

Relay_Hub :: struct {
    net: Net,
    clients: string,
    peers: [HUB_PEERS]Hub_Peer,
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
    case .Disconnected: if peer != nil { peer^ = {} }
    case .Message: if peer != nil { hub_message(hub, peer, event.data) }
    case .Opened: _ = tp.stream_reset(&hub.net.endpoint, event.stream)
    }
}

// Withdrawing a device from the store ends what it has here.
relay_expire :: proc(hub: ^Relay_Hub) {
    if hub.checked != {} && time.tick_since(hub.checked) < time.Second { return }
    hub.checked = time.tick_now()
    for &peer in hub.peers {
        if peer.id == 0 || trust_permits(hub.clients, peer.key[:]) { continue }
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
    desc := tp.Endpoint_Desc{identity = own, coordinator = true, max_connections = HUB_PEERS, max_per_key = HUB_PEERS}
    desc.authorize = {hub, proc(data: rawptr, peer: tp.Key, claim: []u8) -> bool {
        peer := peer
        return trust_permits((cast(^Relay_Hub)data).clients, peer[:])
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
