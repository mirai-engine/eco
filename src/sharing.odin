package eco

import "base:runtime"
import "core:c"
import "core:encoding/hex"
import "core:fmt"
import "core:strings"
import "core:time"

// Signed grants start with version 1. Zero introduces a share inside the encrypted IK payload.
client_grant :: proc() -> ([]byte, bool) {
    share, encoded := env("ECO_SHARE"), env("ECO_CAPABILITY")
    if share != "" {
        if !valid_name(share) || encoded != "" { return nil, false }
        return transmute([]byte)fmt.tprintf("\x00%s", share), true
    }
    if encoded == "" { return nil, true }
    if len(encoded) > CAP_MAX*2 { return nil, false }
    token, err := hex.decode(transmute([]byte)encoded, context.temp_allocator)
    return token, err == nil && len(token) > 0 && token[0] == 1
}

CLAIM_DISCOVERY :: u8(0)
CLAIM_STRICT :: u8(1)

connection_claim :: proc(kind: u8, token: []byte) -> []byte {
    claim := make([]byte, 1+len(token))
    claim[0] = kind
    copy(claim[1:], token)
    return claim
}

Binding :: struct {
    policy, clients: string,
    key, fingerprint: [32]byte,
    name: [NAME_MAX]byte,
    length: int,
    checked: time.Tick,
    once: u8, // Rights on this verified link only.
    agent_once: Agent_Once,
}

binding_name :: proc(b: ^Binding) -> string { return string(b.name[:b.length]) }

grant_fingerprint :: proc(p: ^Sharing, g: Grant) -> [32]byte {
    return scope_key(fmt.tprintf("%t\t%s\t%d\t%d", p.enabled, g.scope, g.mask, g.expiry))
}

binding_valid :: proc(b: ^Binding, force := false) -> bool {
    if b.policy == "" { return true }
    if !force && b.checked != {} && time.tick_since(b.checked) < 200*time.Millisecond { return true }
    _ , _ = runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
    p, ok := load_policy(b.policy)
    if !ok || !trust_permits(b.clients, b.key[:]) { return false }
    g := share_grant(&p, b.key, binding_name(b), unix_now())
    if b.once != 0 {
        i := peer_index(&p, b.key)
        if !p.enabled || i < 0 || p.peers[i].trusted { return false }
        if b.length != 0 {
            share := find_share(&p, binding_name(b))
            if share == nil || g.mask != 0 { return false }
            g = Grant{scope = share.path, mask = share.mask &~ CAP_VIEW}
        } else {
            g = Grant{scope = ".", mask = b.once}
        }
    }
    if grant_fingerprint(&p, g) != b.fingerprint { return false }
    b.checked = time.tick_now()
    return true
}

server_policy :: proc(s: ^Server) -> (Sharing, bool) {
    p, ok := load_policy(s.policy_file)
    if p.enabled || !ok { s.policy_required = true }
    return p, ok && (p.enabled || !s.policy_required)
}

authorize :: proc(s: ^Server, peer: [32]byte, claim: []byte, b: ^Binding) -> (Grant, c.int) {
    b^ = Binding{policy = s.policy_file, clients = s.clients, key = peer}
    if len(claim) == 0 || claim[0] > 1 { return {}, -1 }
    token, discovery := claim[1:], claim[0] == CLAIM_DISCOVERY
    if !trust_permits(s.clients, b.key[:]) { return {}, -1 }
    p, ok := server_policy(s)
    if !ok { return {}, -1 }
    if len(token) > 0 && token[0] == 0 {
        if s.policy.required || !valid_name(string(token[1:])) { return {}, -1 }
        b.length = copy(b.name[:], token[1:])
    }
    g := share_grant(&p, b.key, binding_name(b), unix_now())
    b.fingerprint = grant_fingerprint(&p, g)
    if b.length != 0 {
        if g.mask == 0 {
            i := peer_index(&p, b.key)
            if discovery && s.controlled && i >= 0 && !p.peers[i].trusted {
                return Grant{scope = "."}, -1
            }
            return {}, -1
        }
        return g, eco_root(strings.clone_to_cstring(g.scope, context.temp_allocator))
    }
    signed, valid := verify_capability(&s.policy, peer, token)
    if !valid { return {}, -1 }
    if s.policy.required {
        if g.mask != SHARE_ALL {
            i := peer_index(&p, b.key)
            if discovery && s.controlled && i >= 0 && !p.peers[i].trusted {
                return Grant{scope = "."}, -1
            }
            return {}, -1
        }
        g = signed
        if g.scope == "." && g.mask == CAP_ALL { g.mask |= CAP_VIEW }
    }
    // A guest without a selection has a discovery-only link and no filesystem handle.
    if g.mask == 0 { return Grant{scope = "." if discovery else ""}, -1 }
    return g, open_scope(s.root, g)
}

list_shares :: proc(server: ^Server, stream: ^Stream, call: ^Server_Call, body: []byte) {
    everything := string(body) == PERMISSIONS
    if len(body) != 0 && !everything { fail_call(stream, call, "invalid shares request"); return }
    p, ok := server_policy(server)
    if !ok { fail_call(stream, call, "policy unavailable"); return }
    if !server.policy.required {
        now := unix_now()
        if everything {
            // What the owner allows this device, for its own screens. Every use is still checked.
            link := stream.link
            g := share_grant(&p, link.client_key, "", now)
            if link.binding.length == 0 && link.binding.once != 0 { g.mask = link.binding.once }
            name := REQUEST_PC if g.mask & (CAP_ALL|CAP_VIEW) == CAP_ALL|CAP_VIEW else (REQUEST_VIEW if g.mask & CAP_VIEW != 0 else "")
            if name != "" { reply(stream, .Entry, transmute([]byte)fmt.tprintf("%s\t%s\t0", name, rights_text(g.mask))) }
            if agents, _, allowed := active_agents(server, link, &p); allowed {
                ttl := agents.expiry-now if agents.expiry != 0 else 0
                reply(stream, .Entry, transmute([]byte)fmt.tprintf("%s\t%s\t%d\t%s", PERMISSION_AGENTS, agents.providers, ttl, agents.share))
            }
            reply(stream, .Entry, transmute([]byte)fmt.tprintf("%s\t%v\t0", PERMISSION_LIMIT, server.access))
        }
        for s in p.shares {
            g := share_grant(&p, stream.link.client_key, s.name, now)
            if g.mask == 0 { continue }
            ttl := g.expiry-now if g.expiry != 0 else 0
            row := fmt.tprintf("%s\t%s\t%d", s.name, rights_text(g.mask), ttl)
            reply(stream, .Entry, transmute([]byte)row)
        }
    }
    finish_call(stream, call, 0)
}

// The stream owns the request. Cancellation and disconnect dispose it with the call.
Share_Request :: struct {
    name: [NAME_MAX]byte,
    length: int,
    nonce: [32]byte,
    return_host: [NAME_MAX]byte,
    return_len: int,
    previous: [32]byte,
}

pending_access :: proc(s: ^Server, peer: [32]byte = {}) -> (^Stream, ^Server_Call) {
    oldest: ^Server_Call
    owner: ^Stream
    for link in s.links {
        if link == nil || link.closing || peer != {} && link.client_key != peer { continue }
        for stream in link.streams {
            if stream == nil { continue }
            call := cast(^Server_Call)stream.application
            if call == nil || (call.op != .Request_Share && call.op != .Request_Agents) ||
               call.done || call.request.length == 0 ||
               time.tick_since(call.deadline) >= 0 { continue }
            if oldest == nil || time.tick_diff(call.deadline, oldest.deadline) > 0 {
                oldest, owner = call, stream
            }
        }
    }
    return owner, oldest
}

// Tells the requesting computer to wait for the owner's server to restart.
RAISING :: "Allowed. That computer is applying the change.\n"
REQUEST_PC :: "--pc"
REQUEST_VIEW :: "--view"
// Rows of "eco permissions" besides folders. Folder names cannot start with "--".
PERMISSIONS :: "permissions"
PERMISSION_AGENTS :: "--agents"
PERMISSION_LIMIT :: "--limit"

valid_request :: proc(name: string) -> bool {
    return valid_name(name) || name == REQUEST_PC || name == REQUEST_VIEW
}

request_target :: proc(p: ^Sharing, name: string) -> ^Share {
    switch name {
    case REQUEST_PC: return new_clone(Share{name = name, path = ".", mask = SHARE_ALL}, context.temp_allocator)
    case REQUEST_VIEW: return new_clone(Share{name = name, path = ".", mask = CAP_VIEW}, context.temp_allocator)
    }
    return find_share(p,name)
}

request_share :: proc(s: ^Server, stream: ^Stream, call: ^Server_Call, name: string) {
    link := stream.link
    key := link.client_key
    folder := valid_name(name)
    if !valid_request(name) ||
       binding_name(&link.binding) != (name if folder else "") {
        fail_call(stream, call, "request access on the matching connection")
        return
    }
    // With a lower access mode the owner still sees the request. Granting it needs a
    // restart in Run mode, so only the saved permission can be approved.
    limited := !folder && s.access != .Run
    if limited && !s.controlled || !folder && !limited && name == REQUEST_VIEW && s.desktop_socket == nil {
        fail_call(stream,call,"this server does not offer the requested access")
        return
    }
    if limited && (full_pc(link) || name == REQUEST_VIEW && link.rights & CAP_VIEW != 0) {
        fail_call(stream,call,"allowed, but that computer limits all devices. Raise its limit in Eco Control")
        return
    }
    if folder && link.rights != 0 || name == REQUEST_PC && full_pc(link) ||
       name == REQUEST_VIEW && link.rights & CAP_VIEW != 0 {
        finish_call(stream,call,0)
        return
    }
    if !s.controlled || s.policy.required {
        fail_call(stream,call,"the owner has not enabled access requests")
        return
    }
    if _, pending := pending_access(s,key); pending != nil {
        fail_call(stream,call,"a request from this identity is already pending")
        return
    }
    p, ok := server_policy(s)
    i := peer_index(&p,key)
    if !ok || !p.enabled || i < 0 || p.peers[i].trusted {
        fail_call(stream,call,"only paired guests can request access")
        return
    }
    queue_access(call, name)
}

queue_access :: proc(call: ^Server_Call, name: string) {
    call.request.length = copy(call.request.name[:],name)
    random_bytes(call.request.nonce[:])
    call.deadline = time.tick_add(time.tick_now(),5*time.Minute)
}

// Bind the owner's decision to the exact folder and preset displayed by the local controller.
share_ticket :: proc(q: ^Share_Request, share: ^Share) -> string {
    if share == nil { return hex_key(q.nonce)[:32] }
    return hex_key(scope_key(fmt.tprintf("%s\t%s\t%s\t%d\t%d", hex_key(q.nonce),
                                        share.name, share.path, share.mask, share.ttl)))[:32]
}

Share_Decision :: enum {Deny, Preset, Once, Always}

share_decision :: proc(s: ^Server, ticket: string, decision: Share_Decision) -> string {
    stream, call := pending_access(s)
    if call == nil || call.op != .Request_Share { return "error\tno pending share request\n" }
    lock := config_lock(s.policy_file)
    if lock < 0 { return "error\tpolicy busy\n" }
    defer close_fd(&lock)
    p, ok := server_policy(s)
    key := stream.link.client_key
    q := &call.request
    name := string(q.name[:q.length])
    share := request_target(&p, name)
    if !ok || ticket != share_ticket(q, share) { return "error\trequest changed\n" }
    if decision == .Deny {
        fail_call(stream, call, "share request declined")
        return "ok\n"
    }
    i := peer_index(&p,key)
    link := stream.link
    if !p.enabled || i < 0 || p.peers[i].trusted || share == nil ||
       !binding_valid(&link.binding,true) || time.tick_since(call.deadline) >= 0 ||
       !valid_name(name) && decision == .Preset { return "error\taccess changed\n" }
    limited := !valid_name(name) && s.access != .Run
    if limited && decision == .Once { return "error\traise this computer's limit before allowing once\n" }
    grant := Grant{scope = share.path, mask = share.mask}
    scope := c.int(-1)
    if valid_name(name) {
        grant.mask &~= CAP_VIEW
        if grant.mask == 0 { return "error\tinvalid folder rights\n" }
        scope = eco_root(strings.clone_to_cstring(share.path,context.temp_allocator))
    } else {
        scope = open_scope(s.root,grant)
    }
    if scope < 0 { return "error\tcannot open scope\n" }
    if decision == .Once {
        link.binding.once = grant.mask
    } else {
        switch name {
        case REQUEST_PC: set_role(&p,key,true)
        case REQUEST_VIEW: p.peers[i].view_only = true
        case:
            if decision == .Preset && share.ttl != 0 { grant.expiry = unix_now()+share.ttl }
            rule := Rule{key,name,grant.mask,grant.expiry}
            if j := rule_index(&p,key,name); j >= 0 { p.rules[j] = rule }
            else { append(&p.rules,rule) }
        }
        if !save_policy(s.policy_file,&p) {
            close_fd(&scope)
            return "error\tcannot save grant\n"
        }
        link.binding.once = 0
    }
    close_fd(&link.scope)
    link.scope, link.rights, link.grant_expiry = scope,grant.mask,grant.expiry
    link.confined = valid_name(name)
    if link.confined { link.scope_key = scope_key(fmt.tprintf("share\x00%s\x00%s",name,grant.scope)) }
    link.binding.fingerprint = grant_fingerprint(&p,grant)
    if limited { reply(stream,.Stdout,transmute([]byte)string(RAISING)) }
    finish_call(stream,call,0)
    return "ok\n"
}
