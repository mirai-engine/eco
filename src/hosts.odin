package eco

import "core:c"
import "core:crypto/ecdh"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"

DIRECT_HINT :: "Try a direct address with eco pair HOST:PORT (numeric IP), e.g. eco pair 192.168.1.10:8443."

Host :: struct {name, address, key, share: string}
Target :: struct {using host: Host, socket, identity, pin: string}

env :: proc(key: string) -> string { return os.get_env(key, context.temp_allocator) }

valid_host :: proc(h: Host) -> bool {
    if len(h.address) > 128 || (h.key != "" && !os.is_absolute_path(h.key)) { return false }
    endpoint, ok := net.parse_endpoint(h.address)
    return ok && endpoint.port > 0 && endpoint.port <= 65535 && valid_field(h.address) &&
           valid_name(h.name) && valid_field(h.key) && (h.share == "" || valid_name(h.share))
}

parse_hosts :: proc(text: string) -> (hosts: [dynamic]Host, ok: bool) {
    if len(text) > 1024*1024 { return nil, false }
    hosts = make([dynamic]Host, context.temp_allocator)
    rest := text
    for line in strings.split_iterator(&rest, "\n") {
        if line == "" { continue }
        f := strings.split_n(line, "\t", 5, context.temp_allocator)
        if len(f) != 4 || len(hosts) >= 4096 { return nil, false }
        host := Host{f[0], f[1], f[2], f[3]}
        if !valid_host(host) { return nil, false }
        for h in hosts { if h.name == host.name { return nil, false } }
        append(&hosts, host)
    }
    return hosts, true
}

hosts_text :: proc(hosts: []Host) -> string {
    b: strings.Builder
    strings.builder_init(&b, context.temp_allocator)
    for h in hosts { fmt.sbprintf(&b, "%s\t%s\t%s\t%s\n", h.name, h.address, h.key, h.share) }
    return strings.to_string(b)
}

load_hosts :: proc(path: string) -> ([dynamic]Host, bool) {
    data, err := read_config(path)
    if err == .Not_Exist { return parse_hosts("") }
    if err != nil { return nil, false }
    return parse_hosts(string(data))
}

host_cli :: proc(args: []string) -> int {
    home := eco_home()
    if home == "" || len(args) == 0 { return error_exit(USAGE) }
    path := fmt.tprintf("%s/hosts.conf", home)
    lock := c.int(-1)
    if args[0] != "list" {
        lock = config_lock(path)
        if lock < 0 { return error_exit("cannot lock hosts.conf") }
    }
    defer close_fd(&lock)
    hosts, ok := load_hosts(path)
    if !ok { return error_exit("invalid hosts.conf") }
    if args[0] == "list" && len(args) == 1 { fmt.print(hosts_text(hosts[:])); return 0 }
    if len(args) < 2 || !valid_name(args[1]) { return error_exit("expected host alias") }
    index := -1
    for h, i in hosts { if h.name == args[1] { index = i } }
    switch args[0] {
    case "scope":
        if index < 0 || len(args) > 3 { return error_exit(USAGE) }
        if len(args) == 3 && !valid_name(args[2]) { return error_exit("invalid share name") }
        hosts[index].share = args[2] if len(args) == 3 else ""
    case "remove":
        if len(args) != 2 || index < 0 { return error_exit("unknown host") }
        ordered_remove(&hosts, index)
    case "add":
        if len(args) < 3 || len(args) > 5 { return error_exit(USAGE) }
        h := Host{name = args[1], address = args[2]}
        if len(args) >= 4 && args[3] != "" {
            path, err := os.get_absolute_path(args[3], context.temp_allocator)
            if err != nil { return error_exit("invalid key path") }
            h.key = path
        }
        if len(args) == 5 { h.share = args[4] }
        if !valid_host(h) { return error_exit("invalid host, numeric IP:port, key or share") }
        if index < 0 { append(&hosts, h) } else { hosts[index] = h }
    case: return error_exit(USAGE)
    }
    data := hosts_text(hosts[:])
    if len(data) > 1024*1024 || len(hosts) > 4096 || !save_private(path, transmute([]byte)data) {
        return error_exit("cannot save hosts.conf")
    }
    return 0
}

split_target :: proc(value: string) -> (host, share: string, ok: bool) {
    i := strings.index_byte(value, '/')
    if i < 0 { return value, "", valid_name(value) }
    host, share = value[:i], value[i+1:]
    return host, share, valid_name(host) && valid_name(share)
}

resolve_target :: proc(alias, share: string, selecting: bool) -> (t: Target, ok: bool) {
    alias, share := alias, share
    home := eco_home()
    if home == "" { return {}, false }
    t.address, t.key, t.socket = env("ECO_ADDR"), env("ECO_KEY"), env("ECO_SOCKET")
    if !selecting && alias == "" {
        alias = env("ECO_HOST")
        if share == "" { share = env("ECO_SHARE") }
        if alias == "" && t.address == "" && t.socket == "" {
            data, err := read_config(fmt.tprintf("%s/current", home), 2*NAME_MAX+3)
            if err == nil {
                name, default_share, valid := split_target(strings.trim_space(string(data)))
                if !valid { return {}, false }
                alias = name
                if share == "" { share = default_share }
            } else if err != .Not_Exist { return {}, false }
        }
    }
    if alias != "" {
        hosts, valid := load_hosts(fmt.tprintf("%s/hosts.conf", home))
        if !valid { return {}, false }
        for h in hosts {
            if h.name != alias { continue }
            t.name, t.share = h.name, h.share
            t.address = h.address
            if h.key != "" { t.key = h.key }
            break
        }
        if t.name == "" { return {}, false }
    }
    if share == REQUEST_PC {
        t.share = ""
    } else if share != "" {
        if !valid_name(share) { return {}, false }
        t.share = share
    }
    if t.share != "" && t.address == "" { return {}, false }
    if alias != "" || t.share != "" || t.key != "" {
        key: ecdh.Private_Key
        defer ecdh.private_key_clear(&key)
        if t.key != "" && load_private(t.key, &key) {
            public: [32]byte
            ecdh.private_key_public_bytes(&key, public[:])
            t.identity = hex_key(public)
        }
        t.pin = client_peer(t.address)
    }
    // A local client listening on a socket of its own has already selected its coordinator.
    if alias != "" || t.share != "" || t.address != "" && env("ECO_RELAY") != "" {
        // Include the credentials so a new pin, identity or signed grant cannot reuse a daemon.
        format :: "%s\x00%s\x00%s\x00%s\x00%s\x00%s\x00%s\x00%t\x00%s\x00%s\x00%s\x00%t"
        id := scope_key(fmt.tprintf(format,
                        t.name, t.address, t.key, t.identity, t.share, t.pin, env("ECO_CAPABILITY"),
                        env("ECO_LAN") != "0", env("ECO_RELAY"), env("ECO_RELAY_PEER"),
                        env("ECO_RELAY_ONLY"), env("ECO_PORTMAP") == "1"))
        suffix := hex_key(id)[:24]
        when ODIN_OS == .Windows {
            t.socket = fmt.tprintf("%s-%s", default_pipe_name(), suffix)
        } else {
            run := fmt.tprintf("%s/run", home)
            if eco_ensure_private_dir(strings.clone_to_cstring(run, context.temp_allocator)) != 1 { return {}, false }
            t.socket = fmt.tprintf("%s/%s", run, suffix)
            if len(t.socket) >= 104 { return {}, false }
        }
    } else if t.socket == "" {
        when ODIN_OS == .Windows { t.socket = default_pipe_name() }
        else { t.socket = fmt.tprintf("%s/socket", home) }
    }
    return t, true
}

shell_quote :: proc(s: string) -> string {
    escaped, _ := strings.replace_all(s, "'", "'\\''", context.temp_allocator)
    return fmt.tprintf("'%s'", escaped)
}

use_cli :: proc(args: []string) -> int {
    persistent := len(args) == 2 && args[0] == "--default"
    if len(args) != 1 && !persistent { return error_exit(USAGE) }
    value := args[len(args)-1]
    home := eco_home()
    if home == "" { return error_exit("cannot locate ECO_HOME") }
    path := fmt.tprintf("%s/current", home)
    if value == "--clear" {
        if persistent {
            if err := os.remove(path); err != nil && err != .Not_Exist { return error_exit("cannot clear default") }
        } else { fmt.println("unset ECO_HOST ECO_ADDR ECO_KEY ECO_SOCKET ECO_SHARE") }
        return 0
    }
    alias, share, valid := split_target(value)
    if !valid { return error_exit("expected HOST[/SHARE]") }
    t, ok := resolve_target(alias, share, true)
    if !ok { return error_exit("unknown host or invalid target") }
    if persistent {
        if !save_private(path, transmute([]byte)value) { return error_exit("cannot save default") }
    } else {
        fmt.printfln("export ECO_HOST=%s ECO_ADDR=%s ECO_KEY=%s ECO_SOCKET=%s ECO_SHARE=%s",
                     shell_quote(t.name), shell_quote(t.address), shell_quote(t.key),
                     shell_quote(t.socket), shell_quote(t.share))
    }
    return 0
}

configure_target :: proc(alias, share: string, show: bool) -> bool {
    t, ok := resolve_target(alias, share, alias != "")
    if !ok { return false }
    if expected := env("ECO_AGENT_EXPECT"); expected != "" &&
       (t.identity == "" || t.pin == "" || expected != fmt.tprintf("%s:%s", t.identity, t.pin)) {
        return false
    }
    if show {
        fmt.printfln("host\t%s\nshare\t%s\naddr\t%s\nsocket\t%s\nidentity\t%s\npeer\t%s",
                     t.name, t.share, t.address, t.socket, t.identity, t.pin)
        return true
    }
    return os.set_env("ECO_HOST", t.name) == nil &&
           os.set_env("ECO_ADDR", t.address) == nil && os.set_env("ECO_KEY", t.key) == nil &&
           os.set_env("ECO_SOCKET", t.socket) == nil && os.set_env("ECO_SHARE", t.share) == nil
}
