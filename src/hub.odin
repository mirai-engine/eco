package eco

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:mem"
import "core:net"
import "core:time"
import tp "transport"

// The coordinator. It keeps nothing but what the devices connected to it say, and forgets that soon after they
// stop. With a trust store it serves the devices in it, and those that they vouch for. Without one it serves
// everybody, as the one that Eco comes with does: who may reach whom is for the two computers to say, and here
// each gets a share small enough that nobody can use up what is for all, or what the owner pays for.

HUB_PEERS :: 128        // with a trust store
HUB_PUBLIC_PEERS :: 1024 // each takes up to 270 KiB
HUB_KEY_PEERS :: 16     // of one device, when it serves everybody
HUB_ADDRESS_PEERS :: 64 // of one address, behind which many can be
HUB_LOOKUPS :: 40       // codes that a connection may ask for: one asks at most twenty times
HUB_MATCHES :: HUB_PUBLIC_PEERS // one for each host that is connected
HUB_DAY :: 1024         // MiB that it relays in a day when it serves everybody

Hub_Peer :: struct {
    id: tp.Connection,
    key: [32]byte,
    published: Invite_Code,
    published_at: time.Tick,
    tag: [32]byte, // of the invite it came with
    lookups: int,
}

// What a computer vouches for: a device, or else the digest of a voucher.
Admitted :: struct { value: [32]byte, guest: bool }
Admission :: struct { sponsor: [32]byte, ends: time.Tick }

ADMISSIONS_EACH :: INVITES_MAX+GUESTS_MAX
VOUCHER_PEERS :: 4 // connections that one invite may open at the coordinator

// Two computers that a code brought together, whose pairing passes here in case nothing else gets through.
Hub_Match :: struct {
    sid: u64,
    host: [32]byte,
    ends: [2]net.Endpoint,
    began: time.Tick,
    packets: int, // since first, also those of the matches of this host before
    first: time.Tick,
}
MATCH_LIFE :: PAIR_WAIT+PAIR_LINGER
MATCH_PACKETS :: 3000 // four in a second from both, for as long as it lives, with some to spare

Relay_Hub :: struct {
    net: Net,
    clients: string, // the trust store, or none
    peers: []Hub_Peer, // by the place of the connection
    admissions: map[Admitted]Admission,
    vouched: map[[32]byte]int, // how many of them each sponsor has
    matches: [HUB_MATCHES]Hub_Match,
    checked: time.Tick,
    day: Hub_Day,
}

// All that it sends in a day, whatever for, when it serves everybody. After that it only trickles.
Hub_Day :: struct {
    most, sent, tokens: int,
    began, filled: time.Tick,
    // What went to each address, of which some share a place. Nobody chooses with whom.
    to: [HUB_DAY_PLACES]int,
    mix: u64,
}
HUB_TRICKLE :: 16 << 10 // bytes in a second
HUB_DAY_PLACES :: 1 << 14
HUB_DAY_ADDRESSES :: 8 // that together can use up a day
UDP_HEADERS :: 28 // with that of IPv4, which are paid too

hub_day_allows :: proc(d: ^Hub_Day, now: time.Tick, size: int, address := tp.Address{}) -> bool {
    if d.most == 0 { return true }
    if d.began == {} || time.tick_diff(d.began, now) >= 24*time.Hour {
        d.began, d.sent, d.tokens, d.filled, d.to = now, 0, 0, now, {}
        random_bytes(mem.ptr_to_bytes(&d.mix))
        d.mix |= 1
    }
    ip := address.ip
    to := &d.to[(u64(get_u32(ip[:]))+1)*d.mix >> 50]
    if to^ >= d.most/HUB_DAY_ADDRESSES { return false }
    to^ += size
    if d.sent < d.most { d.sent += size; return true }
    if gone := time.tick_diff(d.filled, now); gone >= 100*time.Millisecond {
        d.tokens, d.filled = min(d.tokens+int(min(gone, 4*time.Second)*HUB_TRICKLE/time.Second), 4*HUB_TRICKLE), now
    }
    if d.tokens < size { return false }
    d.tokens -= size
    return true
}

hub_send :: proc(data: rawptr, batch: []tp.Datagram) {
    hub, now := cast(^Relay_Hub)data, time.tick_now()
    // What is over is lost, as on any path that is full.
    start := 0
    for d, i in batch {
        if hub_day_allows(&hub.day, now, len(d.bytes)+UDP_HEADERS, d.address) { continue }
        net_send(&hub.net, batch[start:i])
        start = i+1
    }
    net_send(&hub.net, batch[start:])
}

hub_receive :: proc(data: rawptr, batch: []tp.Datagram) -> int {
    hub := cast(^Relay_Hub)data
    kept := 0
    for datagram in batch[:net_receive(&hub.net, batch)] {
        if len(datagram.bytes) >= 4 && string(datagram.bytes[:4]) == PAIR_MARKER { hub_pairing(hub, datagram); continue }
        batch[kept] = datagram
        kept += 1
    }
    return kept
}

// Passes a packet of a pairing on to the other of the two, as it is. They check each other, by the number that
// both show, and this end can no more stand between them than anybody on the path.
hub_pairing :: proc(hub: ^Relay_Hub, datagram: tp.Datagram) {
    header, ok := parse_header(datagram.bytes)
    if !ok || header.kind != .Code_Pair && header.kind != .Pair_Reply || len(datagram.bytes) > max(PAIR_REPLY_MAX, PAIR_FINAL_MAX) { return }
    from, _ := tp.address_to_endpoint(datagram.address)
    for &m in hub.matches {
        if m.sid != header.id || time.tick_since(m.began) >= MATCH_LIFE { continue }
        way := 0 if header.kind == .Pair_Reply else 1 // from the host, or from who has the code
        if !same_endpoint(from, m.ends[way]) || m.packets >= MATCH_PACKETS { continue }
        m.packets += 1
        copied := [1]tp.Datagram{{tp.address_from_endpoint(m.ends[1-way]), datagram.bytes}}
        hub_send(hub, copied[:])
        return
    }
}

hub_peer :: proc(hub: ^Relay_Hub, id: tp.Connection) -> ^Hub_Peer { return &hub.peers[tp.connection_place(id)] }

hub_event :: proc(hub: ^Relay_Hub, event: tp.Event) {
    peer := hub_peer(hub, event.connection)
    if event.kind != .Connected && peer.id != event.connection { return }
    #partial switch event.kind {
    case .Connected:
        peer^ = {id = event.connection, key = event.peer}
        if tag, given := claim_tag(event.data); given && hub_admitted(hub, tag, false) {
            peer.tag = tag
            hub_announce(hub, peer)
        }
    case .Disconnected: peer^ = {}
    case .Message: hub_message(hub, peer, event.data)
    case .Opened: _ = tp.stream_reset(&hub.net.endpoint, event.stream)
    }
}

// Each second. Withdrawing a device from the store ends what it has here, and what it said of others.
hub_expire :: proc(hub: ^Relay_Hub) {
    if hub.checked != {} && time.tick_since(hub.checked) < time.Second { return }
    hub.checked = time.tick_now()
    here := make(map[[32]byte]bool, context.temp_allocator)
    for &peer in hub.peers { if peer.id != 0 { here[peer.key] = true } }
    gone := make([dynamic]Admitted, context.temp_allocator)
    clear(&hub.vouched)
    for value, a in hub.admissions {
        // Where everybody may come, what is said lasts no longer than who says it.
        if time.tick_since(a.ends) >= 0 || !hub_trusts(hub, a.sponsor) || hub.clients == "" && !here[a.sponsor] { append(&gone, value) }
        else { hub.vouched[a.sponsor] += 1 }
    }
    for value in gone { delete_key(&hub.admissions, value) }
    for &m in hub.matches { if m.sid != 0 && !here[m.host] { m = {} } }
    for &peer in hub.peers {
        if peer.id == 0 { continue }
        if peer.tag != {} { if hub_admitted(hub, peer.tag, false) { hub_announce(hub, &peer) } else { peer.tag = {} } }
        if hub_trusts(hub, peer.key) || peer.tag != {} || hub_admitted(hub, peer.key, true) { continue }
        _ = tp.endpoint_abort(&hub.net.endpoint, peer.id)
        peer = {}
    }
}

hub_trusts :: proc(hub: ^Relay_Hub, key: [32]byte) -> bool {
    key := key
    return hub.clients == "" || trust_permits(hub.clients, key[:])
}

hub_admitted :: proc(hub: ^Relay_Hub, value: [32]byte, guest: bool) -> bool {
    a, found := hub.admissions[{value, guest}]
    return found && time.tick_since(a.ends) < 0
}

claim_tag :: proc(claim: []byte) -> (tag: [32]byte, ok: bool) {
    if len(claim) != 1+32 || claim[0] != CLAIM_VOUCHER { return }
    return voucher_tag(claim[1:]), true
}

hub_admits :: proc(hub: ^Relay_Hub, peer: [32]byte, claim: []byte) -> bool {
    // Who comes with an invite hears that it is over, also where everybody may come.
    if hub_admitted(hub, peer, true) || hub_trusts(hub, peer) && (hub.clients != "" || len(claim) == 0) { return true }
    tag, given := claim_tag(claim)
    if !given || !hub_admitted(hub, tag, false) { return false }
    count := 0
    for &other in hub.peers { if other.id != 0 && other.tag == tag { count += 1 } }
    return count < VOUCHER_PEERS
}

hub_admit :: proc(hub: ^Relay_Hub, sponsor: ^Hub_Peer, rows: []byte) {
    if len(rows) == 0 || len(rows)%ADMISSION_BYTES != 0 || !hub_trusts(hub, sponsor.key) { return }
    for left := rows; len(left) > 0; left = left[ADMISSION_BYTES:] {
        if left[0] > 1|ADMISSION_OVER { continue }
        value := Admitted{guest = left[0]&1 == 1}
        copy(value.value[:], left[1:ADMISSION_BYTES])
        old, found := hub.admissions[value]
        if left[0]&ADMISSION_OVER != 0 {
            if found && old.sponsor == sponsor.key { delete_key(&hub.admissions, value); hub.vouched[sponsor.key] -= 1 }
            continue
        }
        // The first that vouches counts for as long as it does.
        if found && old.sponsor != sponsor.key && time.tick_since(old.ends) < 0 { continue }
        if !found || old.sponsor != sponsor.key {
            if hub.vouched[sponsor.key] >= ADMISSIONS_EACH { continue }
            hub.vouched[sponsor.key] += 1
        }
        hub.admissions[value] = {sponsor.key, time.tick_add(time.tick_now(), ADMISSION_LIFE)}
    }
}

// Tells whose invite it is, until it is used or over.
hub_announce :: proc(hub: ^Relay_Hub, guest: ^Hub_Peer) {
    a := hub.admissions[{guest.tag, false}]
    for &host in hub.peers {
        if host.id == 0 || host.key != a.sponsor || host.key == guest.key { continue }
        message: [65]byte
        message[0] = byte(Hub_Message.Guest)
        copy(message[1:], guest.tag[:])
        copy(message[33:], guest.key[:])
        _ = tp.message_send(&hub.net.endpoint, host.id, 0, message[:])
    }
}

hub_message :: proc(hub: ^Relay_Hub, peer: ^Hub_Peer, message: []byte) {
    code: Invite_Code
    if len(message) > 0 && message[0] == byte(Hub_Message.Admit) { hub_admit(hub, peer, message[1:]); return }
    // With only an invite it can be introduced to whose it is, and nothing else.
    if len(message) < 9 || !hub_admits(hub, peer.key, nil) { return }
    copy(code[:], message[1:])
    switch Hub_Message(message[0]) {
    case .Publish:
        if len(message) == 9 && (code == {} || valid_code(code)) { peer.published, peer.published_at = code, time.tick_now() }
    case .Lookup:
        peer.lookups += 1
        if len(message) == 17 && peer.lookups <= HUB_LOOKUPS && valid_code(code) { introduce_invitation(hub, peer, code, get_u64(message[9:])) }
    case .Match, .Admit, .Guest:
    }
}

// Reject ambiguous codes and never introduce a peer to itself.
introduce_invitation :: proc(hub: ^Relay_Hub, joiner: ^Hub_Peer, code: Invite_Code, sid: u64) {
    host: ^Hub_Peer
    for &peer in hub.peers {
        if peer.id == 0 || peer.published != code || time.tick_since(peer.published_at) >= 4*time.Second { continue }
        if host != nil || peer.key == joiner.key { return }
        host = &peer
    }
    if host == nil || sid == 0 { return }
    e := &hub.net.endpoint
    ends: [2]net.Endpoint
    for peer, i in ([2]^Hub_Peer{host, joiner}) {
        stats, _ := tp.connection_stats(e, peer.id)
        ends[i], _ = tp.address_to_endpoint(stats.address)
        if !relay_unicast(ends[i]) { return }
    }
    hub_match(hub, {sid = sid, host = host.key, ends = ends, began = time.tick_now()})
    for peer, i in ([2]^Hub_Peer{host, joiner}) {
        other := joiner if i == 0 else host
        message: [55]byte
        message[0] = byte(Hub_Message.Match)
        code := code
        copy(message[1:], code[:])
        put_u64(message[9:], sid)
        copy(message[17:], other.key[:])
        relay_address(message[49:], ends[1-i])
        _ = tp.message_send(e, peer.id, 0, message[:])
    }
}

// A computer pairs with one other at a time, so it has one place here.
hub_match :: proc(hub: ^Relay_Hub, next: Hub_Match) {
    next := next
    next.first = next.began
    place: ^Hub_Match
    for &m in hub.matches {
        if m.host == next.host {
            if m.sid == next.sid && m.ends == next.ends { return }
            // Another code gives no more packets.
            if time.tick_since(m.first) < MATCH_LIFE { next.packets, next.first = m.packets, m.first }
            m = next
            return
        }
        if place == nil && (m.sid == 0 || time.tick_since(m.began) >= MATCH_LIFE) { place = &m }
    }
    if place != nil { place^ = next }
}

relay_cli :: proc(args: []string) -> int {
    if len(args) > 0 {
        switch args[0] { case "set", "clear", "status", RELAY_OFF: return relay_settings(args) }
    }
    if len(args) != 2 && len(args) != 3 { return error_exit(USAGE) }
    ep, ok := net.parse_endpoint(args[0])
    if !ok || family(ep) != .IP4 || ep.port <= 0 || ep.port > 65535 {
        return error_exit("expected relay IPv4:port")
    }
    hub := new(Relay_Hub)
    defer free(hub)
    own, loaded := load_identity(args[1])
    if !loaded { return error_exit("invalid relay identity") }
    if len(args) == 3 {
        hub.clients = args[2]
        if _, valid := trust_load(hub.clients); hub.clients == "" || !valid { return error_exit("invalid relay trust store") }
    }
    limits, valid_rate := relay_limits(env("ECO_RELAY_RATE"))
    if !valid_rate { return error_exit("ECO_RELAY_RATE: expected KiB per second, or 0") }
    open := hub.clients == ""
    day, valid_day := u64(HUB_DAY if open else 0), true
    if text := env("ECO_RELAY_DAY"); text != "" { day, valid_day = decimal_seconds(text) }
    if !valid_day || day > 1 << 30 { return error_exit("ECO_RELAY_DAY: expected MiB per day, or 0 for no limit") }
    limits.day = int(day) << 20
    hub.day.most = 2*limits.day // with introductions, answers and what is lost
    desc := tp.Endpoint_Desc{identity = own, coordinator = true, relay = limits, max_connections = HUB_PEERS, max_per_key = HUB_PEERS}
    if open {
        desc.max_connections, desc.max_per_key, desc.max_per_address = HUB_PUBLIC_PEERS, HUB_KEY_PEERS, HUB_ADDRESS_PEERS
        desc.relay.address_day = limits.day/8
    }
    desc.authorize = {hub, proc(data: rawptr, peer: tp.Key, claim: []u8) -> bool {
        return hub_admits(cast(^Relay_Hub)data, peer, claim)
    }}
    hub.peers = make([]Hub_Peer, desc.max_connections)
    defer { delete(hub.peers); delete(hub.admissions); delete(hub.vouched) }
    if !net_open(&hub.net, ep, desc) { return error_exit("cannot listen on relay UDP") }
    defer net_close(&hub.net)
    hub.net.endpoint.desc.transport = {hub, hub_send, hub_receive}
    eco_listening(c.int(ep.port))
    for eco_stopping() == 0 {
        _, _ = runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
        for event in tp.endpoint_update(&hub.net.endpoint, seconds()) { hub_event(hub, event) }
        hub_expire(hub)
        _ = eco_wait(hub.net.fd, net_wait(&hub.net, 1000))
    }
    return 0
}
