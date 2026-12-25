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
    o := Offer{agents = 7 | LIMITS, life = 1}
    g, ok := offer_grant(&o)
    testing.expect(t, ok && g == {kind = .Agents, what = "codex,claude,agy"})
    o.agents = 1<<1
    g, ok = offer_grant(&o)
    testing.expect(t, ok && g == {kind = .Agents, what = "claude", no_usage = true})
    testing.expect_value(t, invite_summary(g), "Claude Code")
    o.agents = LIMITS
    _, ok = offer_grant(&o)
    testing.expect(t, !ok, "no agent")
    o.kind = .Share
    _, ok = offer_grant(&o)
    testing.expect(t, !ok, "no folder")
    o.share, o.rights = "docs", 2
    g, ok = offer_grant(&o)
    testing.expect(t, ok && g == {kind = .Share, what = "docs", mask = eco.CAP_READ|eco.CAP_WRITE|eco.CAP_RUN})
    testing.expect_value(t, invite_summary(g), "docs, run")
    // The network is for programs, and off until the owner turns it on.
    o.network = true
    g, _ = offer_grant(&o)
    testing.expect_value(t, g.mask, eco.WORKSPACE_RIGHTS|eco.CAP_NET)
    o.rights = 1
    g, _ = offer_grant(&o)
    testing.expect_value(t, g.mask, eco.CAP_READ|eco.CAP_WRITE)
    o.kind = .Workspace
    g, ok = offer_grant(&o)
    testing.expect(t, ok && g == {kind = .Workspace, mask = eco.WORKSPACE_RIGHTS|eco.CAP_NET})
    testing.expect_value(t, invite_summary(g), "A new empty folder")
    o.network = false
    g, _ = offer_grant(&o)
    testing.expect_value(t, g.mask, eco.WORKSPACE_RIGHTS)
    o.kind = .Full
    g, ok = offer_grant(&o)
    testing.expect(t, ok && g == {kind = .Full})
    testing.expect_value(t, one_line("  eco-invite-1:ab\r\ncd\n"), "eco-invite-1:abcd")
}

// The real pages on a window that nobody sees. A press only finds what is on screen.
@(private = "file")
Bench :: struct {
    t: ^testing.T,
    app: ^App,
    home: string,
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
    conf := fmt.tprintf("listen_addr=127.0.0.1:%d\nroot_path=%s\nterminal_command=true\n", ep.port, b.home)
    if !eco.save_private(fmt.tprintf("%s/tray.conf", b.home), transmute([]byte)conf) { return false }
    b.app = new(App)
    a := b.app
    a.home, a.visible, a.agent_mask = b.home, true, 7
    if !init_config(a) || !s.CreateWindowAndRenderer("Eco", 600, 500, {.HIDDEN}, &a.window, &a.renderer) { return false }
    if !open_pane(&a.pane) || !measure(&a.pane) || !init_icon(a) { return false }
    open_floating(a)
    return a.marker_ok && a.popup.window != nil
}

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
    draw_floating(a, now)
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

@(private = "file")
idle :: proc(a: ^App) -> bool { return a.control.fd < 0 && a.control.waiting == "" && !a.control.action }

// Set ECO_TRAY_SHOTS to a folder to look at the pages.
@(private = "file")
shoot :: proc(b: ^Bench, name: string) {
    folder := eco.env("ECO_TRAY_SHOTS")
    if folder == "" { return }
    step(b)
    if surface := s.RenderReadPixels(b.app.renderer, nil); surface != nil {
        _ = s.SaveBMP(surface, z(fmt.tprintf("%s/%s.bmp", folder, name)))
        s.DestroySurface(surface)
    }
}

@(private = "file")
press :: proc(b: ^Bench, kind: Action, index := 0, key := "", value := "", loc := #caller_location) -> bool {
    a := b.app
    for a.scroll = 0; ; a.scroll = min(a.bottom, a.scroll+300) {
        step(b)
        for hit in a.hits {
            i := hit.intent
            if i.kind == kind && i.index == index && (key == "" || i.key == key) && (value == "" || i.value == value) { dispatch(a, i); step(b); a.confirm_since = 0; return true }
        }
        if a.scroll >= a.bottom { break }
    }
    testing.expectf(b.t, false, "%v %s is not on the page", kind, value, loc = loc)
    return false
}

@(private = "file")
shown :: proc(p: ^Pane, kind: Action) -> bool {
    for hit in p.hits { if hit.intent.kind == kind { return true } }
    return false
}

@(private = "file")
close_bench :: proc(b: ^Bench) {
    if b.app == nil { return }
    enter(b)
    for task in ([]^Task{&b.app.task, &b.app.ask, &b.app.asking}) { stop(&task.process) }
    stop_server(b.app)
    destroy_icon(&b.app.icon)
    close_floating(b.app)
    close_pane(&b.app.pane)
}

@(private = "file")
bench_mu: sync.Mutex

@(private = "file")
open_folder :: proc(t_: ^testing.T, name: string) -> (base: string, ok: bool) {
    if !os.exists(eco.sibling("eco")) { fmt.println("bin/eco is missing, so this opened no page"); return }
    e: os.Error
    base, e = os.make_directory_temp("/tmp" when ODIN_OS != .Windows else "", name, context.allocator)
    if !testing.expect(t_, e == nil) { return }
    for name in ([]string{"ECO_KEY", "ECO_POLICY", "ECO_RELAY", "ECO_RELAY_PEER", "ECO_CONTROL_SOCKET", "ECO_PEER", "T3CODE_HOME"}) { _ = os.unset_env(name) }
    _ = s.SetHint(s.HINT_VIDEO_DRIVER, "dummy")
    _ = s.SetHint(s.HINT_RENDER_DRIVER, "software")
    testing.expect(t_, s.Init({.VIDEO}) && t.Init(), string(s.GetError()))
    return base, true
}

@(private = "file")
serving :: proc(a: ^App) -> bool { return a.status.mode != "" }

@(test)
a_friend_joins_with_one_paste :: proc(t_: ^testing.T) {
    sync.mutex_guard(&bench_mu)
    base, opened := open_folder(t_, "eco-ui-*")
    if !opened { return }
    defer _ = os.remove_all(base)
    owner, friend: Bench
    defer { close_bench(&owner); close_bench(&friend); t.Quit(); s.Quit() }
    if !testing.expect(t_, open_bench(&owner, t_, base, "casa"), string(s.GetError())) { return }

    // The owner chooses, creates and copies.
    _ = os.set_env("HOSTNAME", "casa")
    start_server(owner.app)
    if !settle(&owner, serving) { return }
    if !press(&owner, .Page, int(Page.Invite)) { return }
    press(&owner, .OfferKind, 3)
    press(&owner, .CreateInvite)
    testing.expect(t_, owner.app.confirm == .Invite && open_invites(owner.app) == 0, "full access takes a second press")
    press(&owner, .OfferKind, 2)
    testing.expect(t_, owner.app.confirm == .None && !shown(owner.app, .CreateInvite), "no folder was chosen")
    press(&owner, .OfferKind, 0)
    press(&owner, .OfferAgent, 2)
    replace(&owner.app.offer.name, "tomas")
    press(&owner, .CreateInvite)
    code := strings.clone(owner.app.invite_code, context.temp_allocator)
    clip := s.GetClipboardText()
    testing.expect_value(t_, string(cstring(clip)), code)
    testing.expect(t_, eco.is_unattended(code) && open_invites(owner.app) == 1)
    shoot(&owner, "invite-copied")
    // Another one, that is taken back.
    press(&owner, .CreateInvite)
    newest := strings.clone(eco.invite_id(&owner.app.invites[1]), context.temp_allocator)
    press(&owner, .RevokeInvite, key = newest)
    testing.expect(t_, open_invites(owner.app) == 1)
    press(&owner, .Page, int(Page.Devices))
    testing.expect(t_, owner.app.invite_code == "")

    // Opening Pair and polling status do not create a code. Only the button does.
    press(&owner, .Page, int(Page.Pair))
    owner.app.control.next = 0
    if !settle(&owner, idle) { return }
    testing.expect(t_, owner.app.status.invitation == "" && !owner.app.creating_code && shown(owner.app, .Invitation))
    if !press(&owner, .Invitation) { return }
    if !settle(&owner, proc(a: ^App) -> bool { return a.status.invitation != "" }) { return }
    short := strings.clone(owner.app.status.invitation, context.temp_allocator)
    testing.expect(t_, !shown(owner.app, .Invitation) && shown(owner.app, .Copy))
    shoot(&owner, "pair-code")
    press(&owner, .Page)
    press(&owner, .Page, int(Page.Pair))
    testing.expect_value(t_, owner.app.status.invitation, short)
    press(&owner, .Page)

    // The friend pastes without ever creating a code on this computer.
    if !testing.expect(t_, open_bench(&friend, t_, base, "mac")) { return }
    _ = os.set_env("HOSTNAME", "mac")
    start_server(friend.app)
    if !settle(&friend, serving) { return }
    press(&friend, .Page, int(Page.Pair))
    testing.expect(t_, friend.app.focus == &friend.app.invite_input && shown(friend.app, .Invitation))
    shoot(&friend, "pair")
    replace(&friend.app.invite_input, code[:80])
    press(&friend, .Join)
    testing.expect(t_, friend.app.task.process == nil, "part of an invite does nothing")
    _ = s.SetClipboardText(z(fmt.tprintf(" %s\n", code)))
    replace(&friend.app.result, "Code not found")
    press(&friend, .PasteCode)
    testing.expect_value(t_, friend.app.invite_input, code)
    testing.expect(t_, friend.app.result == "" && friend.app.focus == &friend.app.invite_input)
    shoot(&friend, "enter-code")
    press(&friend, .Join)
    testing.expect(t_, friend.app.invite_input == "" && friend.app.task.kind == .Redeem)
    if !settle(&friend, proc(a: ^App) -> bool { return a.task.process == nil }) { return }
    testing.expectf(t_, friend.app.page == .Device && page_host(friend.app) == "casa", "%q %q", friend.app.message, friend.app.result)
    testing.expect_value(t_, friend.app.status.invitation, "")
    set_remote(friend.app, "casa", "--agents\tcodex,claude\t\n", "", true, max(u64))
    step(&friend)
    testing.expect(t_, shown(friend.app, .Copy) && !shown(friend.app, .T3Add), "without T3 Code there is the command")
    _ = os.make_directory_all(fmt.tprintf("%s/.t3/userdata", friend.home))
    step(&friend)
    testing.expect(t_, shown(friend.app, .T3Add), "one press adds the accounts to T3 Code")

    step(&owner)
    testing.expect(t_, open_invites(owner.app) == 0 && len(owner.app.devices) == 1)
    if len(owner.app.devices) != 1 { return }
    key := strings.clone(owner.app.devices[0].key, context.temp_allocator)
    testing.expect_value(t_, owner.app.devices[0].name, "tomas")
    grant := device_access(owner.app, key).agents
    testing.expect(t_, grant.providers == "codex,claude" && grant.share == "" && grant.no_usage)

    // The accounts are one switch, and each provider a choice under it.
    press(&owner, .Device, key = key)
    press(&owner, .Provider, 0)
    testing.expect_value(t_, device_access(owner.app, key).agents.providers, "claude")
    press(&owner, .Accounts, 0)
    testing.expect(t_, device_access(owner.app, key).agents == {} && !shown(owner.app, .Provider))
    press(&owner, .Accounts, 1)
    testing.expect_value(t_, device_access(owner.app, key).agents.providers, eco.AGENT_PROVIDERS)
    testing.expect(t_, device_access(owner.app, key).agents.no_usage, "the limits are shared only when the owner says so")

    // An empty folder of its own. It goes with its files.
    press(&owner, .Page)
    press(&owner, .Page, int(Page.Invite))
    press(&owner, .OfferKind, 1)
    press(&owner, .OfferNetwork)
    press(&owner, .CreateInvite)
    testing.expect_value(t_, open_invites(owner.app), 1)
    enter(&friend)
    replace(&friend.app.invite_input, owner.app.invite_code)
    dispatch(friend.app, {kind = .Join})
    if !settle(&friend, proc(a: ^App) -> bool { return a.task.process == nil }) { return }
    step(&owner)
    if !testing.expect(t_, len(owner.app.policy.shares) == 1 && len(owner.app.policy.rules) == 1) { return }
    share := owner.app.policy.shares[0]
    folder := strings.clone(share.path, context.temp_allocator)
    testing.expect(t_, share.workspace && share.mask == eco.WORKSPACE_RIGHTS|eco.CAP_NET && os.is_directory(folder))
    testing.expect(t_, os.write_entire_file(fmt.tprintf("%s/file", folder), "x") == nil)
    press(&owner, .Page)
    press(&owner, .Device, key = key)
    press(&owner, .Confirm, int(Confirm.Workspace))
    testing.expect(t_, os.exists(folder), "its files take a second press")
    shoot(&owner, "workspace-remove")
    press(&owner, .DropShare)
    if !settle(&owner, proc(a: ^App) -> bool { return a.task.process == nil }) { return }
    step(&owner)
    testing.expect(t_, !os.exists(folder) && len(owner.app.policy.shares) == 0)

    // Eco comes with a coordinator. The owner may use another, or none.
    press(&owner, .Page)
    press(&owner, .Page, int(Page.Settings))
    testing.expect(t_, !shown(owner.app, .Save) && has_coordinator(owner.app))
    press(&owner, .Advanced)
    testing.expect(t_, owner.app.draft_coordinator == .Eco)
    shoot(&owner, "settings-eco")
    press(&owner, .Coordinator, int(Coordinator.Own))
    replace(&owner.app.draft_relay, "nonsense")
    shoot(&owner, "settings-own")
    press(&owner, .Save)
    testing.expect(t_, owner.app.invalid_coordinator && owner.app.focus == &owner.app.draft_relay && owner.app.server != nil)
    replace(&owner.app.draft_relay, fmt.tprintf("127.0.0.1:9 %s", key))
    press(&owner, .Save)
    testing.expect_value(t_, relay_text(owner.app.relay), fmt.tprintf("127.0.0.1:9 %s", key))
    press(&owner, .Advanced)
    press(&owner, .Coordinator, int(Coordinator.Off))
    shoot(&owner, "settings-off")
    press(&owner, .Save)
    testing.expect(t_, !has_coordinator(owner.app))
    press(&owner, .Page)
    press(&owner, .Page, int(Page.Invite))
    testing.expect_value(t_, owner.app.message, "")
    shoot(&owner, "invite-off")
    press(&owner, .Page)
    press(&owner, .Page, int(Page.Settings))
    press(&owner, .Advanced)
    press(&owner, .Coordinator, int(Coordinator.Eco))
    press(&owner, .Save)
    testing.expect(t_, has_coordinator(owner.app) && !owner.app.relay.own)
}

@(test)
what_a_device_may_do :: proc(t_: ^testing.T) {
    sync.mutex_guard(&bench_mu)
    base, opened := open_folder(t_, "eco-ui-device-*")
    if !opened { return }
    defer _ = os.remove_all(base)
    b: Bench
    defer { close_bench(&b); t.Quit(); s.Quit() }
    if !testing.expect(t_, open_bench(&b, t_, base, "host"), string(s.GetError())) { return }
    a := b.app
    folder := fmt.tprintf("%s/My photos", base)
    _ = os.make_directory(folder, {.Read_User, .Write_User, .Execute_User})
    testing.expect(t_, eco.trust_cli({"add", a.clients, KEY, "esteban"}) == 0)
    testing.expect(t_, eco.trust_cli({"add", eco.servers_path(), KEY, "192.168.1.20:8443"}) == 0)
    testing.expect(t_, eco.host_cli({"add", "studio", "192.168.1.20:8443"}) == 0)
    testing.expect(t_, eco.host_cli({"add", "office", "192.168.1.88:8443"}) == 0)
    testing.expect(t_, eco.create_seed(eco.policy_path(), transmute([]byte)string(eco.POLICY_HEADER)))
    testing.expect(t_, eco.policy_cli({"access", "set", KEY, "guest"}) == 0)
    start_server(a)
    if !settle(&b, serving) { return }

    // The same computer in both directions is one device, by the name that the owner gave it.
    testing.expect(t_, len(a.devices) == 2 && a.devices[0].name == "studio" && a.devices[0].key == KEY)
    press(&b, .Device, key = KEY)
    press(&b, .Screen, 1)
    if !settle(&b, idle) || !settle(&b, proc(a: ^App) -> bool { return device_access(a, KEY).screen == .Watch }) { return }

    folder_chosen(a, folder)  // Nobody asked for it, so it is only shared.
    press(&b, .Menu, int(Menu.Folders))
    testing.expect(t_, a.menu == .Folders && shown(a, .Browse))
    press(&b, .AddFolder, value = "My-photos")
    testing.expect(t_, a.menu == .None && len(device_access(a, KEY).folders) == 1 && !shown(a, .Network))
    press(&b, .Folder, 2)
    testing.expect_value(t_, device_access(a, KEY).folders[0].mask, folder_masks[2])
    press(&b, .Network)
    testing.expect(t_, device_access(a, KEY).folders[0].mask & eco.CAP_NET != 0)
    press(&b, .Folder, 1)
    testing.expect(t_, device_access(a, KEY).folders[0].mask == eco.CAP_READ|eco.CAP_WRITE && !shown(a, .Network))

    // Full access hides the rest and leaves it as it was.
    press(&b, .Full, 1)
    testing.expect(t_, device_access(a, KEY).full && !shown(a, .Screen) && !shown(a, .Folder))
    press(&b, .Full, 0)
    r := device_access(a, KEY)
    testing.expect(t_, !r.full && r.screen == .Watch && len(r.folders) == 1 && shown(a, .Screen))
    press(&b, .Revoke, value = "My-photos")
    testing.expect(t_, len(device_access(a, KEY).folders) == 0)

    // What it lets this computer do, on the same page.
    set_remote(a, "studio", "--watch\tv\nwork\trwx\n", "", true, max(u64))
    step(&b)
    testing.expect(t_, shown(a, .View) && shown(a, .Shell) && shown(a, .Ask))
    set_remote(a, "studio", "", "Cannot reach studio.", false, max(u64))
    step(&b)
    testing.expect(t_, shown(a, .Retry) && !shown(a, .View))

    // A refusal is in the row that was asked, and a folder keeps a row for it.
    set_remote(a, "studio", "work\trwx\n", "", true, max(u64))
    tell(a, "studio", SAID_NO, "music")
    step(&b)
    again := false
    for hit in a.hits { again ||= hit.intent == {kind = .Ask, key = a.devices[0].host, value = a.note_name} }
    testing.expect(t_, again && shown(a, .Copy))
    // Its agents ask for a folder, which is given with the same press.
    press(&b, .Ask, value = ASK_AGENTS)
    testing.expect(t_, a.menu == .Agents && shown(a, .AskAgents) && len(device_access(a, KEY).folders) == 0)
    press(&b, .AskAgents, value = "My-photos")
    testing.expect(t_, asked(a, "studio", ASK_AGENTS) && len(device_access(a, KEY).folders) == 1)
    press(&b, .CancelAsk)
    // Or for one that was never shared, chosen in the dialog of the system.
    projects := fmt.tprintf("%s/projects", base)
    _ = os.make_directory(projects, {.Read_User, .Write_User, .Execute_User})
    replace(&a.browse_for, KEY)
    replace(&a.browse_ask, "studio")
    folder_chosen(a, projects)
    step(&b)
    testing.expect(t_, asked(a, "studio", ASK_AGENTS) && len(device_access(a, KEY).folders) == 2)
    press(&b, .CancelAsk)

    // A file that Eco cannot read. The devices stay and can ask again.
    policy := eco.policy_path()
    testing.expect(t_, os.write_entire_file(policy, "old\n", {.Read_User, .Write_User}) == nil)
    step(&b)
    testing.expect(t_, a.broken == "policy.conf" && shown(a, .Clean) && !shown(a, .Screen))
    shoot(&b, "broken")
    press(&b, .Clean)
    testing.expect(t_, a.broken == "" && a.wanted)
    pub, _ := eco.parse_peer(KEY)
    testing.expect(t_, eco.peer_index(&a.policy, pub) >= 0 && device_access(a, KEY).screen == .None)
    kept := false
    entries, _ := os.read_all_directory_by_path(b.home, context.temp_allocator)
    for entry in entries { kept ||= strings.has_prefix(entry.name, "policy.conf.old-") }
    testing.expect(t_, kept)

    // Remove takes both directions away. The second click of a double one does nothing.
    press(&b, .Confirm, int(Confirm.Forget))
    a.confirm_since = s.GetTicks()
    step(&b)
    testing.expect(t_, a.confirm == .Forget && !shown(a, .Forget) && !shown(a, .Cancel))
    a.confirm_since = 0
    press(&b, .Forget)
    testing.expect(t_, a.page == .Devices && len(a.devices) == 1 && a.devices[0].name == "office")
}

// A request and a marker on their own windows, with a click that comes too soon.
@(test)
what_floats :: proc(t_: ^testing.T) {
    sync.mutex_guard(&bench_mu)
    base, opened := open_folder(t_, "eco-ui-float-*")
    if !opened { return }
    defer _ = os.remove_all(base)
    b: Bench
    defer { close_bench(&b); t.Quit(); s.Quit() }
    if !testing.expect(t_, open_bench(&b, t_, base, "host"), string(s.GetError())) { return }
    a, now := b.app, u64(10000)
    status :: proc(a: ^App, text: string, now: u64) {
        a.status, _ = parse_status(text)
        _ = poll_floating(a, now)
        draw_floating(a, now)
    }
    status(a, "running\tRun\nrequest\t"+TICKET+"\t"+KEY+"\tmac\t--control\tvc\t.\n", now)
    testing.expect(t_, a.popup.shown && len(a.popup.hits) == 0, "nothing takes the first click")
    status(a, "running\tRun\nrequest\t"+TICKET+"\t"+KEY+"\tmac\t--control\tvc\t.\n", now+CLICK_GUARD)
    testing.expect(t_, len(a.popup.hits) == 3)
    other :: "ab"+KEY[2:]
    status(a, "running\tRun\nscreen\t"+KEY+"\tmac\tcontrol\tonce\nscreen\t"+other+"\tana\twatch\talways\n", now+1000)
    testing.expect(t_, !a.popup.shown && a.markers[0].shown && a.markers[1].shown && a.markers[1].row.label == "ana")
    testing.expect(t_, len(a.markers[0].hits) == 1 && a.markers[0].hits[0].intent == {kind = .Manage, key = a.markers[0].key})
    // One leaves, and the other stays where it was.
    status(a, "running\tRun\nscreen\t"+other+"\tana\twatch\talways\n", now+2000)
    testing.expect(t_, !a.markers[0].shown && a.markers[1].shown && a.markers[1].key == other && a.marker_ok)
    status(a, "running\tRun\n", now+3000)
    testing.expect(t_, !a.markers[1].shown)
    // Clicks and pictures that take turns look like one session of control, while the device may control.
    pub, _ := eco.parse_peer(KEY)
    eco.set_peer(&a.policy, pub, false)
    i := eco.peer_index(&a.policy, pub)
    a.policy.peers[i].screen = .Control
    status(a, "running\tRun\nscreen\t"+KEY+"\tmac\tcontrol\talways\n", now+4000)
    status(a, "running\tRun\nscreen\t"+KEY+"\tmac\twatch\talways\n", now+5000)
    testing.expect(t_, a.markers[0].row.control)
    a.policy.peers[i].screen = .Watch
    status(a, "running\tRun\nscreen\t"+KEY+"\tmac\twatch\talways\n", now+5100)
    testing.expect(t_, !a.markers[0].row.control)
}
