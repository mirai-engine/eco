package tray

import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import s "vendor:sdl3"
import t "vendor:sdl3/ttf"
import eco ".."

@(test)
offers :: proc(t: ^testing.T) {
    o := OFFER_DEFAULT
    g, ok := offer_grant(&o)
    testing.expect(t, ok && g == {kind = .Agents, what = "codex,claude,agy", ttl = 7*24*3600} && offer_mask(g) == 0)
    o.agents, o.period = 1<<1, 0
    g, ok = offer_grant(&o)
    testing.expect(t, ok && g == {kind = .Agents, what = "claude", no_usage = true, ttl = 12*3600})
    testing.expect_value(t, invite_summary(g), "Claude Code in any folder   ·   for 12h")
    o.agents = 1<<OFFER_LIMITS
    _, ok = offer_grant(&o)
    testing.expect(t, !ok, "no agent")
    o.kind, o.period = .Share, 3
    _, ok = offer_grant(&o)
    testing.expect(t, !ok, "no folder")
    o.share, o.rights = "docs", 2
    g, ok = offer_grant(&o)
    testing.expect(t, ok && g == {kind = .Share, what = "docs", mask = eco.CAP_READ|eco.CAP_WRITE|eco.CAP_RUN})
    testing.expect_value(t, invite_summary(g), "Folder docs, read, write, run   ·   always")
    // The network and the GPU are for programs, and off until the owner turns them on.
    o.extras = eco.CAP_NET
    g, _ = offer_grant(&o)
    testing.expect_value(t, g.mask, eco.WORKSPACE_RIGHTS|eco.CAP_NET)
    o.rights = 1
    g, _ = offer_grant(&o)
    testing.expect_value(t, g.mask, eco.CAP_READ|eco.CAP_WRITE)
    o.kind = .Workspace
    g, ok = offer_grant(&o)
    testing.expect(t, ok && g == {kind = .Workspace, mask = eco.WORKSPACE_RIGHTS|eco.CAP_NET} && offer_mask(g) == g.mask)
    testing.expect_value(t, invite_summary(g), "Sandbox workspace, read, write, run, network   ·   always")
    o.extras = 0
    g, _ = offer_grant(&o)
    testing.expect_value(t, g.mask, eco.WORKSPACE_RIGHTS)
    o.kind = .Full
    g, ok = offer_grant(&o)
    testing.expect(t, ok && g == {kind = .Full} && offer_mask(g) == eco.SHARE_ALL)
    testing.expect_value(t, one_line("  eco-invite-1:ab\r\ncd\n"), "eco-invite-1:abcd")
}

// The real pages on a window that nobody sees. A press only finds what is on screen.
@(private = "file")
Bench :: struct {
    t: ^testing.T,
    app: ^App,
    home: string,
    shots: int,
}

@(private = "file")
open_bench :: proc(b: ^Bench, t: ^testing.T, base, name: string) -> bool {
    b.t, b.home = t, fmt.tprintf("%s/%s", base, name)
    if os.make_directory(b.home, {.Read_User, .Write_User, .Execute_User}) != nil { return false }
    enter(b)
    socket, err := net.make_bound_udp_socket(net.IP4_Loopback, 0)
    if err != nil { return false }
    ep, _ := net.bound_endpoint(socket)
    net.close(socket)
    conf := fmt.tprintf("listen_addr=127.0.0.1:%d\nroot_path=%s\naccess_mode=read\nagent_command=claude\nterminal_command=true\n", ep.port, b.home)
    if !eco.save_private(fmt.tprintf("%s/tray.conf", b.home), transmute([]byte)conf) { return false }
    b.app = new(App)
    a := b.app
    a.home, a.rights, a.visible, a.page = b.home, 1, true, .Devices
    if !init_config(a) || !s.CreateWindowAndRenderer("Eco", 820, 680, {.HIDDEN}, &a.window, &a.renderer) { return false }
    a.window_scale, a.engine = 1, t_engine(a)
    return a.engine != nil && open_fonts(a) && init_icon(a)
}

@(private = "file")
t_engine :: proc(a: ^App) -> ^t.TextEngine { return t.CreateRendererTextEngine(a.renderer) }

// Both computers live in this process, and Eco finds its folder by the environment.
@(private = "file")
enter :: proc(b: ^Bench) { _ = os.set_env("ECO_HOME", b.home); _ = os.set_env("HOME", b.home) }

@(private = "file")
step :: proc(b: ^Bench) {
    a, now := b.app, s.GetTicks()
    enter(b)
    watch_children(a)
    poll_task(a)
    poll_control(a, now)
    load_data(a)
    a.status, _ = parse_status(a.control.last)
    draw(a)
}

@(private = "file")
settle :: proc(b: ^Bench, done: proc(a: ^App) -> bool, loc := #caller_location) -> bool {
    for start := time.tick_now(); time.tick_since(start) < 15*time.Second; {
        time.sleep(20*time.Millisecond)
        step(b)
        if done(b.app) { return true }
    }
    testing.expectf(b.t, false, "nothing happened: %q %q", b.app.message, b.app.result, loc = loc)
    return false
}

// Set ECO_TRAY_SHOTS to a folder to look at the pages.
@(private = "file")
shoot :: proc(b: ^Bench, name: string) {
    folder := eco.env("ECO_TRAY_SHOTS")
    if folder == "" { return }
    b.app.scroll = 0
    for part in 0..<3 {
        step(b)
        if b.app.canvas != nil { _ = s.SetRenderTarget(b.app.renderer, b.app.canvas) }
        if surface := s.RenderReadPixels(b.app.renderer, nil); surface != nil {
            _ = s.SaveBMP(surface, z(fmt.tprintf("%s/%s-%d.bmp", folder, name, part)))
            s.DestroySurface(surface)
        }
        _ = s.SetRenderTarget(b.app.renderer, nil)
        if b.app.scroll >= b.app.bottom { break }
        b.app.scroll = min(b.app.bottom, b.app.scroll+520)
    }
    b.app.scroll = 0
}

@(private = "file")
press :: proc(b: ^Bench, kind: Action, index := 0, key := "", loc := #caller_location) -> bool {
    a := b.app
    for a.scroll = 0; ; a.scroll = min(a.bottom, a.scroll+300) {
        step(b)
        for hit in a.hits {
            i := hit.intent
            if i.kind == kind && i.index == index && (key == "" || i.key == key) { dispatch(a, i); return true }
        }
        if a.scroll >= a.bottom { break }
    }
    testing.expectf(b.t, false, "%v is not on the page", kind, loc = loc)
    return false
}

@(private = "file")
shown :: proc(a: ^App, kind: Action) -> bool {
    for hit in a.hits { if hit.intent.kind == kind { return true } }
    return false
}

@(private = "file")
close_bench :: proc(b: ^Bench) {
    if b.app == nil { return }
    enter(b)
    stop(&b.app.task.process)
    stop(&b.app.asking.process)
    stop_server(b.app)
    for k, v in b.app.remote_cache { delete(k); delete(v.text) }
    delete(b.app.remote_cache)
    destroy_icon(&b.app.icon)
    for font in b.app.fonts { t.CloseFont(font) }
    t.DestroyRendererTextEngine(b.app.engine)
    s.DestroyRenderer(b.app.renderer)
    s.DestroyWindow(b.app.window)
}

@(private = "file")
bench_mu: sync.Mutex

@(test)
a_friend_joins_with_one_paste :: proc(t_: ^testing.T) {
    sync.mutex_guard(&bench_mu)
    if !os.exists(eco.sibling("eco")) { fmt.println("bin/eco is missing, so this ran no invite"); return }
    base, e := os.make_directory_temp("/tmp" when ODIN_OS != .Windows else "", "eco-ui-*", context.allocator)
    testing.expect(t_, e == nil)
    if e != nil { return }
    defer _ = os.remove_all(base)
    for name in ([]string{"ECO_KEY", "ECO_POLICY", "ECO_RELAY", "ECO_RELAY_PEER", "ECO_CONTROL_SOCKET", "ECO_PEER"}) { _ = os.unset_env(name) }
    _ = s.SetHint(s.HINT_VIDEO_DRIVER, "dummy")
    _ = s.SetHint(s.HINT_RENDER_DRIVER, "software")
    testing.expect(t_, s.Init({.VIDEO}) && t.Init(), string(s.GetError()))
    owner, friend: Bench
    defer { close_bench(&owner); close_bench(&friend); t.Quit(); s.Quit() }
    if !testing.expect(t_, open_bench(&owner, t_, base, "casa"), string(s.GetError())) { return }

    // The owner chooses, creates and copies.
    _ = os.set_env("HOSTNAME", "casa")
    start_server(owner.app)
    if !settle(&owner, proc(a: ^App) -> bool { return a.status.mode != "" }) { return }
    if !press(&owner, .Invite) { return }
    shoot(&owner, "1-invite")
    press(&owner, .OfferKind, 3)
    shoot(&owner, "2-invite-full")
    press(&owner, .CreateInvite)
    testing.expect(t_, owner.app.confirm == .Invite && open_invites(owner.app) == 0, "full access takes a second press")
    shoot(&owner, "3-invite-confirm")
    press(&owner, .OfferKind, 2)
    shoot(&owner, "4-invite-folder")
    step(&owner)
    testing.expect(t_, !shown(owner.app, .CreateInvite), "no folder was chosen")
    press(&owner, .OfferKind, 0)
    press(&owner, .OfferAgent, 2)
    press(&owner, .OfferPeriod, 3)
    replace(&owner.app.offer.name, "tomas")
    press(&owner, .CreateInvite)
    step(&owner)
    code := strings.clone(owner.app.invite_code, context.temp_allocator)
    clip := s.GetClipboardText()
    testing.expect_value(t_, string(cstring(clip)), code)
    testing.expect(t_, eco.is_unattended(code) && open_invites(owner.app) == 1)
    shoot(&owner, "5-invite-copied")
    // Another one, that is taken back.
    press(&owner, .CreateInvite)
    step(&owner)
    newest := eco.invite_id(&owner.app.invites[1])
    press(&owner, .RevokeInvite, key = newest)
    step(&owner)
    testing.expect(t_, open_invites(owner.app) == 1)
    press(&owner, .Page, int(Page.Devices))
    shoot(&owner, "6-devices")
    testing.expect(t_, owner.app.invite_code == "")

    // The friend pastes. This computer never ran Eco.
    if !testing.expect(t_, open_bench(&friend, t_, base, "mac")) { return }
    _ = os.set_env("HOSTNAME", "mac")
    start_server(friend.app)
    if !settle(&friend, proc(a: ^App) -> bool { return a.status.mode != "" }) { return }
    press(&friend, .New)
    press(&friend, .PairMode, 1)
    replace(&friend.app.invite_input, code[:80])
    shoot(&friend, "7-incomplete")
    press(&friend, .Join)
    testing.expect(t_, friend.app.task.process == nil && strings.has_prefix(friend.app.message, "That invite is not complete"))
    _ = s.SetClipboardText(z(fmt.tprintf(" %s\n", code)))
    press(&friend, .PasteCode)
    testing.expect_value(t_, friend.app.invite_input, code)
    shoot(&friend, "8-enter-code")
    press(&friend, .Join)
    testing.expect(t_, friend.app.invite_input == "" && friend.app.task.kind == .Redeem)
    if !settle(&friend, proc(a: ^App) -> bool { return a.host != "" || a.task.process == nil }) { return }
    step(&friend)
    testing.expectf(t_, friend.app.host == "casa" && friend.app.joined == "casa", "%q %q", friend.app.message, friend.app.result)
    shoot(&friend, "9-joined")
    step(&friend)
    testing.expect(t_, shown(friend.app, .T3Add), "one press adds the agents to T3 Code")

    step(&owner)
    testing.expect(t_, open_invites(owner.app) == 0 && len(owner.app.peers) == 1)
    if len(owner.app.peers) != 1 { return }
    peer := &owner.app.peers[0]
    testing.expect(t_, eco.trust_label(peer) == "tomas" && access_summary(owner.app, peer) == "Agents")
    grant := owner.app.policy.peers[0].agents
    testing.expect(t_, grant.providers == "codex,claude" && grant.share == "" && grant.expiry == 0 && !grant.no_usage)

    // Any folder is a choice of its own on the page of a device.
    key := eco.hex_key(peer.key)
    press(&owner, .Select, key = key)
    press(&owner, .RevokeAgents, key = key)
    press(&owner, .ConfirmAgents, key = key)
    shoot(&owner, "10-device-agents")
    press(&owner, .ManualFolder, 1)
    replace(&owner.app.manual_share, "docs")
    press(&owner, .ManualFolder, 0)
    testing.expect(t_, owner.app.confirm == .Agents && owner.app.manual_share == "")
    press(&owner, .AllowAgents, key = key)
    step(&owner)
    testing.expect(t_, owner.app.policy.peers[0].agents.share == "" && owner.app.policy.peers[0].agents.providers == eco.AGENT_PROVIDERS)

    // A workspace takes no folder of the owner. The same friend gets it, and it goes with its files.
    press(&owner, .Page, int(Page.Devices))
    press(&owner, .Invite)
    press(&owner, .OfferKind, 1)
    shoot(&owner, "12-invite-workspace")
    press(&owner, .OfferExtra, 6)
    shoot(&owner, "13-invite-network")
    press(&owner, .CreateInvite)
    step(&owner)
    testing.expect_value(t_, open_invites(owner.app), 1)
    if !settle(&owner, proc(a: ^App) -> bool { return a.status.mode == "Run" }) { return }
    enter(&friend)
    replace(&friend.app.invite_input, owner.app.invite_code)
    dispatch(friend.app, {kind = .Join})
    if !settle(&friend, proc(a: ^App) -> bool { return a.task.process == nil }) { return }
    testing.expectf(t_, strings.has_prefix(friend.app.result, "You have your own folder there, workspace-"), "%q", friend.app.result)
    step(&owner)
    testing.expect(t_, len(owner.app.policy.shares) == 1 && len(owner.app.policy.rules) == 1)
    if len(owner.app.policy.shares) != 1 { return }
    share := owner.app.policy.shares[0]
    folder := strings.clone(share.path, context.temp_allocator)
    testing.expect(t_, share.workspace && share.mask == eco.WORKSPACE_RIGHTS|eco.CAP_NET && os.is_directory(folder))
    testing.expect(t_, os.write_entire_file(fmt.tprintf("%s/file", folder), "x") == nil)
    press(&owner, .Page, int(Page.Shares))
    shoot(&owner, "14-folders")
    press(&owner, .Select)
    step(&owner)
    for hit in owner.app.hits { testing.expect(t_, hit.intent.kind != .Right || hit.intent.index != 3, "no tunnel out of a workspace") }
    shoot(&owner, "15-workspace")
    press(&owner, .Remove)
    testing.expect(t_, owner.app.confirm == .Workspace && os.exists(folder), "its files take a second press")
    shoot(&owner, "16-workspace-delete")
    press(&owner, .Remove)
    if !settle(&owner, proc(a: ^App) -> bool { return a.task.process == nil }) { return }
    step(&owner)
    testing.expect(t_, owner.app.message == "Workspace deleted" && !os.exists(folder) && len(owner.app.policy.shares) == 0)

    // The coordinator is set here too.
    press(&owner, .Page, int(Page.Server))
    press(&owner, .Settings)
    replace(&owner.app.draft_relay, "nonsense")
    press(&owner, .SaveRelay)
    testing.expect(t_, strings.has_prefix(owner.app.message, "Action failed"))
    replace(&owner.app.draft_relay, fmt.tprintf("127.0.0.1:9 %s", key))
    shoot(&owner, "11-advanced")
    press(&owner, .SaveRelay)
    step(&owner)
    testing.expect_value(t_, relay_text(owner.app.relay), fmt.tprintf("127.0.0.1:9 %s", key))
}

@(test)
ui_cleanup_and_folder_assignment :: proc(t_: ^testing.T) {
    sync.mutex_guard(&bench_mu)
    if !os.exists(eco.sibling("eco")) { return }
    base, e := os.make_directory_temp("/tmp" when ODIN_OS != .Windows else "", "eco-ui-clean-*", context.allocator)
    testing.expect(t_, e == nil)
    if e != nil { return }
    defer _ = os.remove_all(base)
    for name in ([]string{"ECO_KEY", "ECO_POLICY", "ECO_RELAY", "ECO_RELAY_PEER", "ECO_CONTROL_SOCKET", "ECO_PEER"}) { _ = os.unset_env(name) }
    _ = s.SetHint(s.HINT_VIDEO_DRIVER, "dummy")
    _ = s.SetHint(s.HINT_RENDER_DRIVER, "software")
    testing.expect(t_, s.Init({.VIDEO}) && t.Init(), string(s.GetError()))
    b: Bench
    defer { close_bench(&b); t.Quit(); s.Quit() }
    if !testing.expect(t_, open_bench(&b, t_, base, "host"), string(s.GetError())) { return }

    // Seed realistic folders and devices in this isolated ECO_HOME.
    mirai_dir := fmt.tprintf("%s/mirai", base)
    docs_dir  := fmt.tprintf("%s/docs", base)
    assets_dir := fmt.tprintf("%s/assets", base)
    for d in ([]string{mirai_dir, docs_dir, assets_dir}) {
        _ = os.make_directory(d, {.Read_User, .Write_User, .Execute_User})
    }
    start_server(b.app)
    if !settle(&b, proc(a: ^App) -> bool { return a.status.mode != "" }) { return }
    // Raise limit to Everything so permissions render cleanly without forced warnings, then test UI.
    b.app.cfg.mode = "run"
    _ = save_config(b.app.config_path, b.app.cfg)
    stop_server(b.app)
    start_server(b.app)
    if !settle(&b, proc(a: ^App) -> bool { return a.status.mode == "Run" }) { return }

    k_studio := "1111111111111111111111111111111111111111111111111111111111111111"
    k_mac    := "2222222222222222222222222222222222222222222222222222222222222222"
    k_guest  := "3333333333333333333333333333333333333333333333333333333333333333"

    testing.expect(t_, eco.trust_cli({"add", b.app.clients, k_studio, "studio"}) == 0)
    testing.expect(t_, eco.trust_cli({"add", b.app.clients, k_mac, "macbook"}) == 0)
    testing.expect(t_, eco.trust_cli({"add", b.app.clients, k_guest, "guest-laptop"}) == 0)
    testing.expect(t_, eco.trust_cli({"add", eco.servers_path(), k_studio, "192.168.1.20:8443"}) == 0)
    testing.expect(t_, eco.trust_cli({"add", eco.servers_path(), k_mac, "192.168.1.42:8443"}) == 0)
    testing.expect(t_, eco.host_cli({"add", "studio", "192.168.1.20:8443"}) == 0)
    testing.expect(t_, eco.host_cli({"add", "macbook", "192.168.1.42:8443"}) == 0)
    testing.expect(t_, eco.host_cli({"add", "office-pc", "192.168.1.88:8443"}) == 0)
    testing.expect(t_, eco.use_cli({"--default", "studio"}) == 0)
    // Simulate background-probed remote permissions for studio and macbook; office-pc stays unprobed.
    set_remote_cache(b.app, "studio", "--pc\trwxtvg\t0\n--limit\tRun\t0\n", max(u64))
    set_remote_cache(b.app, "macbook", "work\trw\t0\n--agents\tcodex,claude\t0\t\n--limit\tRun\t0\n", max(u64))

    testing.expect(t_, eco.policy_cli({"share", "add", "mirai", mirai_dir}) == 0)
    testing.expect(t_, eco.policy_cli({"share", "preset", "mirai", "rw", "0"}) == 0)
    testing.expect(t_, eco.policy_cli({"share", "add", "docs", docs_dir}) == 0)
    testing.expect(t_, eco.policy_cli({"share", "add", "assets", assets_dir}) == 0)

    testing.expect(t_, eco.policy_cli({"access", "set", k_studio, "trusted"}) == 0)
    testing.expect(t_, eco.policy_cli({"access", "set", k_mac, "guest"}) == 0)
    testing.expect(t_, eco.policy_cli({"access", "view", k_mac, "allow"}) == 0)
    testing.expect(t_, eco.policy_cli({"access", "grant", k_mac, "mirai", "rw"}) == 0)
    testing.expect(t_, eco.agent_admin("macbook", {"allow", "--for", "always"}, k_mac, "") == 0)
    testing.expect(t_, eco.policy_cli({"access", "set", k_guest, "guest"}) == 0)
    testing.expect(t_, eco.policy_cli({"access", "grant", k_guest, "docs", "r"}) == 0)

    // Default landing view is Devices.
    testing.expect(t_, b.app.page == .Devices, "Devices is default landing tab")

    // Settings view (gear icon): no Allow connections toggle, no duplicate device list, Advanced starts collapsed.
    press(&b, .Page, int(Page.Server))
    step(&b)
    testing.expect(t_, !b.app.settings, "Advanced starts collapsed")
    testing.expect(t_, !shown(b.app, .Select), "Settings must not duplicate device list")
    testing.expect(t_, shown(b.app, .Settings), "Advanced header is shown")
    testing.expect(t_, !shown(b.app, .Mode) && !shown(b.app, .SaveRelay), "Advanced body hidden when collapsed")
    shoot(&b, "settings-collapsed")

    // Expand Advanced cleanly inline.
    press(&b, .Settings)
    step(&b)
    testing.expect(t_, b.app.settings, "Advanced expands")
    testing.expect(t_, shown(b.app, .Save) && shown(b.app, .Mode) && shown(b.app, .SaveRelay), "Advanced controls visible")
    shoot(&b, "settings-expanded")

    // Collapse Advanced cleanly again.
    press(&b, .Settings)
    step(&b)
    testing.expect(t_, !b.app.settings && !shown(b.app, .Mode), "Advanced collapses cleanly")

    // Folders tab.
    press(&b, .Page, int(Page.Shares))
    step(&b)
    shoot(&b, "folders")

    // Devices tab (directional table: Device | On this PC | On their PC).
    press(&b, .Page, int(Page.Devices))
    step(&b)
    studio_b, _ := remote_badges(b.app, b.app.hosts[0])
    mac_b, _ := remote_badges(b.app, b.app.hosts[1])
    office_b, _ := remote_badges(b.app, b.app.hosts[2])
    testing.expect(t_, len(studio_b) == 1 && studio_b[0].label == "Full", "studio remote Full badge")
    testing.expect(t_, len(mac_b) == 2 && mac_b[0].label == "work" && mac_b[1].label == "Agents", "macbook remote folder + agents")
    testing.expect(t_, len(office_b) == 1 && office_b[0].label == "Ready", "unprobed outbound host shows Ready")
    shoot(&b, "devices-list")

    // Host overview view (two-way device).
    press(&b, .Host, key = "macbook")
    step(&b)
    shoot(&b, "device-host-overview")

    // Device permissions & folder assignment view.
    press(&b, .Select, key = k_mac)
    step(&b)
    testing.expect(t_, shown(b.app, .QuickGrant), "Unassigned folders have quick-assign toggle")
    testing.expect(t_, shown(b.app, .Revoke), "Assigned folders have quick-unassign toggle")
    shoot(&b, "device-detail-folders")

    // Toggle docs ON via QuickGrant, verify assigned, then toggle OFF via Revoke.
    mac_pub, _ := eco.parse_peer(k_mac)
    testing.expect(t_, eco.rule_index(&b.app.policy, mac_pub, "docs") < 0)
    dispatch(b.app, {kind = .QuickGrant, key = k_mac, value = "docs"})
    step(&b)
    testing.expect(t_, eco.rule_index(&b.app.policy, mac_pub, "docs") >= 0, "QuickGrant assigned docs")
    dispatch(b.app, {kind = .Revoke, key = k_mac, value = "docs"})
    step(&b)
    testing.expect(t_, eco.rule_index(&b.app.policy, mac_pub, "docs") < 0, "Revoke unassigned docs")
}
