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
CAP_CONTROL :: u8(128) // mouse, keyboard and clipboard. Neither files nor commands
SCREEN_ALL :: CAP_VIEW | CAP_CONTROL
// Full access. It runs without a sandbox, so CAP_NET has nothing to open there and stays a choice of each folder.
SHARE_ALL :: CAP_ALL | CAP_GPU | SCREEN_ALL
RIGHTS :: "rwxtvgnc"
FOLDER_RIGHTS :: "invalid folder rights, use rwxtgn"
POLICY_HEADER :: "eco-policy-v2\n"

// Eco makes the directory of a workspace and deletes it with the share. The policy names no path for it.
Share :: struct {name, path: string, mask: u8, workspace: bool}

new_share :: proc(name, path: string) -> Share { return {name, path, CAP_READ, false} }

// The most that anybody gets on this folder. A tunnel leaves the sandbox, so a workspace never has one.
share_rights :: proc(share: ^Share) -> u8 {
    return (CAP_ALL|CAP_GPU|CAP_NET) &~ (CAP_TUNNEL if share.workspace else 0)
}

set_preset :: proc(share: ^Share, rights: string) -> bool {
    mask := parse_rights(rights)
    if mask == 0 || mask &~ share_rights(share) != 0 { return false }
    share.mask = mask
    return true
}

// Only for an unconfined connection. Control implies watch.
Screen :: enum u8 {None, Watch, Control}
screen_names :: [Screen]string{.None = "none", .Watch = "watch", .Control = "control"}
screen_masks :: [Screen]u8{.None = 0, .Watch = CAP_VIEW, .Control = SCREEN_ALL}

parse_screen :: proc(s: string) -> (Screen, bool) {
    for name, screen in screen_names { if s == name { return screen, true } }
    return .None, false
}

// Full access covers the screen and every folder. What the peer has besides applies again without it.
Peer :: struct {key: [32]byte, full: bool, screen: Screen, agents: Agent_Grant}
Rule :: struct {key: [32]byte, name: string, mask: u8}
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

share_grant :: proc(p: ^Sharing, key: [32]byte, name: string) -> Grant {
    if !p.enabled { return Grant{scope = ".", mask = SHARE_ALL} if name == "" else Grant{} }
    share := find_share(p, name)
    i := peer_index(p, key)
    if i < 0 || name != "" && share == nil { return {} }
    if name == "" {
        masks := screen_masks
        mask := SHARE_ALL if p.peers[i].full else masks[p.peers[i].screen]
        return Grant{scope = ".", mask = mask} if mask != 0 else {}
    }
    if p.peers[i].full {
        // Choosing a folder asks for its sandbox, which has a network only when the owner opened it.
        return Grant{scope = share.path, mask = share_rights(share) &~ CAP_NET | share.mask & CAP_NET}
    }
    j := rule_index(p, key, name)
    return Grant{scope = share.path, mask = p.rules[j].mask} if j >= 0 else {}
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
            if len(f) != 4 || !valid_name(f[1]) || !valid_field(f[2]) || !os.is_absolute_path(f[2]) ||
               share_path(&p, f[1]) != "" || len(p.shares) >= 256 { return {}, false }
            share := new_share(f[1], f[2])
            if !set_preset(&share, f[3]) { return {}, false }
            append(&p.shares, share)
        case "workspace":
            if len(f) != 3 || !valid_name(f[1]) || share_path(&p, f[1]) != "" || len(p.shares) >= 256 { return {}, false }
            share := new_share(f[1], workspace_path(f[1]))
            share.workspace = true
            if share.path == "" || !set_preset(&share, f[2]) { return {}, false }
            append(&p.shares, share)
        case "peer":
            key, valid := parse_peer(f[1])
            if len(f) != 4 || !valid || (f[2] != "full" && f[2] != "guest") ||
               peer_index(&p, key) >= 0 || len(p.peers) >= 4096 { return {}, false }
            screen := parse_screen(f[3]) or_return
            append(&p.peers, Peer{key = key, full = f[2] == "full", screen = screen})
        case "agents":
            if len(f) != 7 { return {}, false }
            key, valid := parse_peer(f[1])
            _, identity := parse_peer(f[3])
            i := peer_index(&p, key)
            if !valid || !identity || i < 0 || p.peers[i].agents != {} || !valid_name(f[2]) || !valid_providers(f[4]) ||
               (f[5] != "" && !valid_name(f[5])) || (f[6] != "usage" && f[6] != "no-usage") { return {}, false }
            p.peers[i].agents = {host = f[2], identity = f[3], providers = f[4], share = f[5], no_usage = f[6] == "no-usage"}
        case "grant":
            if len(f) != 4 { return {}, false }
            key, valid := parse_peer(f[1])
            mask := parse_rights(f[3])
            i := peer_index(&p, key)
            share := find_share(&p, f[2])
            if !valid || mask == 0 || share == nil || mask &~ share_rights(share) != 0 ||
               i < 0 || rule_index(&p, key, f[2]) >= 0 ||
               len(p.rules) >= 4096 { return {}, false }
            append(&p.rules, Rule{key, f[2], mask})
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
                fmt.sbprintf(&b, "workspace\t%s\t%s\n", s.name, rights_text(s.mask))
                continue
            }
            fmt.sbprintf(&b, "share\t%s\t%s\t%s%s\n", s.name, s.path, rights_text(s.mask), "\tworkspace" if s.workspace else "")
        }
    }
    if section != "share" {
        for peer in p.peers {
            key := hex_key(peer.key)
            if filter == "" || filter == key {
                names := screen_names
                fmt.sbprintf(&b, "peer\t%s\t%s\t%s\n", key, "full" if peer.full else "guest", names[peer.screen])
                if g := peer.agents; g != {} {
                    fmt.sbprintf(&b, "agents\t%s\t%s\t%s\t%s\t%s\t%s\n", key, g.host, g.identity, g.providers, g.share, usage_flag(g))
                }
            }
        }
        for rule in p.rules {
            key := hex_key(rule.key)
            if filter == "" || filter == key {
                fmt.sbprintf(&b, "grant\t%s\t%s\t%s\n", key, rule.name, rights_text(rule.mask))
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

// A device that pairs starts with nothing else.
set_peer :: proc(p: ^Sharing, key: [32]byte, full := false) {
    i := peer_index(p, key)
    if i < 0 { append(&p.peers, Peer{key = key, full = full}) }
    else { p.peers[i] = Peer{key = key, full = full} }
    for j := len(p.rules)-1; j >= 0; j -= 1 {
        if p.rules[j].key == key { ordered_remove(&p.rules, j) }
    }
}

// Less than control also ends full access, which would bring the rest back.
set_screen :: proc(peer: ^Peer, screen: Screen) {
    if screen != .Control { peer.full = false }
    peer.screen = screen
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
            if len(args) != 4 || share == nil || !set_preset(share, args[3]) {
                return error_exit("expected a share and rights")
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
        case "set", "screen":
            i := peer_index(&p, key)
            screen, known := parse_screen(args[3])
            role := args[1] == "set"
            if len(args) != 4 || role && args[3] != "full" && args[3] != "guest" || !role && !known { return error_exit(USAGE) }
            if i < 0 { set_peer(&p, key); i = peer_index(&p, key) }
            if role { p.peers[i].full = args[3] == "full" } else { set_screen(&p.peers[i], screen) }
        case "grant", "revoke":
            name := args[3]
            share := find_share(&p, name)
            if share == nil { return error_exit("unknown share") }
            j := rule_index(&p, key, name)
            if args[1] == "revoke" {
                if len(args) != 4 || j < 0 { return error_exit("no such grant") }
                ordered_remove(&p.rules, j)
            } else {
                if len(args) != 5 { return error_exit(USAGE) }
                mask := parse_rights(args[4])
                if mask == 0 || mask & SCREEN_ALL != 0 { return error_exit(FOLDER_RIGHTS) }
                if mask &~ share_rights(share) != 0 { return error_exit("a workspace never has a tunnel") }
                if peer_index(&p, key) < 0 { set_peer(&p, key) }
                rule := Rule{key, name, mask}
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
