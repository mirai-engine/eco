package eco

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

@(test)
policy_names_rights_and_limits :: proc(t: ^testing.T) {
    longest :: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    for name in ([]string{"alpha", "A-1.x_y", longest}) {
        testing.expect(t, valid_name(name))
    }
    for name in ([]string{"", ".", "..", "a..b", "../app", "a/b", "a\\b", "a:b", "a\x00b",
                         "--clear", "bad\tname", longest+"a"}) {
        testing.expectf(t, !valid_name(name), "%q", name)
    }
    for mask in u8(1)..=SHARE_ALL|CAP_NET {
        testing.expect_value(t, parse_rights(rights_text(mask)), mask)
    }
    for rights in ([]string{"", "rr", "rW", "rw ", "g\x00", "r?", "rxgg", "nn"}) {
        testing.expect_value(t, parse_rights(rights), u8(0))
    }
    for invalid in ([]string{"", "-1", "+1", "1_0", "0x10", "18446744073709551616"}) {
        _, ok := decimal_seconds(invalid)
        testing.expectf(t, !ok, "accepted %q", invalid)
    }
}

@(test)
policy_grants_are_per_identity_and_share :: proc(t: ^testing.T) {
    owner, guest, other: [32]byte = 1, 2, 3
    path := "C:/work" when ODIN_OS == .Windows else "/work"
    text := fmt.tprintf("%sshare\talpha\t%s\nshare\tbeta\t%s/b\npeer\t%s\ttrusted\n"+
                        "peer\t%s\tguest\ngrant\t%s\talpha\trwxg\t100\ngrant\t%s\tbeta\tr\t0\n",
                        POLICY_HEADER, path, path, hex_key(owner), hex_key(guest), hex_key(guest), hex_key(guest))
    p, ok := parse_policy(text)
    testing.expect(t, ok)
    testing.expect_value(t, policy_text(&p), text)
    testing.expect_value(t, share_grant(&p, guest, "alpha", 99),
                         Grant{path, 100, CAP_READ|CAP_WRITE|CAP_RUN|CAP_GPU})
    testing.expect_value(t, share_grant(&p, guest, "alpha", 100), Grant{})
    testing.expect_value(t, share_grant(&p, guest, "beta", 101).mask, CAP_READ)
    testing.expect_value(t, share_grant(&p, guest, "", 0), Grant{})
    testing.expect_value(t, share_grant(&p, other, "alpha", 0), Grant{})
    testing.expect_value(t, share_grant(&p, owner, "missing", 0), Grant{})
    testing.expect_value(t, share_grant(&p, owner, "", 0), Grant{scope = ".", mask = SHARE_ALL})
    testing.expect_value(t, share_grant(&p, owner, "alpha", 101).mask, SHARE_ALL)
    // The network is of a folder, and full access does not open it there.
    testing.expect(t, set_preset(find_share(&p, "alpha"), "rwxn", "0"))
    testing.expect_value(t, share_grant(&p, owner, "alpha", 101).mask, SHARE_ALL|CAP_NET)
    testing.expect_value(t, share_grant(&p, owner, "beta", 101).mask, SHARE_ALL)
    set_peer(&p, guest, true)
    set_peer(&p, guest, false)
    testing.expect_value(t, len(p.rules), 0)
}

@(test)
policy_view_is_never_control :: proc(t: ^testing.T) {
    key: [32]byte = 7
    prefix := fmt.tprintf("%speer\t%s\t", POLICY_HEADER, hex_key(key))
    for role in ([]string{"desktop", "view"}) {
        p, ok := parse_policy(fmt.tprintf("%s%s\n", prefix, role))
        testing.expect(t, ok)
        testing.expect_value(t, policy_text(&p), fmt.tprintf("%sview\n", prefix))
        testing.expect_value(t, share_grant(&p, key, "", 0).mask, CAP_VIEW)
    }
    testing.expect(t, !valid_request("--desktop") && valid_request("--view"))
    share := new_share("work", "/work")
    testing.expect(t, !set_preset(&share, "rv", "0"))
}

@(test)
policy_atomic_file_and_invalid_records :: proc(t: ^testing.T) {
    dir, err := os.make_directory_temp("", "eco-policy-*", context.temp_allocator)
    testing.expect(t, err == nil)
    defer _ = os.remove_all(dir)
    file := fmt.tprintf("%s/policy.conf", dir)
    p, ok := load_policy(file)
    testing.expect(t, ok && !p.enabled)
    key: [32]byte = 7
    set_peer(&p, key, false)
    append(&p.shares, new_share("project", dir))
    testing.expect(t, save_policy(file, &p))
    append(&p.rules, Rule{key, "project", CAP_READ, 0})
    testing.expect(t, save_policy(file, &p))
    saved := policy_text(&p)
    append(&p.shares, new_share("project", dir))
    testing.expect(t, !save_policy(file, &p))
    restored, valid := load_policy(file)
    testing.expect(t, valid && restored.enabled)
    testing.expect_value(t, policy_text(&restored), saved)
    for bad in ([]string{"", "eco-policy-v2\n", saved[:len(saved)-1], policy_text(&p),
                       POLICY_HEADER+"share\ta\trelative\n", POLICY_HEADER+"peer\t00\tguest\n",
                       fmt.tprintf("%sgrant\t%s\tother\tr\t0\n", saved, hex_key(key)),
                       fmt.tprintf("%speer\t%s\ttrusted\n", saved, hex_key(key)),
                       fmt.tprintf("%sshare\tb\t%s\x00bad\n", saved, dir),
                       fmt.tprintf("%sshare\tproject\t%s\npeer\t%s\tguest\ngrant\t%s\tproject\tv\t0\n",
                                   POLICY_HEADER, dir, hex_key(key), hex_key(key)),
                       fmt.tprintf("%sgrant\t%s\tproject\tr\t0\n", saved, hex_key(key))}) {
        _, parsed := parse_policy(bad)
        testing.expectf(t, !parsed, "accepted %q", bad)
    }
}

@(test)
control_frames_and_pending_code :: proc(t: ^testing.T) {
    packet: [FRAME_MAX]byte
    size := frame_local(packet[:], transmute([]byte)string("\x17status"))
    testing.expect_value(t, local_size(packet[:]), size-2)
    testing.expect(t, packet[2] == byte(Op.Session) && string(packet[3:size]) == "status")
    for length in ([]int{0, MESSAGE_MAX+1, 65535}) {
        put_u16(packet[:], u16(length))
        used := 2
        _, ok := read_frame(-1, packet[:], &used)
        testing.expect(t, !ok)
    }
    p := Pairing{active = true, completed = true, started = time.tick_now()}
    copy(p.code[:], "0123-4567")
    server := Server{pairing = &p}
    testing.expect(t, matches_pending(&p, "01234567") && matches_pending(&p, "0123-4567"))
    for request in ([]string{"approve", "approve\t01234568\ttrusted", "approve\t01234567\tother",
                            "deny\t0123", "deny\t0123-4567\t", "approve\t01234567\tguest\x00"}) {
        testing.expect(t, strings.has_prefix(control_action(&server, request), "error\t"))
        testing.expect(t, p.status == .Pending)
    }
    action := fmt.tprintf("01234567@%s", pair_ticket(&p))
    testing.expect(t, matches_pending(&p, action))
    p.nonce[0] += 1
    testing.expect(t, !matches_pending(&p, action))
    p.started = time.tick_add(time.tick_now(), -PAIR_WAIT)
    testing.expect(t, !matches_pending(&p, "01234567"))
}

@(test)
policy_agents_are_a_separate_permission :: proc(t: ^testing.T) {
    guest, self: [32]byte = 7, 8
    key := hex_key(guest)
    head := fmt.tprintf("%speer\t%s\tguest\n", POLICY_HEADER, key)
    line := fmt.tprintf("agents\t%s\tmac\t%s\tcodex,claude,agy\n", key, hex_key(self))
    text := fmt.tprintf("%s%s", head, line)
    p, ok := parse_policy(text)
    testing.expect(t, ok)
    if !ok { return }
    testing.expect_value(t, policy_text(&p), text)
    testing.expect_value(t, share_grant(&p, guest, "", 10), Grant{})
    testing.expect_value(t, p.peers[0].agents.providers, string(AGENT_PROVIDERS))
    // Full access and screen viewing neither include nor remove the agents.
    set_role(&p, guest, true)
    both := fmt.tprintf("%speer\t%s\ttrusted\n%s", POLICY_HEADER, key, line)
    testing.expect_value(t, policy_text(&p), both)
    set_role(&p, guest, false)
    testing.expect_value(t, policy_text(&p), text)
    for role in ([]string{"trusted", "view"}) {
        combined := fmt.tprintf("%speer\t%s\t%s\n%s", POLICY_HEADER, key, role, line)
        q, accepted := parse_policy(combined)
        testing.expect(t, accepted && policy_text(&q) == combined)
    }
    // Pairing a device again starts from nothing.
    set_peer(&p, guest, false)
    testing.expect_value(t, policy_text(&p), head)
    for bad in ([]string{"", "codex,", "claude,claude", "agy,cmd", "codex,agy,claude,codex", " agy"}) {
        testing.expectf(t, !valid_providers(bad), "accepted provider list %q", bad)
    }
    for bad in ([]string{fmt.tprintf("%s%s", POLICY_HEADER, line), fmt.tprintf("%s%s", text, line)}) {
        _, accepted := parse_policy(bad)
        testing.expect(t, !accepted)
    }
}

@(test)
agent_expiry_and_folder :: proc(t: ^testing.T) {
    guest, self: [32]byte = 1, 2
    key := hex_key(guest)
    start := fmt.tprintf("%speer\t%s\tguest\nagents\t%s\tmac\t%s\tcodex", POLICY_HEADER,key,key,hex_key(self))
    record := fmt.tprintf("%s\tmirai\t100\tno-usage\n", start)
    p, ok := parse_policy(record)
    testing.expect(t, ok)
    if !ok { return }
    testing.expect_value(t,policy_text(&p),record)
    g := p.peers[0].agents
    testing.expect(t,g.no_usage && g.share == "mirai" && g.expiry == 100)
    testing.expect(t,agent_active(g,99) && !agent_active(g,100) && !agent_active(g,101))
    previous := agent_fingerprint(g)
    g.expiry = 0
    testing.expect(t,agent_active(g,101) && agent_fingerprint(g) != previous)
    g = p.peers[0].agents
    g.share = "other"
    testing.expect(t,agent_fingerprint(g) != previous)
    g = p.peers[0].agents
    g.no_usage = false
    testing.expect(t,agent_fingerprint(g) != previous)
    for bad in ([]string{"\t--pc\t100\tusage","\twork\t-1\tusage","\twork\t100\tshare",
                         "\twork\t100","\twork\t100\tusage\textra","\twork\t\tusage"}) {
        _, parsed := parse_policy(fmt.tprintf("%s%s\n",start,bad))
        testing.expectf(t,!parsed,"accepted %q",bad)
    }
}

@(test)
agent_guest_without_a_return_route :: proc(t: ^testing.T) {
    first, second, stranger: [32]byte = 1, 2, 3
    entries := []Trust_Entry{trust_entry(first[:], "192.168.1.5:8443:tomas"), trust_entry(second[:], "laptop"),
                             trust_entry(stranger[:], "stranger")}
    p, _ := parse_policy(POLICY_HEADER)
    set_peer(&p, first, false)
    set_peer(&p, second, false)
    for name, i in ([]string{"tomas", "laptop", hex_key(first)}) {
        key, ok := agent_guest(&p, entries, name, 10)
        testing.expectf(t, ok && key == (second if i == 1 else first), "cannot find %q", name)
    }
    for name in ([]string{"", "toma", "5:8443:tomas", "stranger", hex_key(stranger)}) {
        _, ok := agent_guest(&p, entries, name, 10)
        testing.expectf(t, !ok, "accepted %q", name)
    }
    // Two devices can say that they have the same name. Only the key tells them apart.
    entries[1] = trust_entry(second[:], "10.0.0.1:1:tomas")
    _, ambiguous := agent_guest(&p, entries, "tomas", 10)
    testing.expect(t, !ambiguous)
    entries[1].revoked = true
    key, ok := agent_guest(&p, entries, "tomas", 10)
    testing.expect(t, ok && key == first)
}
