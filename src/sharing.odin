package eco

import "base:runtime"
import "core:c"
import "core:encoding/hex"
import "core:fmt"
import "core:strings"
import "core:os"
import "core:sys/posix"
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
    left: time.Tick, // since when a screen shown once is not being watched
    agent_once: Agent_Once,
}

binding_name :: proc(b: ^Binding) -> string { return string(b.name[:b.length]) }

grant_fingerprint :: proc(p: ^Sharing, g: Grant) -> [32]byte {
    return scope_key(fmt.tprintf("%t\t%s\t%d", p.enabled, g.scope, g.mask))
}

// What the policy gives, and what the owner allowed once.
binding_grant :: proc(p: ^Sharing, b: ^Binding) -> Grant {
    g := share_grant(p, b.key, binding_name(b))
    if b.once == 0 { return g }
    if !p.enabled || peer_index(p, b.key) < 0 { return {} }
    if b.length == 0 { return Grant{scope = ".", mask = g.mask | b.once} }
    share := find_share(p, binding_name(b))
    return Grant{scope = share.path, mask = share.mask} if share != nil && g.mask == 0 else g
}

binding_valid :: proc(b: ^Binding, force := false) -> bool {
    if b.policy == "" { return true }
    if !force && b.checked != {} && time.tick_since(b.checked) < 200*time.Millisecond { return true }
    _ , _ = runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
    p, ok := load_policy(b.policy)
    if !ok || !trust_permits(b.clients, b.key[:]) { return false }
    if grant_fingerprint(&p, binding_grant(&p, b)) != b.fingerprint { return false }
    b.checked = time.tick_now()
    return true
}

// Gives a link without a folder what the policy says now, without ending it. What it may no longer do ends:
// screen calls by themselves, the rest here.
rebind_link :: proc(s: ^Server, p: ^Sharing, link: ^Link) {
    g := binding_grant(p, &link.binding)
    lost := link.rights &~ g.mask
    link.rights, link.binding.fingerprint = g.mask, grant_fingerprint(p, g)
    if g.mask == 0 { close_fd(&link.scope) }
    else if link.scope < 0 { link.scope = open_scope(s.root, g) }
    if lost &~ SCREEN_ALL == 0 { return }
    for stream in link.streams {
        call := cast(^Server_Call)stream.application if stream != nil else nil
        if call == nil || call.done || call.agent != {} || desktop_op(call.op) ||
           call.op == .Request_Share || call.op == .Request_Agents { continue }
        fail_call(stream, call, "access changed, reconnect")
    }
}

rebind_peer :: proc(s: ^Server, p: ^Sharing, key: [32]byte) {
    for link in s.links {
        if link == nil || link.closing || link.client_key != key || link.binding.length != 0 || link.invite != {} { continue }
        if s.policy.required { link.closing = true; continue } // its rights are those of a signed grant
        rebind_link(s, p, link)
    }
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
    g := share_grant(&p, b.key, binding_name(b))
    b.fingerprint = grant_fingerprint(&p, g)
    if b.length != 0 {
        if g.mask == 0 {
            i := peer_index(&p, b.key)
            if discovery && s.controlled && i >= 0 && !p.peers[i].full {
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
            if discovery && s.controlled && i >= 0 && !p.peers[i].full {
                return Grant{scope = "."}, -1
            }
            return {}, -1
        }
        g = signed
        if g.scope == "." && g.mask == CAP_ALL { g.mask |= SCREEN_ALL }
    }
    // A guest without a selection has a discovery-only link and no filesystem handle.
    if g.mask == 0 { return Grant{scope = "." if discovery else ""}, -1 }
    return g, open_scope(s.root, g)
}

// Compare whole components against the open directory. Never open a client-supplied
// absolute name. The suffix still goes through the ordinary no-follow descriptor walk.
relative_under :: proc(root, path: string) -> string {
    if root == "" || len(path) < len(root) { return "" }
    prefix := path[:len(root)]
    when ODIN_OS == .Windows {
        if !strings.equal_fold(root, prefix) { return "" }
    } else {
        if root != prefix { return "" }
    }
    if len(path) == len(root) { return "." }
    rest := path[len(root):]
    if os.is_path_separator(root[len(root)-1]) { return rest }
    if !os.is_path_separator(rest[0]) { return "" }
    return rest[1:]
}

// Expand only a link directly under / (e.g. /tmp -> private/tmp on macOS).
// Never resolve the requested suffix, even if a link there points into another grant.
system_alias :: proc(path: string) -> string {
    when ODIN_OS == .Windows {
        return ""
    } else {
        if len(path) < 2 || path[0] != '/' { return "" }
        slash := strings.index_byte(path[1:], '/')
        end := len(path) if slash < 0 else slash+1
        // Bound the probe independently of the size of any regular file at this name.
        name := strings.clone_to_cstring(path[:end], context.temp_allocator)
        buf: [MESSAGE_MAX]byte = ---
        n := posix.readlink(name, raw_data(buf[:]), len(buf))
        if n <= 0 || n >= len(buf) { return "" }
        target := string(buf[:n])
        if has_parent_component(target) { return "" }
        // Both absolute and relative targets start at the filesystem root.
        expanded, _ := os.clean_path(fmt.tprintf("/%s%s", target, path[end:]), context.temp_allocator)
        return expanded
    }
}

scope_relative :: proc(fd: c.int, path, alias: string) -> string {
    if fd < 0 || path == "" { return "" }
    name: [MESSAGE_MAX]byte = ---
    n := eco_root_path(fd, raw_data(name[:]), c.int(len(name)))
    if n <= 0 { return "" }
    root := string(name[:n])
    // In particular, when sharing /, even a top-level link is inside the share.
    if relative := relative_under(root, path); relative != "" { return relative }
    return relative_under(root, alias)
}

OUTSIDE_SCOPE :: "path escapes the server root or granted directory."

file_hint :: proc(reason, aliases, example: string) -> string {
    if example == "" { return fmt.tprintf("%s Use a relative path, e.g. eco stat file.txt.", reason) }
    return fmt.tprintf("%s Authorized shares: %s. Use a relative path, e.g. eco --share %s stat file.txt.", reason, aliases, example)
}

file_error :: proc(link: ^Link, call: ^Server_Call, status: c.int, fallback: string) -> string {
    if status != PATH_OUTSIDE_ROOT && status != PATH_LINK_BLOCKED { return fallback }
    reason := "path uses a symlink or reparse point." if status == PATH_LINK_BLOCKED else OUTSIDE_SCOPE
    b := call.file_binding if call.file_binding != nil else &link.binding
    name := binding_name(b) if b.length != 0 && (call.file_binding != nil || link.rights != 0) else ""
    return file_hint(reason, name, name)
}

file_parent :: proc(server: ^Server, link: ^Link, call: ^Server_Call, body: []byte) -> string {
    need := CAP_WRITE if call.op == .Write else CAP_READ
    denied := "writes are disabled" if call.op == .Write else "reads are disabled"
    path := string(body)
    call.absolute = os.is_absolute_path(path)
    if !call.absolute {
        if link.rights & need == 0 { return denied }
        call.parent = parent_for(link.scope, body, &call.leaf)
        return ""
    }

    clean := ""
    if !has_parent_component(path) && strings.index_byte(path, 0) < 0 {
        clean, _ = os.clean_path(path, context.temp_allocator)
    }
    alias := system_alias(clean)
    if link.rights & (CAP_READ | CAP_WRITE) != 0 {
        if relative := scope_relative(link.scope, clean, alias); relative != "" {
            if link.rights & need == 0 { return denied }
            call.parent = parent_for(link.scope, transmute([]byte)relative, &call.leaf)
            return ""
        }
    }
    // Explicit selections, temporary grants and signed capabilities never change scope.
    if link.binding.length != 0 || link.binding.once != 0 || server.policy.required {
        return file_error(link, call, PATH_OUTSIDE_ROOT, "")
    }
    p, ok := server_policy(server)
    if !ok { return "policy unavailable" }
    aliases := make([dynamic]string, context.temp_allocator)
    selected := c.int(-1)
    defer close_fd(&selected)
    suffix, name := "", ""
    grant: Grant
    matched := false
    for share in p.shares {
        g := share_grant(&p, link.client_key, share.name)
        if g.mask == 0 { continue }
        append(&aliases, share.name)
        if clean == "" { continue }
        fd := eco_root(strings.clone_to_cstring(g.scope, context.temp_allocator))
        relative := scope_relative(fd, clean, alias)
        if relative != "" {
            matched = true
            if g.mask & need != 0 && (selected < 0 || len(relative) < len(suffix)) {
                close_fd(&selected)
                selected, suffix, name, grant = fd, relative, share.name, g
                continue
            }
        }
        close_fd(&fd)
    }
    if selected < 0 {
        if matched { return denied }
        if len(aliases) == 0 { return file_hint(OUTSIDE_SCOPE, "", "") }
        names := strings.join(aliases[:], ", ", context.temp_allocator)
        if len(names) > MESSAGE_MAX-256 { names = fmt.tprintf("%s (see eco shares for all)", aliases[0]) }
        return file_hint(OUTSIDE_SCOPE, names, aliases[0])
    }
    // Keep the connection discovery-only. Recheck the specific grant during transfers
    // and immediately before publishing a write, just as for a named connection.
    b := new(Binding)
    b.policy, b.clients, b.key = server.policy_file, server.clients, link.client_key
    b.length = copy(b.name[:], name)
    b.fingerprint = grant_fingerprint(&p, grant)
    b.checked = time.tick_now()
    call.file_binding = b
    call.parent = parent_for(selected, transmute([]byte)suffix, &call.leaf)
    return ""
}

list_shares :: proc(server: ^Server, stream: ^Stream, call: ^Server_Call, body: []byte) {
    everything := string(body) == PERMISSIONS
    if len(body) != 0 && !everything { fail_call(stream, call, "invalid shares request"); return }
    p, ok := server_policy(server)
    if !ok { fail_call(stream, call, "policy unavailable"); return }
    if !server.policy.required {
        if everything {
            // What the owner allows this device, for its own screens. Every use is still checked.
            link := stream.link
            g := binding_grant(&p, &link.binding) if link.binding.length == 0 else share_grant(&p, link.client_key, "")
            name := ""
            switch {
            case g.mask & CAP_ALL == CAP_ALL: name = REQUEST_PC
            case g.mask & CAP_CONTROL != 0: name = REQUEST_CONTROL
            case g.mask & CAP_VIEW != 0: name = REQUEST_WATCH
            }
            if name != "" { reply(stream, .Entry, transmute([]byte)fmt.tprintf("%s\t%s", name, rights_text(g.mask))) }
            if agents, _, allowed := active_agents(server, link, &p); allowed {
                reply(stream, .Entry, transmute([]byte)fmt.tprintf("%s\t%s\t%s", PERMISSION_AGENTS, agents.providers, agents.share))
            }
        }
        for s in p.shares {
            g := share_grant(&p, stream.link.client_key, s.name)
            if g.mask == 0 { continue }
            reply(stream, .Entry, transmute([]byte)fmt.tprintf("%s\t%s", s.name, rights_text(g.mask)))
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

REQUEST_PC :: "--pc"
REQUEST_WATCH :: "--watch"
REQUEST_CONTROL :: "--control"
// Rows of "eco permissions" besides folders. Folder names cannot start with "--".
PERMISSIONS :: "permissions"
PERMISSION_AGENTS :: "--agents"

valid_request :: proc(name: string) -> bool {
    return valid_name(name) || name == REQUEST_PC || name == REQUEST_WATCH || name == REQUEST_CONTROL
}

request_target :: proc(p: ^Sharing, name: string) -> ^Share {
    mask: u8
    switch name {
    case REQUEST_PC: mask = SHARE_ALL
    case REQUEST_WATCH: mask = CAP_VIEW
    case REQUEST_CONTROL: mask = SCREEN_ALL
    case: return find_share(p, name)
    }
    return new_clone(Share{name = name, path = ".", mask = mask}, context.temp_allocator)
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
    if !folder && (s.access != .Run || name != REQUEST_PC && s.desktop_socket == nil) {
        fail_call(stream,call,"this server does not offer the requested access")
        return
    }
    if folder && link.rights != 0 || !folder && request_target(nil, name).mask &~ link.rights == 0 {
        finish_call(stream,call,0)
        return
    }
    if !s.controlled || s.policy.required {
        fail_call(stream,call,"the owner has not enabled access requests")
        return
    }
    p, ok := server_policy(s)
    i := peer_index(&p,key)
    if !ok || !p.enabled || i < 0 || p.peers[i].full {
        fail_call(stream,call,"only paired guests can request access")
        return
    }
    queue_access(s, stream, call, name)
}

// The last request of a device is the one that counts.
queue_access :: proc(s: ^Server, stream: ^Stream, call: ^Server_Call, name: string) {
    for {
        old_stream, old := pending_access(s, stream.link.client_key)
        if old == nil { break }
        fail_call(old_stream, old, "replaced by a newer request from this device")
    }
    call.request.length = copy(call.request.name[:],name)
    random_bytes(call.request.nonce[:])
    call.deadline = time.tick_add(time.tick_now(),5*time.Minute)
}

// Bind the owner's decision to the exact folder and rights displayed by the local controller.
share_ticket :: proc(q: ^Share_Request, share: ^Share) -> string {
    if share == nil { return hex_key(q.nonce)[:32] }
    return hex_key(scope_key(fmt.tprintf("%s\t%s\t%s\t%d", hex_key(q.nonce),
                                        share.name, share.path, share.mask)))[:32]
}

Share_Decision :: enum {Deny, Once, Always}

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
    if !p.enabled || i < 0 || p.peers[i].full || share == nil ||
       !binding_valid(&link.binding,true) || time.tick_since(call.deadline) >= 0 { return "error\taccess changed\n" }
    folder := valid_name(name)
    scope := c.int(-1)
    if folder {
        scope = eco_root(strings.clone_to_cstring(share.path,context.temp_allocator))
        if scope < 0 { return "error\tcannot open scope\n" }
    }
    if decision == .Always {
        switch name {
        case REQUEST_PC: p.peers[i].full = true
        case REQUEST_WATCH: p.peers[i].screen = max(p.peers[i].screen, Screen.Watch)
        case REQUEST_CONTROL: p.peers[i].screen = .Control
        case:
            rule := Rule{key,name,share.mask}
            if j := rule_index(&p,key,name); j >= 0 { p.rules[j] = rule }
            else { append(&p.rules,rule) }
        }
        if !save_policy(s.policy_file,&p) {
            close_fd(&scope)
            return "error\tcannot save grant\n"
        }
    }
    link.binding.once = share.mask if decision == .Once else 0
    link.binding.left = {}
    if folder {
        close_fd(&link.scope)
        link.scope, link.rights, link.confined = scope, share.mask, true
        link.scope_key = scope_key(fmt.tprintf("share\x00%s\x00%s",name,share.path))
        link.binding.fingerprint = grant_fingerprint(&p,binding_grant(&p,&link.binding))
    } else {
        rebind_peer(s, &p, key)
    }
    finish_call(stream,call,0)
    return "ok\n"
}

// The owner's choice for a device, on the sessions it has now too. Those allowed once stay so.
screen_action :: proc(s: ^Server, key: [32]byte, screen: Screen) -> string {
    lock := config_lock(s.policy_file)
    if lock < 0 { return "error\tpolicy busy\n" }
    defer close_fd(&lock)
    p, ok := server_policy(s)
    i := peer_index(&p, key)
    if !ok || !p.enabled || i < 0 { return "error\tunknown device\n" }
    masks := screen_masks
    once := false
    for link in s.links {
        if link == nil || link.closing || link.client_key != key || link.binding.once & CAP_VIEW == 0 { continue }
        once = true
        if screen == .Control { link.binding.once |= SCREEN_ALL } else { link.binding.once = masks[screen] }
    }
    // Nothing is saved for a device that only got more once.
    if !once || screen < p.peers[i].screen || p.peers[i].full {
        set_screen(&p.peers[i], screen)
        if !save_policy(s.policy_file, &p) { return "error\tcannot save the policy\n" }
    }
    rebind_peer(s, &p, key)
    return "ok\n"
}

// How long after the last frame of a screen allowed once the device may show it again, as its viewer can fail or
// start over.
ONCE_RETRY :: 5*time.Second

end_screen_once :: proc(s: ^Server, link: ^Link) {
    b := &link.binding
    if b.left == {} || s.desktop_stream != nil && s.desktop_stream.link == link || time.tick_since(b.left) < ONCE_RETRY { return }
    p, ok := server_policy(s)
    if !ok { link.closing = true; return }
    b.once, b.left = 0, {}
    rebind_link(s, &p, link)
}
