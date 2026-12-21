package eco

import "core:crypto/ecdh"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"

// A request names a guest's own shared folder. It travels on the discovery
// connection to the agent computer, never on a share of the agent computer.
agent_request_cli :: proc(host, share: string) -> int {
    if !valid_name(host) || !valid_name(share) {
        return error_exit("use --host NAME --share LOCAL_FOLDER agents request")
    }
    if !load_relay_settings() { return error_exit("invalid relay configuration") }
    t, ok := resolve_target(host, REQUEST_PC, true)
    key, valid := parse_peer(t.pin)
    if !ok || !valid || t.identity == "" || env("ECO_PEER") != "" {
        return error_exit("pair both ways before requesting agents")
    }
    p, loaded := load_policy(policy_path())
    i := peer_index(&p, key)
    if !loaded || !p.enabled || i < 0 || p.peers[i].trusted || p.peers[i].view_only ||
       share_grant(&p, key, share, unix_now()).mask == 0 {
        return error_exit("grant this guest access to that local folder first")
    }
    expected := fmt.tprintf("%s:%s", t.identity, t.pin)
    if (env("ECO_AGENT_EXPECT") != "" && env("ECO_AGENT_EXPECT") != expected) ||
       os.set_env("ECO_AGENT_EXPECT", expected) != nil || !configure_target(host, REQUEST_PC, false) {
        return error_exit("device identity changed")
    }
    return command_cli({"agents", "request"}, share)
}

agent_connection :: proc(s: ^Server, stream: ^Stream) -> bool {
    l := stream.link
    return !s.policy.required && l.binding.length == 0 && l.rights == 0 &&
           l.binding.once == 0 && l.scope < 0
}

// Select an existing return route by the verified peer and the listener's
// identity. The requesting computer cannot supply an address or a command.
agent_return_host :: proc(s: ^Server, key: [32]byte) -> (host, identity: string) {
    if env("ECO_PEER") != "" { return }
    entries, loaded := trust_load(servers_path())
    hosts, valid := load_hosts(fmt.tprintf("%s/hosts.conf", eco_home()))
    if !loaded || !valid { return }
    own: [32]byte
    ecdh.private_key_public_bytes(&s.own, own[:])
    now := unix_now()
    for &entry in entries {
        if entry.key != key || !trust_active(&entry, now) { continue }
        for h in hosts {
            if h.address != trust_label(&entry) || h.key == "" { continue }
            t, ok := resolve_target(h.name, REQUEST_PC, true)
            if ok && t.pin == hex_key(key) && t.identity == hex_key(own) {
                return h.name, t.identity
            }
        }
    }
    return
}

request_agents :: proc(s: ^Server, stream: ^Stream, call: ^Server_Call, name: string) {
    link := stream.link
    key := link.client_key
    if !agent_connection(s, stream) || !valid_name(name) {
        fail_call(stream, call, "request agents for a named folder as a guest")
        return
    }
    if !s.controlled {
        fail_call(stream, call, "open Eco Control on the agent computer to receive requests")
        return
    }
    if _, pending := pending_access(s, key); pending != nil {
        fail_call(stream, call, "a request from this identity is already pending")
        return
    }
    p, ok := server_policy(s)
    i := peer_index(&p, key)
    if !ok || !p.enabled || i < 0 || p.peers[i].trusted || p.peers[i].view_only {
        fail_call(stream, call, "only paired guests can request agents")
        return
    }
    if agent_active(p.peers[i].agents, unix_now()) || link.binding.agent_once.host[0] != 0 {
        fail_call(stream, call, "agents already approved. Add them to T3 Code or revoke the previous approval first")
        return
    }
    host, _ := agent_return_host(s, key)
    if host == "" {
        fail_call(stream, call, "pair both ways with the server identities first")
        return
    }
    queue_access(call, name)
    call.request.return_len = copy(call.request.return_host[:], host)
    call.request.previous = agent_fingerprint(p.peers[i].agents)
}

// Only the private controller of the agent computer chooses the providers,
// duration and whether subscription statistics are visible.
agent_decision :: proc(s: ^Server, args: []string) -> string {
    stream, call := pending_access(s)
    if call == nil || call.op != .Request_Agents || len(args) < 2 ||
       args[1] != hex_key(call.request.nonce)[:32] { return "error\tno matching agent request\n" }
    if args[0] == "reject-agents" && len(args) == 2 {
        fail_call(stream, call, "agent request declined")
        return "ok\n"
    }
    if args[0] != "allow-agents" || len(args) != 5 || !valid_providers(args[3]) ||
       (args[4] != "usage" && args[4] != "no-usage") {
        return "error\texpected a duration, providers and usage or no-usage\n"
    }
    once := args[2] == "once"
    ttl, parsed := agent_duration(args[2])
    if !once && !parsed { return "error\tinvalid approval duration\n" }
    lock := config_lock(s.policy_file)
    if lock < 0 { return "error\tpolicy busy\n" }
    defer close_fd(&lock)
    link, q := stream.link, &call.request
    key := link.client_key
    p, ok := server_policy(s)
    i := peer_index(&p, key)
    host, identity := agent_return_host(s, key)
    if !ok || !p.enabled || i < 0 || p.peers[i].trusted || p.peers[i].view_only ||
       !agent_connection(s, stream) || !binding_valid(&link.binding, true) ||
       host == "" || host != string(q.return_host[:q.return_len]) ||
       time.tick_since(call.deadline) >= 0 || link.binding.agents != {} ||
       agent_fingerprint(p.peers[i].agents) != q.previous || agent_active(p.peers[i].agents, unix_now()) {
        fail_call(stream, call, "access changed, request agents again")
        return "error\taccess changed\n"
    }
    if eco_check_private_dir(strings.clone_to_cstring(eco_home(), context.temp_allocator)) != 1 {
        return "error\tECO_HOME must be private\n"
    }
    g := Agent_Grant{host = host, identity = identity, providers = args[3],
                     share = string(q.name[:q.length]), no_usage = args[4] == "no-usage"}
    if once {
        a := &link.binding.agent_once
        copy(a.host[:], host)
        copy(a.providers[:], g.providers)
        copy(a.share[:], g.share)
        a.no_usage = g.no_usage
        link.binding.agents = q.previous
    } else {
        if ttl != 0 { g.expiry = unix_now()+ttl }
        p.peers[i].agents = g
        if !save_policy(s.policy_file, &p) { return "error\tcannot save agent access\n" }
        link.binding.agents = agent_fingerprint(g)
        link.grant_expiry = g.expiry
    }
    receipt := fmt.tprintf("Approved %s for %s (%s, %s)\n", g.providers, g.share, args[2], args[4])
    reply(stream, .Stdout, transmute([]byte)receipt)
    finish_call(stream, call, 0)
    return "ok\n"
}
