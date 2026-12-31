package eco

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import dw "desktop_wire"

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
    for mask in 1..=255 {
        testing.expect_value(t, parse_rights(rights_text(u8(mask))), u8(mask))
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
    text := fmt.tprintf("%sshare\talpha\t%s\tr\nshare\tbeta\t%s/b\trw\npeer\t%s\tfull\tnone\n"+
                        "peer\t%s\tguest\tnone\ngrant\t%s\talpha\trwxg\ngrant\t%s\tbeta\tr\n",
                        POLICY_HEADER, path, path, hex_key(owner), hex_key(guest), hex_key(guest), hex_key(guest))
    p, ok := parse_policy(text)
    testing.expect(t, ok)
    testing.expect_value(t, policy_text(&p), text)
    testing.expect_value(t, share_grant(&p, guest, "alpha"), Grant{path, 0, CAP_READ|CAP_WRITE|CAP_RUN|CAP_GPU})
    testing.expect_value(t, share_grant(&p, guest, "beta").mask, CAP_READ)
    testing.expect_value(t, share_grant(&p, guest, ""), Grant{})
    testing.expect_value(t, share_grant(&p, other, "alpha"), Grant{})
    testing.expect_value(t, share_grant(&p, owner, "missing"), Grant{})
    testing.expect_value(t, share_grant(&p, owner, ""), Grant{scope = ".", mask = SHARE_ALL})
    testing.expect_value(t, share_grant(&p, owner, "alpha").mask, CAP_ALL|CAP_GPU)
    // The network is of a folder, and full access does not open it there.
    testing.expect(t, set_preset(find_share(&p, "alpha"), "rwxn"))
    testing.expect_value(t, share_grant(&p, owner, "alpha").mask, CAP_ALL|CAP_GPU|CAP_NET)
    testing.expect_value(t, share_grant(&p, owner, "beta").mask, CAP_ALL|CAP_GPU)
}

@(test)
policy_full_access_keeps_the_rest :: proc(t: ^testing.T) {
    key: [32]byte = 7
    p, _ := parse_policy(POLICY_HEADER)
    append(&p.shares, new_share("work", "/work"))
    set_peer(&p, key)
    peer := &p.peers[0]
    set_screen(peer, .Watch)
    append(&p.rules, Rule{key, "work", CAP_READ})
    before := policy_text(&p)
    peer.full = true
    testing.expect_value(t, share_grant(&p, key, "").mask, SHARE_ALL)
    testing.expect_value(t, share_grant(&p, key, "work").mask, CAP_ALL|CAP_GPU)
    peer.full = false
    testing.expect_value(t, policy_text(&p), before)
    testing.expect_value(t, share_grant(&p, key, "").mask, CAP_VIEW)
    testing.expect_value(t, share_grant(&p, key, "work").mask, CAP_READ)
    // Less than control takes full access away too.
    for screen in Screen {
        peer.full = true
        set_screen(peer, screen)
        testing.expect_value(t, peer.full, screen == .Control)
    }
    set_peer(&p, key)
    testing.expect(t, len(p.rules) == 0 && p.peers[0].screen == .None)
}

@(test)
policy_screen_gives_nothing_else :: proc(t: ^testing.T) {
    key: [32]byte = 7
    masks := [Screen]u8{.None = 0, .Watch = CAP_VIEW, .Control = CAP_VIEW|CAP_CONTROL}
    names := screen_names
    for screen in Screen {
        text := fmt.tprintf("%speer\t%s\tguest\t%s\n", POLICY_HEADER, hex_key(key), names[screen])
        p, ok := parse_policy(text)
        testing.expect(t, ok)
        testing.expect_value(t, policy_text(&p), text)
        testing.expect_value(t, share_grant(&p, key, "").mask, masks[screen])
    }
    testing.expect(t, SCREEN_ALL & (CAP_ALL|CAP_GPU|CAP_NET) == 0)
    testing.expect(t, !valid_request("--view") && valid_request("--watch") && valid_request("--control") && valid_request("--pc"))
    share := new_share("work", "/work")
    testing.expect(t, !set_preset(&share, "rv") && !set_preset(&share, "rc"))
}

@(test)
desktop_operations_need_their_right :: proc(t: ^testing.T) {
    viewing := [][]byte{{2, byte(dw.Action.Info)}}
    for body in viewing { testing.expect_value(t, desktop_needs(.Desktop_Query, body), CAP_VIEW) }
    testing.expect_value(t, desktop_needs(.Desktop_Capture, nil), CAP_VIEW)
    testing.expect_value(t, desktop_needs(.Desktop_Stream, nil), CAP_VIEW)
    testing.expect_value(t, desktop_needs(.Desktop_Query, {2, byte(dw.Action.Clipboard_Get)}), CAP_CONTROL)
    testing.expect_value(t, desktop_needs(.Desktop_Query, nil), CAP_CONTROL)
    testing.expect_value(t, desktop_needs(.Desktop_Input, {2, byte(dw.Action.Info)}), CAP_CONTROL)
    testing.expect_value(t, desktop_needs(.Desktop_Control, nil), CAP_CONTROL)

    server := new(Server, context.temp_allocator)
    server.access, server.desktop_socket = .Run, "/x"
    link := new(Link, context.temp_allocator)
    allowed :: proc(server: ^Server, link: ^Link, rights: u8, needs: u8) -> bool {
        link.rights = rights
        return desktop_refusal(server, link, needs) == ""
    }
    // Without the marker only full access goes on.
    for old in ([]time.Tick{{}, time.tick_add(time.tick_now(), -MARKER_LIFE)}) {
        server.marker = old
        testing.expect(t, allowed(server, link, SHARE_ALL, CAP_VIEW) && allowed(server, link, SHARE_ALL, CAP_CONTROL))
        testing.expect(t, allowed(server, link, CAP_ALL|SCREEN_ALL, CAP_CONTROL), "a signed grant")
        link.rights = SCREEN_ALL
        testing.expect_value(t, desktop_refusal(server, link, CAP_VIEW), MARKER_GONE)
        testing.expect_value(t, desktop_refusal(server, link, CAP_CONTROL), MARKER_GONE)
    }
    server.marker = time.tick_now()
    testing.expect(t, allowed(server, link, CAP_VIEW, CAP_VIEW) && !allowed(server, link, CAP_VIEW, CAP_CONTROL))
    testing.expect(t, allowed(server, link, SCREEN_ALL, CAP_VIEW) && allowed(server, link, SCREEN_ALL, CAP_CONTROL))
    testing.expect(t, !allowed(server, link, CAP_ALL|CAP_GPU, CAP_VIEW) && !allowed(server, link, 0, CAP_VIEW))
    link.confined = true
    testing.expect(t, !allowed(server, link, SHARE_ALL, CAP_VIEW))
    link.confined = false
    server.access = .Write
    testing.expect(t, !allowed(server, link, SHARE_ALL, CAP_VIEW))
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
    set_peer(&p, key)
    append(&p.shares, new_share("project", dir))
    testing.expect(t, save_policy(file, &p))
    append(&p.rules, Rule{key, "project", CAP_READ})
    testing.expect(t, save_policy(file, &p))
    saved := policy_text(&p)
    append(&p.shares, new_share("project", dir))
    testing.expect(t, !save_policy(file, &p))
    restored, valid := load_policy(file)
    testing.expect(t, valid && restored.enabled)
    testing.expect_value(t, policy_text(&restored), saved)
    for bad in ([]string{"", "eco-policy-v1\n", saved[:len(saved)-1], policy_text(&p),
                       POLICY_HEADER+"share\ta\trelative\n", POLICY_HEADER+"peer\t00\tguest\tnone\n",
                       fmt.tprintf("%sgrant\t%s\tother\tr\n", saved, hex_key(key)),
                       fmt.tprintf("%speer\t%s\tfull\tnone\n", saved, hex_key(key)),
                       fmt.tprintf("%speer\t%s\tguest\n", POLICY_HEADER, hex_key(key)),
                       fmt.tprintf("%speer\t%s\tguest\tview\n", POLICY_HEADER, hex_key(key)),
                       fmt.tprintf("%speer\t%s\tguest\tnone\t0\n", POLICY_HEADER, hex_key(key)),
                       fmt.tprintf("%sshare\tb\t%s\x00bad\tr\n", saved, dir),
                       fmt.tprintf("%sshare\tproject\t%s\tr\npeer\t%s\tguest\tnone\ngrant\t%s\tproject\tv\n",
                                   POLICY_HEADER, dir, hex_key(key), hex_key(key)),
                       fmt.tprintf("%sgrant\t%s\tproject\tr\n", saved, hex_key(key))}) {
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
    for request in ([]string{"approve", "approve\t01234568\tfull", "approve\t01234567\tother",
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
    head := fmt.tprintf("%speer\t%s\tguest\tnone\n", POLICY_HEADER, key)
    line := fmt.tprintf("agents\t%s\tmac\t%s\tcodex,claude,agy\t\tusage\n", key, hex_key(self))
    text := fmt.tprintf("%s%s", head, line)
    p, ok := parse_policy(text)
    testing.expect(t, ok)
    if !ok { return }
    testing.expect_value(t, policy_text(&p), text)
    testing.expect_value(t, share_grant(&p, guest, ""), Grant{})
    testing.expect_value(t, p.peers[0].agents.providers, string(AGENT_PROVIDERS))
    // Full access and screen viewing neither include nor remove the agents.
    for role in ([]string{"full\tnone", "guest\twatch", "full\tcontrol"}) {
        combined := fmt.tprintf("%speer\t%s\t%s\n%s", POLICY_HEADER, key, role, line)
        q, accepted := parse_policy(combined)
        testing.expect(t, accepted && policy_text(&q) == combined)
    }
    // Pairing a device again starts from nothing.
    set_peer(&p, guest)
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
agent_record :: proc(t: ^testing.T) {
    guest, self: [32]byte = 1, 2
    key := hex_key(guest)
    start := fmt.tprintf("%speer\t%s\tguest\tnone\nagents\t%s\tmac\t%s\tcodex", POLICY_HEADER,key,key,hex_key(self))
    record := fmt.tprintf("%s\tmirai\tno-usage\n", start)
    p, ok := parse_policy(record)
    testing.expect(t, ok)
    if !ok { return }
    testing.expect_value(t,policy_text(&p),record)
    g := p.peers[0].agents
    testing.expect(t,g.no_usage && g.share == "mirai")
    previous := agent_fingerprint(g)
    g.share = "other"
    testing.expect(t,agent_fingerprint(g) != previous)
    g = p.peers[0].agents
    g.no_usage = false
    testing.expect(t,agent_fingerprint(g) != previous)
    for bad in ([]string{"","\t--pc\tusage","\twork\tshare","\twork","\twork\tusage\textra","\twork\t"}) {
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
    set_peer(&p, first)
    set_peer(&p, second)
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

@(test)
absolute_scope_boundaries :: proc(t: ^testing.T) {
    testing.expect(t, relative_under("/work", "/work") == ".")
    testing.expect(t, relative_under("/work", "/work/file") == "file")
    testing.expect(t, relative_under("/work", "/worker/file") == "")
    testing.expect(t, relative_under("/", "/file") == "file")
    testing.expect(t, has_parent_component("/work/../file") && !has_parent_component("/work/..file"))
}

@(test)
absolute_scope_system_alias :: proc(t: ^testing.T) {
    when ODIN_OS != .Windows {
        dir, err := os.make_directory_temp("", "eco-alias-*", context.temp_allocator)
        testing.expect(t, err == nil)
        defer _ = os.remove_all(dir)
        root := eco_root(strings.clone_to_cstring(dir, context.temp_allocator))
        testing.expect(t, root >= 0)
        defer close_fd(&root)
        physical, e := os.get_absolute_path(dir, context.temp_allocator)
        testing.expect(t, e == nil)
        testing.expect(t, scope_relative(root, "/tmp/share", physical) == ".")
        testing.expect(t, scope_relative(root, "/tmp/share/new", fmt.tprintf("%s/new", physical)) == "new")
        testing.expect(t, scope_relative(root, "/tmp/share2", fmt.tprintf("%s2", physical)) == "")
        // An in-share link must reach the no-follow walk, even when it points back inside.
        link := fmt.tprintf("%s/loop", physical)
        testing.expect(t, os.symlink(physical, link) == nil)
        suffix := scope_relative(root, "/tmp/share/loop/file", fmt.tprintf("%s/file", link))
        testing.expect(t, suffix == "loop/file")
        leaf: [256]byte
        testing.expect(t, parent_for(root, transmute([]byte)suffix, &leaf) == PATH_LINK_BLOCKED)
        testing.expect(t, scope_relative(root, fmt.tprintf("%s/file", link), physical) == "loop/file")
        when ODIN_OS == .Darwin {
            testing.expect(t, system_alias("/tmp/share/new") == "/private/tmp/share/new")
        }
    }
}
