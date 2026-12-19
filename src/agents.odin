package eco

import "base:runtime"
import "core:c"
import "core:crypto/ecdh"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"

// The agent transport has no client-supplied argv, environment or working directory.
// Only a paired guest explicitly enabled on this computer can open it. The return
// alias and both identities come from a local grant, never from the ACP client.
AGENT_PROVIDERS :: "codex,claude,agy"
Agent_Grant :: struct {host, identity, providers: string}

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
    return scope_key(fmt.tprintf("%s\t%s\t%s", g.host, g.identity, g.providers))
}

// Keep the opt-in with the guest. Resetting its role or forgetting the device
// clears the opt-in along with other grants. No agent permission implies a folder right.
save_agent_grant :: proc(key: [32]byte, grant: Agent_Grant) -> bool {
    path := policy_path()
    lock := config_lock(path)
    if lock < 0 { return false }
    defer close_fd(&lock)
    p, ok := load_policy(path)
    i := peer_index(&p, key)
    if !ok || !p.enabled || i < 0 || p.peers[i].trusted || p.peers[i].view_only { return false }
    p.peers[i].agents = grant
    return save_policy(path, &p)
}

agent_admin :: proc(host: string, args: []string, expected_peer := "") -> int {
    target, ok := resolve_target(host, REQUEST_PC, true)
    if !ok || target.pin == "" || target.identity == "" || env("ECO_PEER") != "" ||
       (expected_peer != "" && expected_peer != target.pin) {
        return error_exit("pair both ways first; agent access requires a saved host key and peer pin")
    }
    key, valid := parse_peer(target.pin)
    if !valid { return error_exit("invalid peer key") }
    if args[0] == "revoke" && len(args) == 1 {
        if !save_agent_grant(key, {}) { return error_exit("cannot revoke agent access") }
        fmt.println("Agent access revoked for", host)
        return 0
    }
    if args[0] != "allow" || len(args) > 4 { return error_exit(USAGE) }
    providers := AGENT_PROVIDERS
    if len(args) > 1 {
        providers = strings.join(args[1:], ",", context.temp_allocator)
        if !valid_providers(providers) { return error_exit("expected codex, claude or agy once each") }
    }
    if eco_check_private_dir(strings.clone_to_cstring(eco_home(), context.temp_allocator)) != 1 {
        return error_exit("ECO_HOME must be private and owned by you")
    }
    if !save_agent_grant(key, {host, target.identity, providers}) {
        return error_exit("cannot save grant; use a paired guest without desktop access")
    }
    fmt.printfln("Allowed %s to use %s on this computer, including subscription usage", host, providers)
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
    if host == "" || share == REQUEST_PC || (share != "" && args[0] != "acp") {
        return error_exit("use --host NAME and, for acp, --share LOCAL_FOLDER")
    }
    if args[0] == "agents" && len(args) > 1 && (args[1] == "allow" || args[1] == "revoke") {
        return agent_admin(host, args[1:])
    }
    prefix, ok := agent_command()
    if !ok { return error_exit("install eco-agents next to eco and Python 3.9+ (or set ECO_AGENT_PYTHON)") }
    argv := make([dynamic]string, context.temp_allocator)
    append(&argv, ..prefix)
    append(&argv, "client", host, share)
    append(&argv, ..args)
    return agent_exec(argv[:])
}

open_agent :: proc(s: ^Server, stream: ^Stream, call: ^Server_Call, body: []byte) {
    _ , _ = runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
    link := stream.link
    if len(body) != 0 || s.policy.required || link.binding.length != 0 || link.rights != 0 ||
       link.binding.once != 0 || link.scope >= 0 {
        fail_call(stream, call, "agents require an unscoped guest connection")
        return
    }
    p, valid := server_policy(s)
    i := peer_index(&p, link.client_key)
    own: [32]byte
    ecdh.private_key_public_bytes(&s.own, own[:])
    if !valid || !p.enabled || i < 0 || p.peers[i].trusted || p.peers[i].agents.identity != hex_key(own) {
        fail_call(stream, call, "agent access not granted on this computer")
        return
    }
    g := p.peers[i].agents
    digest := agent_fingerprint(g)
    if link.binding.agents != {} && link.binding.agents != digest {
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
    append(&argv, "worker", g.host, g.identity, hex_key(link.client_key), g.providers)
    words := make([]cstring, len(argv)+1, context.temp_allocator)
    for arg, j in argv { words[j] = strings.clone_to_cstring(arg, context.temp_allocator) }
    call.pid = eco_spawn(raw_data(words), raw_data(call.output[:]), dir, &call.input, -1, 0, 0)
    if call.pid < 0 { fail_call(stream, call, "cannot launch agent runtime"); return }
    // Reuse the ordinary stdin, cancellation, exit, timeout and process-tree handling.
    call.op = .Run
    link.binding.agents = digest
    call.deadline = time.tick_add(time.tick_now(), 24*time.Hour)
}
