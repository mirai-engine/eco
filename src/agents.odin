package eco

import "base:runtime"
import "core:c"
import "core:crypto/ecdh"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"

// The agent transport has no client-supplied argv, environment or working directory.
// Only a paired device explicitly enabled on this computer can open it, whatever
// other access it has. The return
// alias and both identities come from a local grant, never from the ACP client.
AGENT_PROVIDERS :: "codex,claude,agy"
Agent_Grant :: struct {
    host, identity, providers, share: string,
    expiry: u64, // Absolute seconds on the agent computer. Zero means no time limit.
    no_usage: bool,
}

// A one-connection approval must never be serialized. Keep copies on the
// verified link, independent of the control request's temporary allocator.
Agent_Once :: struct {
    host, share: [NAME_MAX]byte,
    providers: [len(AGENT_PROVIDERS)]byte,
    no_usage: bool,
}

agent_active :: proc(g: Agent_Grant, now: u64) -> bool {
    return g.host != "" && (g.expiry == 0 || now < g.expiry)
}

agent_duration :: proc(value: string) -> (seconds: u64, ok: bool) {
    switch value {
    case "12h": return 12*3600, true
    case "1d": return 24*3600, true
    case "1w": return 7*24*3600, true
    case "always": return 0, true
    }
    return 0, false
}

usage_flag :: proc(g: Agent_Grant) -> string {
    return "no-usage" if g.no_usage else "usage"
}

valid_providers :: proc(value: string) -> bool {
    names := strings.split_n(value, ",", 4, context.temp_allocator)
    if len(names) == 0 || len(names) > 3 { return false }
    for name, i in names {
        if name != "codex" && name != "claude" && name != "agy" { return false }
        for earlier in names[:i] { if name == earlier { return false } }
    }
    return true
}

agent_fingerprint :: proc(g: Agent_Grant) -> [32]byte {
    return scope_key(fmt.tprintf("%s\t%s\t%s\t%s\t%d\t%s",
                                g.host, g.identity, g.providers, g.share, g.expiry, usage_flag(g)))
}

// A permission of its own. Changing full access or screen viewing keeps it, forgetting
// the device clears it. It implies no right to files, screen or commands on this computer.
save_agent_grant :: proc(key: [32]byte, grant: Agent_Grant) -> bool {
    path := policy_path()
    lock := config_lock(path)
    if lock < 0 { return false }
    defer close_fd(&lock)
    p, ok := load_policy(path)
    i := peer_index(&p, key)
    if !ok || !p.enabled || i < 0 { return false }
    p.peers[i].agents = grant
    if !save_policy(path, &p) { return false }
    if grant == {} { forget_agent_sessions(key) }
    return true
}

// Deletes what the agents kept to continue the conversations of a device. The runtime also
// removes what Claude Code wrote. Without it, the conversations cannot be opened again.
forget_agent_sessions :: proc(key: [32]byte) {
    dir := fmt.tprintf("%s/agent-sessions/%s", eco_home(), hex_key(key))
    if !os.exists(dir) { return }
    if prefix, ok := agent_command(); ok {
        args := make([]string, len(prefix)+2, context.temp_allocator)
        copy(args, prefix)
        args[len(prefix)], args[len(prefix)+1] = "forget", hex_key(key)
        _, _, _, _ = os.process_exec({command = args}, context.temp_allocator)
    }
    if os.exists(dir) { _ = os.remove_all(dir) }
}

// A device that paired only in its direction has no entry in hosts.conf here. Its public key
// names it, or the name it gave when pairing if no other device uses that name.
agent_guest :: proc(p: ^Sharing, entries: []Trust_Entry, name: string, now: u64) -> (key: [32]byte, ok: bool) {
    exact, is_key := parse_peer(name)
    for &entry in entries {
        label := trust_label(&entry)
        same := entry.key == exact if is_key else label[strings.last_index_byte(label, ':')+1:] == name
        if !same || !trust_active(&entry, now) || peer_index(p, entry.key) < 0 { continue }
        if ok && entry.key != key { return {}, false }
        key, ok = entry.key, true
    }
    return
}

agent_admin :: proc(host: string, args: []string, expected_peer := "", share := "") -> int {
    if share != "" && (args[0] != "allow" || !valid_name(share)) {
        return error_exit("use --share NAME only when granting access to a named project folder")
    }
    if env("ECO_PEER") != "" { return error_exit("unset ECO_PEER to manage agent access") }
    target, ok := resolve_target(host, REQUEST_PC, true)
    key: [32]byte
    if ok && target.pin != "" && target.identity != "" {
        key, ok = parse_peer(target.pin)
    } else if share != "" {
        // The tools of a folder come back through a connection of this computer.
        return error_exit("pair both ways to limit agents to a folder, or leave out --share")
    } else {
        p, loaded := load_policy(policy_path())
        entries, valid := trust_load(fmt.tprintf("%s/clients", eco_home()))
        ok = loaded && valid && p.enabled
        if ok { key, ok = agent_guest(&p, entries, host, unix_now()) }
        target.pin, target.identity = hex_key(key), server_identity()
    }
    if !ok || target.identity == "" || (expected_peer != "" && expected_peer != target.pin) {
        // The name of a device that paired in one direction is the one it chose.
        entries, _ := trust_load(fmt.tprintf("%s/clients", eco_home()))
        for &entry in entries {
            if trust_active(&entry, unix_now()) { fmt.eprintfln("  %s  %s", hex_key(entry.key), trust_label(&entry)) }
        }
        return error_exit("no single paired device has that name. Use --host with a name or key of the paired devices above")
    }
    if args[0] == "revoke" && len(args) == 1 {
        if !save_agent_grant(key, {}) { return error_exit("cannot revoke agent access") }
        // Single-connection approvals only exist on the running listener.
        reply, _ := control_exchange(tray_control_path(eco_home()),fmt.tprintf("end-agents\t%s",target.pin))
        if reply == "ok\n" { fmt.println("Agent access revoked for", host) }
        else {
            fmt.println("Saved agent access revoked for",host)
            fmt.eprintln("Cannot check one-time approvals. End any active agent session in Eco Control.")
        }
        return 0
    }
    if args[0] != "allow" { return error_exit(USAGE) }
    g := Agent_Grant{host = host, identity = target.identity, providers = AGENT_PROVIDERS, share = share}
    rest := args[1:]
    if len(rest) >= 2 && rest[0] == "--for" {
        seconds, parsed := agent_duration(rest[1])
        if !parsed { return error_exit("expected 12h, 1d, 1w or always") }
        if seconds != 0 { g.expiry = unix_now()+seconds }
        rest = rest[2:]
    }
    if len(rest) > 0 && rest[0] == "--no-usage" {
        g.no_usage = true
        rest = rest[1:]
    }
    if len(rest) > 0 {
        g.providers = strings.join(rest, ",", context.temp_allocator)
        if !valid_providers(g.providers) { return error_exit("expected codex, claude or agy once each") }
    }
    if eco_check_private_dir(strings.clone_to_cstring(eco_home(), context.temp_allocator)) != 1 {
        return error_exit("ECO_HOME must be private and owned by you")
    }
    if !save_agent_grant(key, g) {
        return error_exit("cannot save grant; pair this device first")
    }
    fmt.printfln("Allowed %s (%s) to use %s on %s (%s)", host, target.pin, g.providers,
                 fmt.tprintf("its folder %s", g.share) if g.share != "" else "any of its folders", usage_flag(g))
    return 0
}

// Never search the project working directory for an interpreter.
agent_command :: proc(program := "") -> (args: []string, ok: bool) {
    exe := program
    if exe == "" {
        err: os.Error
        exe, err = os.get_executable_path(context.temp_allocator)
        if err != nil { return }
    }
    bundle := fmt.tprintf("%s/eco-agents", os.dir(exe))
    when ODIN_OS == .Darwin {
        if strings.has_suffix(os.dir(exe), "/Contents/MacOS") {
            bundle = fmt.tprintf("%s/../Resources/eco-agents", os.dir(exe))
        }
    }
    if !os.exists(fmt.tprintf("%s/__main__.py", bundle)) { return }
    python := env("ECO_AGENT_PYTHON")
    if python == "" {
        dirs, path_err := os.split_path_list(env("PATH"), context.temp_allocator)
        if path_err != nil { return }
        name := "python.exe" if ODIN_OS == .Windows else "python3"
        for dir in dirs {
            if !os.is_absolute_path(dir) { continue }
            candidate := fmt.tprintf("%s/%s", dir, name)
            if os.exists(candidate) { python = candidate; break }
        }
    }
    if !os.is_absolute_path(python) || !os.exists(python) { return }
    out := make([]string, 6, context.temp_allocator)
    copy(out, []string{python, "-I", "-B", "-u", bundle, exe})
    return out, true
}

agent_cli :: proc(host, share: string, args: []string) -> int {
    if args[0] == "agents" && len(args) == 2 && args[1] == "request" {
        return agent_request_cli(host, share)
    }
    if args[0] == "agents" && len(args) > 1 && (args[1] == "allow" || args[1] == "revoke") {
        if host == "" { return error_exit("use --host NAME") }
        return agent_admin(host, args[1:], share=share)
    }
    if args[0] == "t3" && len(args) == 2 && args[1] == "serve" && host == "" && share == "" {
        // Reads the computers to report from t3.conf.
    } else if host == "" || share == REQUEST_PC || (share != "" && args[0] != "acp" && args[0] != "t3") {
        return error_exit("use --host NAME. Only acp and t3 take --share LOCAL_FOLDER")
    }
    prefix, ok := agent_command()
    if !ok { return error_exit("install eco-agents next to eco and Python 3.9+ (or set ECO_AGENT_PYTHON)") }
    argv := make([dynamic]string, context.temp_allocator)
    append(&argv, ..prefix)
    append(&argv, "client", host, share)
    append(&argv, ..args)
    return agent_exec(argv[:])
}

// The approval for this connection, or else the saved one.
active_agents :: proc(s: ^Server, link: ^Link, p: ^Sharing) -> (g: Agent_Grant, once, ok: bool) {
    i := peer_index(p, link.client_key)
    if !p.enabled || i < 0 { return }
    own: [32]byte
    ecdh.private_key_public_bytes(&s.own, own[:])
    g = p.peers[i].agents
    if a := &link.binding.agent_once; a.host[0] != 0 {
        once = true
        g = Agent_Grant{host = strings.trim_right(string(a.host[:]), "\x00"), identity = hex_key(own),
                        providers = strings.trim_right(string(a.providers[:]), "\x00"),
                        share = strings.trim_right(string(a.share[:]), "\x00"), no_usage = a.no_usage}
    }
    return g, once, agent_active(g, unix_now()) && g.identity == hex_key(own)
}

// Ends only the agent when its permission ends. The device can keep other work open
// on the same connection.
agent_call_valid :: proc(s: ^Server, link: ^Link, call: ^Server_Call) -> bool {
    if call.poll_at != {} && time.tick_since(call.poll_at) < 200*time.Millisecond { return true }
    _ , _ = runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
    call.poll_at = time.tick_now()
    p, loaded := server_policy(s)
    if !loaded { return false }
    g, _, ok := active_agents(s, link, &p)
    return ok && agent_fingerprint(g) == call.agent
}

open_agent :: proc(s: ^Server, stream: ^Stream, call: ^Server_Call, body: []byte) {
    _ , _ = runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
    link := stream.link
    if len(body) != 0 || !agent_connection(s, stream) {
        fail_call(stream, call, "agents require the device connection, without a folder")
        return
    }
    p, valid := server_policy(s)
    g: Agent_Grant
    if valid { g, _, valid = active_agents(s, link, &p) }
    if !valid {
        fail_call(stream, call, "agent access not granted on this computer")
        return
    }
    prefix, available := agent_command()
    home := strings.clone_to_cstring(eco_home(), context.temp_allocator)
    if !available || eco_check_private_dir(home) != 1 {
        fail_call(stream, call, "agent runtime unavailable or ECO_HOME not private")
        return
    }
    dir := eco_root(home)
    if dir < 0 { fail_call(stream, call, "cannot open agent working directory"); return }
    defer _ = eco_close(dir)
    argv := make([dynamic]string, context.temp_allocator)
    append(&argv, ..prefix)
    append(&argv, "worker", g.host, g.identity, hex_key(link.client_key), g.providers,
           g.share if g.share != "" else "*", usage_flag(g))
    words := make([]cstring, len(argv)+1, context.temp_allocator)
    for arg, j in argv { words[j] = strings.clone_to_cstring(arg, context.temp_allocator) }
    call.pid = eco_spawn(raw_data(words), raw_data(call.output[:]), dir, &call.input, -1, 0, 0, 0)
    if call.pid < 0 { fail_call(stream, call, "cannot launch agent runtime"); return }
    // Reuse the ordinary stdin, cancellation, exit, timeout and process-tree handling.
    call.op = .Run
    call.agent = agent_fingerprint(g)
    call.deadline = time.tick_add(time.tick_now(), 24*time.Hour)
}
