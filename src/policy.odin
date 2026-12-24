package eco

import "core:c"
import "core:encoding/hex"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"

NAME_MAX :: 64
CAP_VIEW :: u8(16)
CAP_GPU :: u8(32)
CAP_NET :: u8(64) // opens the sandbox of a folder to outbound connections
// Full access. It runs without a sandbox, so CAP_NET has nothing to open there and stays a choice of each folder.
SHARE_ALL :: CAP_ALL | CAP_VIEW | CAP_GPU
RIGHTS :: "rwxtvgn"
FOLDER_RIGHTS :: "invalid folder rights, use rwxtgn"
POLICY_HEADER :: "eco-policy-v1\n"

// Eco makes the directory of a workspace and deletes it with the share. The policy names no path for it.
Share :: struct {name, path: string, mask: u8, ttl: u64, workspace: bool}
PRESET_TTLS :: [?]u64{3600, 21600, 86400, 0}

new_share :: proc(name, path: string) -> Share { return {name, path, CAP_READ, PRESET_TTLS[0], false} }

// The most that anybody gets on this folder. A tunnel leaves the sandbox, so a workspace never has one.
share_rights :: proc(share: ^Share) -> u8 {
    return (SHARE_ALL|CAP_NET) &~ (CAP_VIEW|CAP_TUNNEL if share.workspace else CAP_VIEW)
}

set_preset :: proc(share: ^Share, rights, seconds: string) -> bool {
    mask := parse_rights(rights)
    ttl, ok := decimal_seconds(seconds)
    if mask == 0 || mask &~ share_rights(share) != 0 || !ok { return false }
    for duration in PRESET_TTLS {
        if duration == ttl {
            share.mask, share.ttl = mask, ttl
            return true
        }
    }
    return false
}
Peer :: struct {key: [32]byte, trusted, view_only: bool, agents: Agent_Grant}
Rule :: struct {key: [32]byte, name: string, mask: u8, expiry: u64}
Sharing :: struct {
    enabled: bool,
    shares: [dynamic]Share,
    peers: [dynamic]Peer,
    rules: [dynamic]Rule,
}

valid_name :: proc(s: string) -> bool {
    if len(s) == 0 || len(s) > NAME_MAX || s == "." || strings.has_prefix(s, "--") || strings.contains(s, "..") { return false }
    for b in transmute([]byte)s {
        switch b {
        case 'a'..='z', 'A'..='Z', '0'..='9', '.', '_', '-':
        case: return false
        }
    }
    return true
}

valid_field :: proc(s: string) -> bool {
    if len(s) > 4096 { return false }
    for b in transmute([]byte)s { if b < 32 || b == 127 { return false } }
    return true
}

parse_rights :: proc(s: string) -> (mask: u8) {
    for b in transmute([]byte)s {
        i := strings.index_byte(RIGHTS, b)
        if i < 0 || mask & (1<<uint(i)) != 0 { return 0 }
        mask |= 1<<uint(i)
    }
    return
}

rights_text :: proc(mask: u8) -> string {
    buf := make([]byte, len(RIGHTS), context.temp_allocator)
    n := 0
    for b, i in transmute([]byte)string(RIGHTS) {
        if mask & (1<<uint(i)) != 0 { buf[n] = b; n += 1 }
    }
    return string(buf[:n])
}

hex_key :: proc(key: [32]byte) -> string {
    key := key
    return string(hex.encode(key[:], context.temp_allocator))
}

parse_peer :: proc(s: string) -> (key: [32]byte, ok: bool) {
    ok = len(s) == 64 && decode_key(s, key[:]) && key != {}
    return
}

policy_path :: proc() -> string {
    if path := os.get_env("ECO_POLICY", context.temp_allocator); path != "" { return path }
    home := eco_home()
    return fmt.tprintf("%s/policy.conf", home) if home != "" else ""
}

config_lock :: proc(path: string) -> c.int {
    return eco_lock_local(strings.clone_to_cstring(fmt.tprintf("%s.lock", path), context.temp_allocator))
}

find_share :: proc(p: ^Sharing, name: string) -> ^Share {
    for &share in p.shares { if share.name == name { return &share } }
    return nil
}

share_path :: proc(p: ^Sharing, name: string) -> string {
    if share := find_share(p, name); share != nil { return share.path }
    return ""
}

peer_index :: proc(p: ^Sharing, key: [32]byte) -> int {
    for peer, i in p.peers { if peer.key == key { return i } }
    return -1
}

rule_index :: proc(p: ^Sharing, key: [32]byte, name: string) -> int {
    for rule, i in p.rules { if rule.key == key && rule.name == name { return i } }
    return -1
}

peer_has_rules :: proc(p: ^Sharing, key: [32]byte) -> bool {
    for rule in p.rules { if rule.key == key { return true } }
    return false
}

share_grant :: proc(p: ^Sharing, key: [32]byte, name: string, now: u64) -> Grant {
    if !p.enabled { return Grant{scope = ".", mask = SHARE_ALL} if name == "" else Grant{} }
    share := find_share(p, name)
    path := "." if name == "" else (share.path if share != nil else "")
    i := peer_index(p, key)
    if i < 0 || path == "" { return {} }
    if p.peers[i].trusted {
        if share == nil { return Grant{scope = ".", mask = SHARE_ALL} }
        // Choosing a folder asks for its sandbox, which has a network only when the owner opened it.
        return Grant{scope = path, mask = SHARE_ALL &~ (CAP_TUNNEL if share.workspace else 0) | share.mask & CAP_NET}
    }
    if name == "" && p.peers[i].view_only { return Grant{scope = ".", mask = CAP_VIEW} }
    j := rule_index(p, key, name)
    if j < 0 { return {} }
    rule := p.rules[j]
    if rule.expiry != 0 && now >= rule.expiry { return {} }
    return Grant{path, rule.expiry, rule.mask &~ CAP_VIEW}
}

decimal_seconds :: proc(value: string) -> (u64, bool) {
    if len(value) == 0 || len(value) > 20 { return 0, false }
    for b in transmute([]byte)value { if b < '0' || b > '9' { return 0, false } }
    return strconv.parse_u64(value, 10)
}

parse_policy :: proc(text: string) -> (p: Sharing, ok: bool) {
    p.shares = make([dynamic]Share, context.temp_allocator)
    p.peers = make([dynamic]Peer, context.temp_allocator)
    p.rules = make([dynamic]Rule, context.temp_allocator)
    if len(text) > 1024*1024 || !strings.has_prefix(text, POLICY_HEADER) ||
       !strings.has_suffix(text, "\n") { return {}, false }
    rest := text[len(POLICY_HEADER):]
    for line in strings.split_iterator(&rest, "\n") {
        if line == "" { continue }
        f := strings.split_n(line, "\t", 9, context.temp_allocator)
        if len(f) < 3 { return {}, false }
        switch f[0] {
        case "share":
            if (len(f) != 3 && len(f) != 5) || !valid_name(f[1]) || !valid_field(f[2]) || !os.is_absolute_path(f[2]) ||
               share_path(&p, f[1]) != "" || len(p.shares) >= 256 { return {}, false }
            share := new_share(f[1], f[2])
            if len(f) == 5 && !set_preset(&share, f[3], f[4]) { return {}, false }
            append(&p.shares, share)
        case "workspace":
            if len(f) != 4 || !valid_name(f[1]) || share_path(&p, f[1]) != "" || len(p.shares) >= 256 { return {}, false }
            share := new_share(f[1], workspace_path(f[1]))
            share.workspace = true
            if share.path == "" || !set_preset(&share, f[2], f[3]) { return {}, false }
            append(&p.shares, share)
        case "peer":
            key, valid := parse_peer(f[1])
            // Old desktop grants migrate to viewing only on the next policy write.
            view := f[2] == "view" || f[2] == "desktop"
            if len(f) != 3 || !valid || (f[2] != "trusted" && f[2] != "guest" && !view) ||
               peer_index(&p, key) >= 0 || len(p.peers) >= 4096 { return {}, false }
            append(&p.peers, Peer{key = key, trusted = f[2] == "trusted", view_only = view})
        case "agents":
            if len(f) != 5 && len(f) != 8 { return {}, false }
            key, valid := parse_peer(f[1])
            _, identity := parse_peer(f[3])
            i := peer_index(&p, key)
            if !valid || !identity || i < 0 || p.peers[i].agents != {} || !valid_name(f[2]) || !valid_providers(f[4]) { return {}, false }
            g := Agent_Grant{host = f[2], identity = f[3], providers = f[4]}
            if len(f) == 8 {
                expiry, parsed := decimal_seconds(f[6])
                if !parsed || (f[5] != "" && !valid_name(f[5])) ||
                   (f[7] != "usage" && f[7] != "no-usage") { return {}, false }
                g.share, g.expiry, g.no_usage = f[5], expiry, f[7] == "no-usage"
            }
            p.peers[i].agents = g
        case "grant":
            if len(f) != 5 { return {}, false }
            key, valid := parse_peer(f[1])
            mask := parse_rights(f[3])
            expiry, parsed := decimal_seconds(f[4])
            i := peer_index(&p, key)
            share := find_share(&p, f[2])
            if !valid || !parsed || mask == 0 || share == nil || mask &~ share_rights(share) != 0 ||
               i < 0 || p.peers[i].trusted || rule_index(&p, key, f[2]) >= 0 ||
               len(p.rules) >= 4096 { return {}, false }
            append(&p.rules, Rule{key, f[2], mask, expiry})
        case: return {}, false
        }
    }
    p.enabled = true
    return p, true
}

// Read one snapshot from the opened file, including during an atomic replacement.
read_config :: proc(path: string, limit := 1024*1024) -> ([]byte, os.Error) {
    file, err := os.open(path)
    if err != nil { return nil, err }
    defer _ = os.close(file)
    size, size_err := os.file_size(file)
    if size_err != nil || size < 0 || size > i64(limit) { return nil, .Invalid_File }
    data := make([]byte, int(size)+1, context.temp_allocator)
    n, read_err := os.read_at_least(file, data, len(data))
    if n != int(size) || (read_err != .Unexpected_EOF && read_err != .EOF) { return nil, .Invalid_File }
    return data[:n], nil
}

load_policy :: proc(path: string) -> (Sharing, bool) {
    if path == "" { return {}, false }
    data, err := read_config(path)
    if err == .Not_Exist {
        p, _ := parse_policy(POLICY_HEADER)
        p.enabled = false
        return p, true
    }
    if err != nil { return {}, false }
    return parse_policy(string(data))
}

policy_text :: proc(p: ^Sharing, filter := "", section := "") -> string {
    b: strings.Builder
    strings.builder_init(&b, context.temp_allocator)
    if section == "" { strings.write_string(&b, POLICY_HEADER) }
    if section != "access" {
        for s in p.shares {
            if s.workspace && section != "share" {
                fmt.sbprintf(&b, "workspace\t%s\t%s\t%d\n", s.name, rights_text(s.mask), s.ttl)
                continue
            }
            fmt.sbprintf(&b, "share\t%s\t%s", s.name, s.path)
            if section == "share" || s.mask != CAP_READ || s.ttl != PRESET_TTLS[0] {
                fmt.sbprintf(&b, "\t%s\t%d", rights_text(s.mask), s.ttl)
            }
            if s.workspace { strings.write_string(&b, "\tworkspace") }
            strings.write_byte(&b, '\n')
        }
    }
    if section != "share" {
        for peer in p.peers {
            key := hex_key(peer.key)
            if filter == "" || filter == key {
                role := "trusted" if peer.trusted else ("view" if peer.view_only else "guest")
                fmt.sbprintf(&b, "peer\t%s\t%s\n", key, role)
                if g := peer.agents; g != {} {
                    fmt.sbprintf(&b, "agents\t%s\t%s\t%s\t%s", key, g.host, g.identity, g.providers)
                    if g.share != "" || g.expiry != 0 || g.no_usage {
                        fmt.sbprintf(&b, "\t%s\t%d\t%s", g.share, g.expiry, usage_flag(g))
                    }
                    strings.write_byte(&b, '\n')
                }
            }
        }
        for rule in p.rules {
            key := hex_key(rule.key)
            if filter == "" || filter == key {
                fmt.sbprintf(&b, "grant\t%s\t%s\t%s\t%d\n", key, rule.name, rights_text(rule.mask), rule.expiry)
            }
        }
    }
    return strings.to_string(b)
}

save_policy :: proc(path: string, p: ^Sharing) -> bool {
    text := policy_text(p)
    _, ok := parse_policy(text)
    return ok && save_private(path, transmute([]byte)text)
}

set_peer :: proc(p: ^Sharing, key: [32]byte, trusted: bool) {
    i := peer_index(p, key)
    if i < 0 { append(&p.peers, Peer{key = key, trusted = trusted}) }
    else { p.peers[i] = Peer{key = key, trusted = trusted} }
    // Changing presets cannot resurrect old grants.
    for j := len(p.rules)-1; j >= 0; j -= 1 {
        if p.rules[j].key == key { ordered_remove(&p.rules, j) }
    }
}

// Agents are a separate permission. They stay as they are when full access changes.
set_role :: proc(p: ^Sharing, key: [32]byte, trusted: bool) {
    i := peer_index(p, key)
    agents := p.peers[i].agents if i >= 0 else Agent_Grant{}
    set_peer(p, key, trusted)
    p.peers[peer_index(p, key)].agents = agents
}

policy_cli :: proc(args: []string) -> int {
    if len(args) < 2 { return error_exit(USAGE) }
    path := policy_path()
    lock := c.int(-1)
    if args[1] != "list" {
        lock = config_lock(path)
        if lock < 0 { return error_exit("cannot lock policy") }
    }
    defer close_fd(&lock)
    p, ok := load_policy(path)
    if !ok { return error_exit("invalid policy", path) }
    if args[1] == "list" {
        filter := ""
        if len(args) == 3 && args[0] == "access" {
            key, valid := parse_peer(args[2])
            if !valid { return error_exit("invalid client key") }
            filter = hex_key(key)
        } else if len(args) != 2 { return error_exit(USAGE) }
        fmt.print(policy_text(&p, filter, args[0]))
        return 0
    }
    if len(args) < 3 { return error_exit(USAGE) }
    workspace := ""
    if args[0] == "share" {
        name := args[2]
        if !valid_name(name) { return error_exit("invalid share name") }
        switch args[1] {
        case "add":
            if len(args) != 4 || !valid_field(args[3]) || !os.is_absolute_path(args[3]) ||
               share_path(&p, name) != "" { return error_exit("expected a new share and absolute directory") }
            dir := eco_root(strings.clone_to_cstring(args[3], context.temp_allocator))
            if dir < 0 { return error_exit("cannot open share") }
            close_fd(&dir)
            append(&p.shares, new_share(name, args[3]))
        case "preset":
            share := find_share(&p, name)
            if len(args) != 5 || share == nil || !set_preset(share, args[3], args[4]) {
                return error_exit("expected a share, rights and duration 3600, 21600, 86400 or 0")
            }
        case "remove":
            share := find_share(&p, name)
            if len(args) != 3 || share == nil { return error_exit("unknown share") }
            if share.workspace { workspace = share.path }
            for s, i in p.shares { if s.name == name { ordered_remove(&p.shares, i); break } }
            for j := len(p.rules)-1; j >= 0; j -= 1 {
                if p.rules[j].name == name { ordered_remove(&p.rules, j) }
            }
        case: return error_exit(USAGE)
        }
    } else {
        key, valid := parse_peer(args[2])
        if !valid || len(args) < 4 { return error_exit("invalid client key or missing argument") }
        switch args[1] {
        case "view":
            i := peer_index(&p,key)
            if len(args) != 4 || i < 0 || p.peers[i].trusted || (args[3] != "allow" && args[3] != "revoke") {
                return error_exit("expected a guest and allow or revoke")
            }
            p.peers[i].view_only = args[3] == "allow"
        case "set":
            if len(args) != 4 || (args[3] != "trusted" && args[3] != "guest") { return error_exit(USAGE) }
            set_role(&p, key, args[3] == "trusted")
        case "grant", "revoke":
            name := args[3]
            share := find_share(&p, name)
            if share == nil { return error_exit("unknown share") }
            j := rule_index(&p, key, name)
            if args[1] == "revoke" {
                if len(args) != 4 || j < 0 { return error_exit("no such grant") }
                ordered_remove(&p.rules, j)
            } else {
                if len(args) < 5 || len(args) > 6 { return error_exit(USAGE) }
                mask := parse_rights(args[4])
                if mask == 0 || mask & CAP_VIEW != 0 { return error_exit(FOLDER_RIGHTS) }
                if mask &~ share_rights(share) != 0 { return error_exit("a workspace never has a tunnel") }
                expiry: u64
                if len(args) == 6 {
                    ttl, parsed := decimal_seconds(args[5])
                    now := unix_now()
                    if !parsed || ttl == 0 || ttl > max(u64)-now { return error_exit("invalid TTL") }
                    expiry = now+ttl
                }
                i := peer_index(&p, key)
                if i < 0 { set_peer(&p, key, false) }
                else if p.peers[i].trusted { return error_exit("set peer to guest before granting shares") }
                rule := Rule{key, name, mask, expiry}
                if j < 0 { append(&p.rules, rule) } else { p.rules[j] = rule }
            }
        case: return error_exit(USAGE)
        }
    }
    if !save_policy(path, &p) { return error_exit("cannot save policy", path) }
    if workspace != "" {
        close_fd(&lock)
        if !remove_workspace(args[2]) { return error_exit("nobody has access any more, but files remain in", workspace) }
    }
    return 0
}
