package eco

import "base:runtime"
import "core:crypto"
import "core:encoding/base64"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import "core:time"
import "deps:blake3"
import tp "transport"

// An unattended invite pairs one computer that is new here while nobody is at this one. The code carries a random
// secret, the key of this computer and how to reach it. Here stays only a digest of the secret, with what the owner
// allows whoever brings it. The secret goes in the claim of an ordinary handshake, which proves both keys.
//
// The coordinator knows this computer and not the new one. A second secret, that comes from the first and does not
// lead back to it, opens the coordinator for the time the invite lives: this computer registers its digest there
// over its authenticated connection. The key that used the invite is registered the same way from then on.
UNATTENDED_PREFIX :: "eco-invite-1:"
UNATTENDED_LINK :: "eco://invite/"
UNATTENDED_MAX :: 1024 // characters of a code
UNATTENDED_TOKEN :: 16
UNATTENDED_ADDRESSES :: 4
UNATTENDED_LIFE_MAX :: 30*24*3600
UNATTENDED_RETRY :: 60 // seconds in which the computer that used it may ask again, as the answer can get lost
UNATTENDED_LINK_SECONDS :: 30

INVITES_HEADER :: "eco-invites-v1\n"
INVITES_MAX :: 64
GUESTS_MAX :: 256

CLAIM_INVITE :: u8(2)  // and the secret
CLAIM_VOUCHER :: u8(3) // and what opens the coordinator

UNATTENDED_GONE :: "that invite was already used, expired or was withdrawn. Ask for another one"
UNATTENDED_BUSY :: "that computer is saving other changes"

Invite_Kind :: enum u8 { Agents, Workspace, Share, Full }

Invite_Grant :: struct {
    kind: Invite_Kind,
    what: string,   // the agents, or the folder. That of a workspace is made when the invite is used
    no_usage: bool, // of the agents
    mask: u8,       // on the folder
    ttl: u64,       // seconds from its use, 0 without end
}

Unattended :: struct {
    proof, tag: [32]byte, // digests of the two secrets
    created, expires, used: u64,
    guest: [32]byte,      // who used it
    name: string,         // that the owner gives to the other computer, or none
    grant: Invite_Grant,
}

Invites :: struct {
    open: [dynamic]Unattended,
    guests: [dynamic][32]byte, // that came with an invite, for the coordinator
}

// What the code says.
Unattended_Code :: struct {
    token: [UNATTENDED_TOKEN]byte,
    host: [32]byte,
    expires: u64,
    relay: net.Endpoint,
    relay_key: [32]byte,
    addresses: [UNATTENDED_ADDRESSES]net.Endpoint,
    count: int,
    name: string,
}

invite_digest :: proc(domain: string, data: []byte) -> [32]byte {
    hasher: blake3.Hasher
    blake3.init(&hasher)
    blake3.update(&hasher, transmute([]byte)domain)
    blake3.update(&hasher, data)
    return blake3.final(&hasher)
}

invite_proof :: proc(token: []byte) -> [32]byte { return invite_digest("eco-unattended-proof-v1", token) }
invite_voucher :: proc(token: []byte) -> [32]byte { return invite_digest("eco-unattended-voucher-v1", token) }
voucher_tag :: proc(voucher: []byte) -> [32]byte { return invite_digest("eco-unattended-tag-v1", voucher) }

// Short, for lists. It is part of a digest and opens nothing.
invite_id :: proc(v: ^Unattended) -> string { return hex_key(v.proof)[:12] }

encode_unattended :: proc(v: ^Unattended_Code) -> string {
    raw: [512]byte
    raw[0] = 1 if v.relay.port != 0 else 0
    n := 1
    n += copy(raw[n:], v.token[:])
    n += copy(raw[n:], v.host[:])
    put_u64(raw[n:], v.expires)
    n += 8
    if v.relay.port != 0 {
        relay_address(raw[n:], v.relay)
        n += 6
        n += copy(raw[n:], v.relay_key[:])
    }
    raw[n] = u8(v.count)
    n += 1
    for ep in v.addresses[:v.count] { relay_address(raw[n:], ep); n += 6 }
    raw[n] = u8(len(v.name))
    n += 1
    n += copy(raw[n:], v.name)
    // Only against a code that was cut or mistyped.
    check := invite_digest("eco-unattended-code-v1", raw[:n])
    n += copy(raw[n:], check[:4])
    defer crypto.zero_explicit(&raw, len(raw))
    text, _ := base64.encode(raw[:n], base64.ENC_URL_TABLE, context.temp_allocator, {.No_Padding})
    return fmt.tprintf("%s%s", UNATTENDED_PREFIX, text)
}

is_unattended :: proc(input: string) -> bool {
    s := strings.trim_space(input)
    return strings.has_prefix(s, UNATTENDED_PREFIX) || strings.has_prefix(s, UNATTENDED_LINK)
}

// A chat may break the code in lines.
parse_unattended :: proc(input: string) -> (v: Unattended_Code, ok: bool) {
    if len(input) > UNATTENDED_MAX { return }
    text := strings.trim_space(input)
    if strings.has_prefix(text, UNATTENDED_LINK) { text = text[len(UNATTENDED_LINK):] }
    else if strings.has_prefix(text, UNATTENDED_PREFIX) { text = text[len(UNATTENDED_PREFIX):] }
    else { return }
    clean := make([dynamic]byte, 0, len(text), context.temp_allocator)
    for b in transmute([]byte)text { if b > ' ' { append(&clean, b) } }
    raw, err := base64.decode(string(clean[:]), base64.DEC_URL_TABLE, context.temp_allocator, {.Strict, .No_Padding})
    if err != nil || len(raw) < 1+UNATTENDED_TOKEN+32+8+1+1+4 { return }
    body := raw[:len(raw)-4]
    check := invite_digest("eco-unattended-code-v1", body)
    if string(check[:4]) != string(raw[len(body):]) || body[0] > 1 { return }
    relayed := body[0] == 1
    rest := body[1:]
    copy(v.token[:], rest)
    copy(v.host[:], rest[UNATTENDED_TOKEN:])
    v.expires = get_u64(rest[UNATTENDED_TOKEN+32:])
    rest = rest[UNATTENDED_TOKEN+40:]
    if relayed {
        if len(rest) < 38+2 { return {}, false }
        v.relay = relay_endpoint(rest)
        copy(v.relay_key[:], rest[6:38])
        if v.relay.port == 0 || v.relay_key == {} { return {}, false }
        rest = rest[38:]
    }
    v.count = int(rest[0])
    if v.count > UNATTENDED_ADDRESSES || len(rest) < 1+6*v.count+1 || v.host == {} { return {}, false }
    for &ep, i in v.addresses[:v.count] {
        ep = relay_endpoint(rest[1+6*i:])
        if ep.port == 0 { return {}, false }
    }
    rest = rest[1+6*v.count:]
    v.name = string(rest[1:])
    if len(v.name) != int(rest[0]) || v.name != "" && !valid_name(v.name) || v.count == 0 && !relayed { return {}, false }
    return v, true
}

invites_path :: proc() -> string {
    home := eco_home()
    return fmt.tprintf("%s/invites.conf", home) if home != "" else ""
}

invite_kinds :: [Invite_Kind]string{.Agents = "agents", .Workspace = "workspace", .Share = "share", .Full = "full"}

// Kind, what, how and for how many seconds. "eco invite join" prints it too.
invite_grant_text :: proc(g: Invite_Grant) -> string {
    kinds := invite_kinds
    how := ""
    #partial switch g.kind {
    case .Agents: how = "no-usage" if g.no_usage else "usage"
    case .Workspace, .Share: how = rights_text(g.mask)
    }
    return fmt.tprintf("%s\t%s\t%s\t%d", kinds[g.kind], g.what, how, g.ttl)
}

parse_invite_grant :: proc(f: []string) -> (g: Invite_Grant, ok: bool) {
    if len(f) != 4 { return }
    g.ttl = decimal_seconds(f[3]) or_return
    g.what = f[1]
    switch f[0] {
    case "agents":
        g.kind, g.no_usage = .Agents, f[2] == "no-usage"
        return g, valid_providers(g.what) && (g.no_usage || f[2] == "usage")
    case "share", "workspace":
        g.kind, g.mask = .Share if f[0] == "share" else .Workspace, parse_rights(f[2])
        folder := Share{workspace = g.kind == .Workspace}
        return g, valid_name(g.what) && g.mask != 0 && g.mask &~ share_rights(&folder) == 0
    case "full":
        g.kind = .Full
        return g, g.what == "" && f[2] == ""
    }
    return {}, false
}

invites_text :: proc(p: ^Invites) -> string {
    b: strings.Builder
    strings.builder_init(&b, context.temp_allocator)
    strings.write_string(&b, INVITES_HEADER)
    for v in p.open {
        guest := hex_key(v.guest) if v.guest != {} else ""
        fmt.sbprintf(&b, "invite\t%s\t%s\t%d\t%d\t%s\t%s\t%s\t%d\n", hex_key(v.proof), hex_key(v.tag), v.created, v.expires,
                     v.name, invite_grant_text(v.grant), guest, v.used)
    }
    for key in p.guests { fmt.sbprintf(&b, "guest\t%s\n", hex_key(key)) }
    return strings.to_string(b)
}

parse_invites :: proc(text: string) -> (p: Invites, ok: bool) {
    p.open = make([dynamic]Unattended, context.temp_allocator)
    p.guests = make([dynamic][32]byte, context.temp_allocator)
    if !strings.has_prefix(text, INVITES_HEADER) || !strings.has_suffix(text, "\n") { return {}, false }
    rest := text[len(INVITES_HEADER):]
    for line in strings.split_iterator(&rest, "\n") {
        if line == "" { continue }
        f := strings.split(line, "\t", context.temp_allocator)
        switch {
        case f[0] == "guest" && len(f) == 2 && len(p.guests) < GUESTS_MAX:
            append(&p.guests, parse_peer(f[1]) or_return)
        case f[0] == "invite" && len(f) == 12 && len(p.open) < INVITES_MAX:
            v := Unattended{name = f[5]}
            v.proof = parse_peer(f[1]) or_return
            v.tag = parse_peer(f[2]) or_return
            v.created = decimal_seconds(f[3]) or_return
            v.expires = decimal_seconds(f[4]) or_return
            v.grant = parse_invite_grant(f[6:10]) or_return
            v.used = decimal_seconds(f[11]) or_return
            if f[10] != "" { v.guest = parse_peer(f[10]) or_return }
            if v.name != "" && !valid_name(v.name) || (v.used != 0) != (v.guest != {}) { return {}, false }
            append(&p.open, v)
        case: return {}, false
        }
    }
    return p, true
}

load_invites :: proc() -> (Invites, bool) {
    path := invites_path()
    if path == "" { return {}, false }
    data, err := read_config(path)
    if err == .Not_Exist { return parse_invites(INVITES_HEADER) }
    if err != nil { return {}, false }
    return parse_invites(string(data))
}

save_invites :: proc(p: ^Invites) -> bool {
    text := invites_text(p)
    _, ok := parse_invites(text)
    return ok && save_private(invites_path(), transmute([]byte)text)
}

invite_unused :: proc(v: ^Unattended, now: u64) -> bool { return v.used == 0 && now < v.expires }

// Whether this computer may use it, or asks again for the answer.
invite_serves :: proc(v: ^Unattended, key: [32]byte, now: u64) -> bool {
    return invite_unused(v, now) || v.guest == key && now >= v.used && now-v.used < UNATTENDED_RETRY
}

// Every digest is compared, so the time taken says nothing about them.
find_unattended :: proc(p: ^Invites, digest: [32]byte, by_tag := false) -> ^Unattended {
    digest, found := digest, -1
    for &v, i in p.open {
        own := &v.tag if by_tag else &v.proof
        if crypto.compare_constant_time(own[:], digest[:]) == 1 { found = i }
    }
    return &p.open[found] if found >= 0 else nil
}

prune_invites :: proc(p: ^Invites, now: u64) {
    for i := len(p.open)-1; i >= 0; i -= 1 {
        v := &p.open[i]
        if !invite_unused(v, now) && !invite_serves(v, v.guest, now) { ordered_remove(&p.open, i) }
    }
}

// Where the listener can be reached without the coordinator: on this network, or at the address it has.
listen_addresses :: proc(listen: net.Endpoint) -> []net.Endpoint {
    out := make([dynamic]net.Endpoint, context.temp_allocator)
    ep := listen
    if family(ep) == .IP4 && net.is_unspecified(ep.address) {
        ep, _ = tp.address_to_endpoint(tp.address_local(.IP4, ep.port))
    }
    if relay_unicast(ep) { append(&out, ep) }
    return out[:]
}

// Eco Control and the command line make invites with this.
create_unattended :: proc(grant: Invite_Grant, life: u64, addresses: []net.Endpoint, name := "") -> (code: string, error: string) {
    grant, v := grant, Unattended_Code{name = invite_name(machine_name())}
    random_bytes(v.token[:])
    defer crypto.zero_explicit(&v.token, len(v.token))
    voucher := invite_voucher(v.token[:])
    invite := Unattended{proof = invite_proof(v.token[:]), tag = voucher_tag(voucher[:]), name = name}
    if grant.kind == .Workspace { grant.what = fmt.tprintf("%s%s", WORKSPACE_PREFIX, invite_id(&invite)) }
    if life == 0 || life > UNATTENDED_LIFE_MAX { return "", "an invite can wait up to 30 days" }
    if name != "" && !valid_name(name) { return "", "use a short name without spaces" }
    if _, valid := parse_invite_grant(strings.split(invite_grant_text(grant), "\t", context.temp_allocator)); !valid {
        return "", "choose what the invite allows"
    }
    if env("ECO_PEER") != "" { return "", "clear ECO_PEER first" }
    relay, configured := saved_relay()
    if !configured { return "", "check the coordinator settings" }
    if relay.address != "" {
        v.relay, _ = net.parse_endpoint(relay.address)
        _ = decode_key(relay.key, v.relay_key[:])
    }
    for ep in addresses {
        if v.count < len(v.addresses) && relay_unicast(ep) { v.addresses[v.count] = ep; v.count += 1 }
    }
    if v.count == 0 && v.relay.port == 0 { return "", "nobody could reach this computer. Set up a coordinator or a network address" }
    if _, valid := parse_peer(server_identity()); !valid { return "", "allow connections to this computer first" }
    v.host, _ = parse_peer(server_identity())

    path := policy_path()
    lock := config_lock(path)
    if lock < 0 { return "", "Eco is saving other changes. Try again" }
    defer close_fd(&lock)
    policy, loaded := load_policy(path)
    invites, valid := load_invites()
    if !loaded || !valid { return "", "invalid policy.conf or invites.conf" }
    if grant.kind == .Share && find_share(&policy, grant.what) == nil { return "", "share that folder first" }
    if !policy.enabled {
        // Without a policy every paired device has full access. Starting one takes it from them.
        entries, readable := trust_load(fmt.tprintf("%s/clients", eco_home()))
        if !readable || len(entries) > 0 { return "", "open Eco Control once to set the permissions of the paired devices" }
        if !save_policy(path, &policy) { return "", "cannot save the policy" }
    }
    now := unix_now()
    prune_invites(&invites, now)
    if len(invites.open) >= INVITES_MAX { return "", "too many open invites. Withdraw some first" }
    v.expires = now+life
    invite.created, invite.expires, invite.grant = now, v.expires, grant
    append(&invites.open, invite)
    if !save_invites(&invites) { return "", "cannot save the invite" }
    return encode_unattended(&v), ""
}

revoke_unattended :: proc(id: string) -> bool {
    lock := config_lock(policy_path())
    if lock < 0 { return false }
    defer close_fd(&lock)
    invites, ok := load_invites()
    if !ok || len(id) < 12 { return false }
    for &v, i in invites.open {
        if !strings.has_prefix(hex_key(v.proof), id) { continue }
        ordered_remove(&invites.open, i)
        return save_invites(&invites)
    }
    return false
}

invite_name :: proc(name: string) -> string { return name if valid_name(name) && name != "peer" && name != "server" else "" }

invite_life :: proc(value: string) -> (seconds: u64, ok: bool) {
    switch value {
    case "1h": return 3600, true
    case "24h": return 24*3600, true
    case "7d": return 7*24*3600, true
    }
    seconds = decimal_seconds(value) or_return
    return seconds, seconds > 0 && seconds <= UNATTENDED_LIFE_MAX
}

unattended_cli :: proc(args: []string) -> int {
    switch args[0] {
    case "create": return create_cli(args[1:])
    case "join": return unattended_join_cli(args[1:])
    case "list":
        if len(args) != 1 { return error_exit(USAGE) }
        invites, ok := load_invites()
        if !ok { return error_exit("invalid invites.conf") }
        now := unix_now()
        for &v in invites.open {
            if invite_unused(&v, now) { fmt.printfln("%s\t%d\t%s\t%s", invite_id(&v), v.expires-now, v.name, invite_grant_text(v.grant)) }
        }
        return 0
    case "revoke":
        if len(args) != 2 { return error_exit(USAGE) }
        if !revoke_unattended(args[1]) { return error_exit("no such open invite. See eco invite list") }
        return 0
    }
    return error_exit(USAGE)
}

create_cli :: proc(args: []string) -> int {
    grant := Invite_Grant{kind = .Agents, what = AGENT_PROVIDERS, ttl = 7*24*3600}
    life, name, address, chosen := u64(24*3600), "", "", 0
    for i := 0; i < len(args); i += 1 {
        switch args[i] {
        case "--no-usage": grant.no_usage = true; continue
        case "--full": grant.kind, grant.what = .Full, ""; chosen += 1; continue
        case "--workspace":
            grant.kind, grant.what, grant.mask = .Workspace, "", WORKSPACE_RIGHTS
            chosen += 1
            if i+1 < len(args) && !strings.has_prefix(args[i+1], "--") { i += 1; grant.mask = parse_rights(args[i]) }
            continue
        }
        if i+1 >= len(args) { return error_exit(USAGE) }
        value, valid := args[i+1], true
        switch args[i] {
        case "--agents": grant.kind, grant.what = .Agents, value; chosen += 1
        case "--share":
            if i+2 >= len(args) { return error_exit(USAGE) }
            grant.kind, grant.what, grant.mask = .Share, value, parse_rights(args[i+2])
            chosen += 1
            i += 1
        case "--for": grant.ttl, valid = agent_duration(value)
        case "--expires": life, valid = invite_life(value)
        case "--name": name = value
        case "--address": address = value
        case: return error_exit(USAGE)
        }
        if !valid { return error_exit("invalid duration", value) }
        i += 1
    }
    if chosen > 1 || grant.no_usage && grant.kind != .Agents { return error_exit("choose one of --agents, --workspace, --share or --full") }
    addresses := make([dynamic]net.Endpoint, context.temp_allocator)
    if address != "" {
        ep, valid := net.parse_endpoint(address)
        if !valid || !relay_unicast(ep) { return error_exit("expected IPv4:port") }
        append(&addresses, ep)
    }
    listen, unavailable := control_exchange(tray_control_path(eco_home()), "invite\tjoin-info")
    if unavailable == "" { if ep, valid := net.parse_endpoint(listen); valid { append(&addresses, ..listen_addresses(ep)) } }
    else { fmt.eprintln("eco: this computer accepts no connections now. The invite works while Eco runs here") }
    code, error := create_unattended(grant, life, addresses[:], name)
    if error != "" { return error_exit(error) }
    fmt.println(code)
    return 0
}

// The serving end

Expected_Guest :: struct { key: [32]byte, seen: time.Tick }

// Before the owner's policy is asked: a computer with an invite may connect to use it, and for nothing else.
invite_admits :: proc(s: ^Server, peer: [32]byte, claim: []byte) -> (proof: [32]byte, ok: bool) {
    _, _ = runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
    if len(claim) != 1+UNATTENDED_TOKEN || s.policy.required || peer == s.identity.public || peer == {} { return }
    invites := load_invites() or_return
    proof = invite_proof(claim[1:])
    v := find_unattended(&invites, proof)
    return proof, v != nil && invite_serves(v, peer, unix_now())
}

accept_invited :: proc(s: ^Server, n: ^Net, event: tp.Event) {
    proof, ok := invite_admits(s, event.peer, event.data)
    if ok {
        for &slot in s.links {
            if slot != nil { continue }
            slot = new_clone(Link{net = n, id = event.connection, scope = -1, client_key = event.peer, invite = proof,
                                  grant_expiry = unix_now()+UNATTENDED_LINK_SECONDS})
            return
        }
    }
    _ = tp.endpoint_abort(&n.endpoint, event.connection)
}

// What the invite says goes to the device in the policy, and never more. Entry is nil when its trust stays.
apply_invite :: proc(s: ^Server, p: ^Sharing, key: [32]byte, label: string, g: Invite_Grant) -> (entry: Trust_Entry, new: bool, error: string) {
    key := key
    entries, loaded := trust_load(s.clients)
    if !loaded { return {}, false, "that computer cannot read its paired devices" }
    now := unix_now()
    for &old in entries { if old.key == key && trust_active(&old, now) { entry, new = old, false; break } }
    known := entry.key == key
    // A device that was removed or expired starts again. What it had does not come back with the invite.
    if !known || peer_index(p, key) < 0 { set_peer(p, key, false) }
    if !known { entry, new = trust_entry(key[:], label), true }
    peer := &p.peers[peer_index(p, key)]
    expiry := now+g.ttl if g.ttl != 0 else 0
    switch g.kind {
    case .Agents:
        peer.agents = {host = hex_key(key), identity = hex_key(s.identity.public), providers = g.what, expiry = expiry, no_usage = g.no_usage}
    case .Workspace, .Share:
        if g.kind == .Workspace {
            share := new_share(g.what, workspace_path(g.what))
            share.mask, share.workspace = g.mask, true
            append(&p.shares, share)
        }
        if find_share(p, g.what) == nil { return {}, false, "the folder of that invite is not shared any more" }
        if peer.trusted { break }
        rule := Rule{key, g.what, g.mask, expiry}
        if i := rule_index(p, key, g.what); i >= 0 { p.rules[i] = rule } else { append(&p.rules, rule) }
    case .Full:
        if peer.trusted { break }
        // Full access ends with the trust in the device. That would take from one what it already has.
        if known && expiry != 0 { return {}, false, "this computer is already paired there. Its owner can give it access in Eco" }
        set_role(p, key, true)
        if !known { entry.expires_at = expiry }
    }
    return
}

redeem_invite :: proc(s: ^Server, stream: ^Stream, call: ^Server_Call, message: []byte) {
    call.op = Op(message[0])
    link, label := stream.link, string(message[1:])
    if call.op != .Redeem || label != "" && !valid_name(label) { fail_call(stream, call, "this connection is only for an invite"); return }
    lock := config_lock(s.policy_file)
    if lock < 0 { fail_call(stream, call, UNATTENDED_BUSY); return }
    defer close_fd(&lock)
    now, key := unix_now(), link.client_key
    invites, readable := load_invites()
    policy, valid := server_policy(s)
    if !readable || !valid { fail_call(stream, call, "that computer cannot read its permissions"); return }
    v := find_unattended(&invites, link.invite)
    if v == nil || !invite_serves(v, key, now) { fail_call(stream, call, UNATTENDED_GONE); return }
    grant := v.grant
    if v.used != 0 {
        if !trust_permits(s.clients, key[:]) { fail_call(stream, call, UNATTENDED_GONE); return }
    } else {
        old_invites, old_policy := invites_text(&invites), policy_text(&policy)
        if v.name != "" { label = v.name }
        entry, new, error := apply_invite(s, &policy, key, label if label != "" else fmt.tprintf("pc-%s", hex_key(key)[:12]), grant)
        if error != "" { fail_call(stream, call, error); return }
        v.used, v.guest = now, key
        known := false
        for guest in invites.guests { known ||= guest == key }
        if !known {
            if len(invites.guests) >= GUESTS_MAX { forget_guests(s, &invites) }
            append(&invites.guests, key)
        }
        prune_invites(&invites, now)
        // The invite is spent before anything is given, so a failure in between gives nothing twice.
        if !save_invites(&invites) { fail_call(stream, call, "that computer cannot save the invite"); return }
        made := grant.kind == .Workspace && create_workspace(grant.what)
        if made != (grant.kind == .Workspace) || !save_policy(s.policy_file, &policy) || new && !trust_put(s.clients, entry, false) {
            if made { _ = remove_workspace(grant.what) }
            _ = policy.enabled && save_private(s.policy_file, transmute([]byte)old_policy)
            _ = save_private(invites_path(), transmute([]byte)old_invites)
            fail_call(stream, call, "that computer cannot save the pairing")
            return
        }
        s.policy_required = true
        fmt.printfln("eco: paired %s with an invite", trust_label(&entry))
    }
    publish_admissions(s, true)
    reply(stream, .Entry, transmute([]byte)invite_grant_text(grant))
    finish_call(stream, call, 0)
}

// Those that are not paired any more.
forget_guests :: proc(s: ^Server, invites: ^Invites) {
    for i := len(invites.guests)-1; i >= 0; i -= 1 {
        if !trust_permits(s.clients, invites.guests[i][:]) { ordered_remove(&invites.guests, i) }
    }
    if len(invites.guests) >= GUESTS_MAX { ordered_remove(&invites.guests, 0) }
}

ADMISSION_BYTES :: 33
ADMISSIONS_MESSAGE :: 30 // that fit in one message
ADMISSION_REPEAT :: 3*time.Second
ADMISSION_LIFE :: 10*time.Second

// Tells the coordinator which invites are open and which devices came with one. It believes this only of a computer
// that its own trust store names, and forgets it when it is not repeated.
publish_admissions :: proc(s: ^Server, force := false) {
    r := &s.internet
    if !s.relayed || !r.connected || !force && r.scanned != {} && time.tick_since(r.scanned) < time.Second { return }
    _, _ = runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
    r.scanned = time.tick_now()
    invites, ok := load_invites()
    entries, loaded := trust_load(s.clients)
    if !ok || !loaded { return }
    rows := make([dynamic]byte, context.temp_allocator)
    now := unix_now()
    for &v in invites.open { if invite_unused(&v, now) { append(&rows, 0); append(&rows, ..v.tag[:]) } }
    for &guest in invites.guests {
        for &entry in entries { if entry.key == guest && trust_active(&entry, now) { append(&rows, 1); append(&rows, ..guest[:]); break } }
    }
    digest := blake3.hash(rows[:])
    if digest == r.admitted && time.tick_since(r.admitted_at) < ADMISSION_REPEAT { return }
    r.admitted, r.admitted_at = digest, time.tick_now()
    for left := rows[:]; len(left) > 0; {
        n := min(len(left), ADMISSIONS_MESSAGE*ADMISSION_BYTES)
        message: [1+ADMISSIONS_MESSAGE*ADMISSION_BYTES]byte
        message[0] = byte(Hub_Message.Admit)
        copy(message[1:], left[:n])
        _ = tp.message_send(&s.network.endpoint, r.id, 0, message[:1+n])
        left = left[n:]
    }
}

// The coordinator saw a computer with one of the open invites. It may know where this one is.
receive_guest :: proc(s: ^Server, message: []byte) {
    if len(message) != 65 || message[0] != byte(Hub_Message.Guest) { return }
    _, _ = runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
    tag, key: [32]byte
    copy(tag[:], message[1:])
    copy(key[:], message[33:])
    invites, ok := load_invites()
    if !ok || key == {} { return }
    if v := find_unattended(&invites, tag, true); v == nil || !invite_unused(v, unix_now()) { return }
    oldest := &s.expected[0]
    for &guest in s.expected {
        if guest.key == key { oldest = &guest; break }
        if oldest.seen != {} && (guest.seen == {} || time.tick_diff(guest.seen, oldest.seen) > 0) { oldest = &guest }
    }
    oldest^ = {key, time.tick_now()}
}

guest_expected :: proc(s: ^Server, key: [32]byte) -> bool {
    for guest in s.expected { if guest.seen != {} && guest.key == key && time.tick_since(guest.seen) < ADMISSION_LIFE { return true } }
    return false
}

// The coordinator

HUB_ADMISSIONS :: 1024
VOUCHER_PEERS :: 4 // connections that one invite may open at the coordinator

Admission :: struct {
    value, sponsor: [32]byte,
    guest: bool, // value is a device, or else the digest of a voucher
    ends: time.Tick,
}

admission_live :: proc(a: ^Admission) -> bool { return a.ends != {} && time.tick_since(a.ends) < 0 }

hub_admitted :: proc(hub: ^Relay_Hub, value: [32]byte, guest: bool) -> bool {
    value, found := value, 0
    for &a in hub.admissions {
        found |= crypto.compare_constant_time(a.value[:], value[:]) & int(a.guest == guest && admission_live(&a))
    }
    return found == 1
}

claim_tag :: proc(claim: []byte) -> (tag: [32]byte, ok: bool) {
    if len(claim) != 1+32 || claim[0] != CLAIM_VOUCHER { return }
    return voucher_tag(claim[1:]), true
}

hub_admits :: proc(hub: ^Relay_Hub, peer: [32]byte, claim: []byte) -> bool {
    peer := peer
    if trust_permits(hub.clients, peer[:]) || hub_admitted(hub, peer, true) { return true }
    tag, given := claim_tag(claim)
    if !given || !hub_admitted(hub, tag, false) { return false }
    count := 0
    for other in hub.peers { if other.id != 0 && other.tag == tag { count += 1 } }
    return count < VOUCHER_PEERS
}

hub_admit :: proc(hub: ^Relay_Hub, sponsor: ^Hub_Peer, rows: []byte) {
    if len(rows) == 0 || len(rows)%ADMISSION_BYTES != 0 || !trust_permits(hub.clients, sponsor.key[:]) { return }
    for left := rows; len(left) > 0; left = left[ADMISSION_BYTES:] {
        next := Admission{sponsor = sponsor.key, guest = left[0] == 1, ends = time.tick_add(time.tick_now(), ADMISSION_LIFE)}
        copy(next.value[:], left[1:ADMISSION_BYTES])
        place: ^Admission
        for &a in hub.admissions {
            if a.value == next.value && a.sponsor == next.sponsor && a.guest == next.guest { place = &a; break }
            if place == nil && !admission_live(&a) { place = &a }
        }
        if place != nil && left[0] <= 1 { place^ = next }
    }
}

// Tells whose invite it is, until it is used or over.
hub_announce :: proc(hub: ^Relay_Hub, guest: ^Hub_Peer) {
    for &a in hub.admissions {
        if a.guest || a.value != guest.tag || !admission_live(&a) { continue }
        for &host in hub.peers {
            if host.id == 0 || host.key != a.sponsor || host.key == guest.key { continue }
            message: [65]byte
            message[0] = byte(Hub_Message.Guest)
            copy(message[1:], guest.tag[:])
            copy(message[33:], guest.key[:])
            _ = tp.message_send(&hub.net.endpoint, host.id, 0, message[:])
        }
    }
}

// The computer that brings the invite

unattended_input :: proc() -> string {
    buffer := make([]byte, UNATTENDED_MAX, context.temp_allocator)
    used := 0
    for used < len(buffer) {
        n, e := os.read(os.stdin, buffer[used:])
        if n <= 0 || e != nil { break }
        used += n
        if strings.index_byte(string(buffer[:used]), '\n') >= 0 { break }
    }
    return string(buffer[:used])
}

// Whether the invite needs a coordinator other than the one this computer uses. It has one at a time.
unattended_conflict :: proc(v: ^Unattended_Code) -> (conflict, ok: bool) {
    relay := saved_relay() or_return
    if v.relay.port == 0 || relay.address == "" { return false, true }
    key: [32]byte
    ep, _ := net.parse_endpoint(relay.address)
    return !same_endpoint(ep, v.relay) || !decode_key(relay.key, key[:]) || key != v.relay_key, true
}

unattended_join_cli :: proc(args: []string) -> int {
    rest, switching := args, false
    if len(rest) > 0 && rest[len(rest)-1] == "--replace-coordinator" { rest, switching = rest[:len(rest)-1], true }
    if len(rest) > 2 || len(rest) == 2 && !valid_name(rest[1]) { return error_exit(USAGE) }
    // By stdin it stays out of the list of processes.
    text := rest[0] if len(rest) > 0 && rest[0] != "-" else unattended_input()
    v, ok := parse_unattended(text)
    if !ok { return error_exit("that is not a whole Eco invite. Copy it again, from eco-invite-1: to its end") }
    return join_unattended(&v, rest[1] if len(rest) == 2 else "", switching)
}

// The key to pair with: the one this computer already uses with that one, or that of its own listener.
unattended_key :: proc(known: ^Host) -> (path: string, ok: bool) {
    if known != nil && known.key != "" { return known.key, os.exists(known.key) }
    home := eco_home()
    path = fmt.tprintf("%s/server.key", home)
    if os.exists(path) { return path, true }
    path = env("ECO_KEY")
    if path == "" { path = fmt.tprintf("%s/client.key", home) }
    if os.exists(path) { return path, true }
    seed: [32]byte
    defer crypto.zero_explicit(&seed, len(seed))
    random_bytes(seed[:])
    return path, create_seed(path, seed[:])
}

new_host_name :: proc(hosts: []Host, wanted: string, key: [32]byte) -> (name: string, ok: bool) {
    fallback := fmt.tprintf("pc-%s", hex_key(key)[:12])
    name = wanted
    if !valid_name(name) || name == "server" || name == "peer" { name = fallback }
    for h in hosts { if h.name == name { name = fallback; break } }
    for h in hosts { if h.name == name { return "", false } }
    return name, true
}

join_unattended :: proc(v: ^Unattended_Code, wanted: string, switching: bool) -> int {
    if env("ECO_PEER") != "" { return error_exit("clear ECO_PEER before pairing") }
    home, known := eco_home(), servers_path()
    if home == "" { return error_exit("cannot locate the home directory; set ECO_HOME") }
    if conflict, valid := unattended_conflict(v); !valid { return error_exit("check the coordinator settings") }
    else if conflict && !switching {
        return error_exit("this invite uses another coordinator. Repeat with --replace-coordinator to change to it")
    }
    hosts, loaded := load_hosts(fmt.tprintf("%s/hosts.conf", home))
    if !loaded { return error_exit("cannot read hosts.conf") }
    host: ^Host
    for &h in hosts { if client_peer(h.address) == hex_key(v.host) { host = &h; break } }
    if wanted != "" { for &h in hosts { if h.name == wanted && &h != host { return error_exit("choose a new computer name") } } }
    path, usable := unattended_key(host)
    own: tp.Key_Pair
    defer crypto.zero_explicit(&own, size_of(own))
    if usable { own, usable = load_identity(path) }
    if !usable { return error_exit("cannot open the key of this computer", path) }
    if own.public == v.host { return error_exit("this invite is from this computer. Send it to the other one") }

    n := new(Net)
    defer free(n)
    if !net_open(n, {address = net.IP4_Any}, {identity = own}) { return error_exit("cannot open UDP") }
    defer net_close(n)
    fmt.eprintln("Connecting to", v.name if v.name != "" else "the other computer")
    error, grant_row, remote := "", "", net.Endpoint{}
    for attempt in 0..<3 {
        again: bool
        grant_row, remote, again, error = use_unattended(n, v)
        if error == "" || !again || eco_stopping() != 0 || attempt == 2 { break }
        // The listener tells the coordinator of a new invite within a second, and again when it comes back.
        time.sleep(1200*time.Millisecond)
    }
    if eco_stopping() != 0 { return 130 }
    if error != "" {
        if unix_now() >= v.expires { return error_exit("that invite expired. Ask for another one") }
        return error_exit(error)
    }
    f := strings.split(grant_row, "\t", context.temp_allocator)
    grant, understood := parse_invite_grant(f)
    if !understood { return error_exit("that computer runs another version of Eco. Update both") }

    name, address := wanted, net.endpoint_to_string(remote, context.temp_allocator)
    if host != nil { name, address = host.name, host.address }
    else if name == "" {
        unique: bool
        name, unique = new_host_name(hosts[:], v.name, v.host)
        if !unique { return error_exit("choose a new computer name") }
    }
    share := grant.what if grant.kind == .Share || grant.kind == .Workspace else ""
    if host != nil { share = host.share }
    if v.relay.port != 0 {
        saved, _ := saved_relay()
        if saved.address == "" || switching {
            if relay_settings({"set", net.endpoint_to_string(v.relay, context.temp_allocator), hex_key(v.relay_key)}) != 0 { return 125 }
        }
    }
    key := v.host
    if !trust_put(known, trust_entry(key[:], address), true) { return error_exit("cannot store the server in", known) }
    if host_cli({"add", name, address, path, share}) != 0 { return error_exit("cannot save paired computer") }
    fmt.printfln("paired\t%s\t%s", name, hex_key(v.host))
    fmt.println(grant_row)
    return 0
}

// One try. again: nothing definite came, and the same computer may repeat it.
use_unattended :: proc(n: ^Net, v: ^Unattended_Code) -> (row: string, remote: net.Endpoint, again: bool, error: string) {
    e := &n.endpoint
    claim: [1+UNATTENDED_TOKEN]byte
    pass: [1+32]byte
    defer { crypto.zero_explicit(&claim, len(claim)); crypto.zero_explicit(&pass, len(pass)) }
    claim[0], pass[0] = CLAIM_INVITE, CLAIM_VOUCHER
    copy(claim[1:], v.token[:])
    voucher := invite_voucher(v.token[:])
    copy(pass[1:], voucher[:])
    addresses: [UNATTENDED_ADDRESSES]tp.Address
    for ep, i in v.addresses[:v.count] { addresses[i] = tp.address_from_endpoint(ep) }

    direct, introduced, hub: tp.Connection
    link := Link{net = n, scope = -1}
    stream: ^Stream
    defer {
        if stream != nil { free_stream(stream) }
        for id in ([?]tp.Connection{direct, introduced, hub, link.id}) { _ = tp.endpoint_abort(e, id) }
        tp.endpoint_update(e, seconds()) // which says so to the other ends
    }
    if v.count > 0 { direct, _ = tp.endpoint_connect(e, {peer = v.host, claim = claim[:], addresses = addresses[:v.count]}) }
    failure, refused := tp.Disconnect_Reason.None, false
    began := time.tick_now()
    ask: time.Tick
    buffer: [MESSAGE_MAX]byte
    for time.tick_since(began) < 15*time.Second && eco_stopping() == 0 {
        for event in tp.endpoint_update(e, seconds()) {
            #partial switch event.kind {
            case .Connected:
                if link.id != 0 || event.connection != direct && event.connection != introduced { continue }
                link.id = event.connection
                if link.id == direct { direct = 0 } else { introduced = 0 }
                remote = unattended_address(&link, v)
                if remote.port == 0 { return "", {}, false, "cannot keep the address of that computer" }
            case .Disconnected:
                switch event.connection {
                case link.id: return "", {}, true, "the other computer stopped answering. Try the same invite again within a minute"
                case hub:
                    hub, refused = 0, event.reason == .Unauthorized
                    if refused { _ = tp.endpoint_abort(e, introduced); introduced = 0 }
                case direct, introduced:
                    if event.connection == direct { direct = 0 } else { introduced = 0 }
                    if failure == .None || failure_rank(event.reason) > failure_rank(failure) { failure = event.reason }
                }
            case .Opened: _ = tp.stream_reset(e, event.stream)
            }
        }
        if link.id == 0 {
            if failure_rank(failure) == 3 { return "", {}, false, UNATTENDED_GONE if failure == .Unauthorized else connect_failure(failure) }
            if refused && direct == 0 { return "", {}, true, "the coordinator does not know this invite. It was used, expired or was withdrawn, or that computer is off" }
            if v.relay.port != 0 && introduced == 0 && hub == 0 && failure == .None && !refused && (direct == 0 || time.tick_since(began) >= 500*time.Millisecond) {
                hub, _ = tp.endpoint_connect(e, {peer = v.relay_key, claim = pass[:], addresses = {tp.address_from_endpoint(v.relay)}})
                introduced, _ = tp.endpoint_connect(e, {peer = v.host, claim = claim[:], coordinator = hub})
            } else if direct == 0 && introduced == 0 {
                return "", {}, true, "that computer does not answer. It may be off, or on another network without a coordinator"
            }
        } else {
            if stream == nil && time.tick_since(ask) >= 200*time.Millisecond {
                id, err := tp.stream_open(e, link.id)
                if err != nil { return "", {}, true, "that computer does not answer" }
                stream = new_stream(&link, id)
                _ = send_message(stream, u8(Op.Redeem), transmute([]byte)invite_name(machine_name()))
            }
            for stream != nil {
                message := read_message(stream, buffer[:])
                if message == nil { break }
                body := string(message[1:])
                #partial switch Op(message[0]) {
                case .Entry: row = strings.clone(body, context.temp_allocator)
                case .Done: return row, remote, false, ""
                case .Failure:
                    if body != UNATTENDED_BUSY { return "", {}, false, strings.clone(body, context.temp_allocator) }
                    free_stream(stream)
                    stream, ask = nil, time.tick_now()
                }
            }
        }
        _ = eco_wait(n.fd, net_wait(n, 100))
    }
    return "", {}, true, "that computer does not answer"
}

// The address to keep for the other computer, whose key is found by it. One that only answers by way of the
// coordinator gets one of RFC 5737, where nobody is: the coordinator finds it anyway.
UNATTENDED_NOWHERE :: "192.0.2."

unattended_address :: proc(link: ^Link, v: ^Unattended_Code) -> net.Endpoint {
    candidates := make([dynamic]net.Endpoint, context.temp_allocator)
    if !link_relayed(link) { append(&candidates, link_remote(link)) }
    append(&candidates, ..v.addresses[:v.count])
    for i := 0; i+2 < len(v.host); i += 3 {
        append(&candidates, net.Endpoint{net.IP4_Address{192, 0, 2, v.host[i]}, 1024+int(get_u16(v.host[i+1:]))%64512})
    }
    for ep in candidates {
        pin := client_peer(net.endpoint_to_string(ep, context.temp_allocator))
        if ep.port != 0 && (pin == "" || pin == hex_key(v.host)) { return ep }
    }
    return {}
}
