package tray

import "core:fmt"
import "core:os"
import "core:strings"
import s "vendor:sdl3"
import eco ".."

Action :: enum {
    None, Page, Device, Manage, Edit, Cancel, Menu, Confirm, Start, Clean,
    // On a device
    Screen, Full, Folder, Network, AddFolder, Browse, Revoke, EndOnce, DropShare, Accounts, Provider, Forget, Kill, Copy,
    // On the other computer
    View, Shell, Ask, AskAgents, CancelAsk, NameFolder, AskFolder, T3Add, T3Remove, Retry,
    // A request
    Answer, AskedProvider, MacAllow, MacLater,
    // Pairing and invites
    Invitation, Join, PasteCode, CancelTask, Coordinator,
    OfferKind, OfferAgent, OfferShare, OfferRights, OfferNetwork, OfferLife, CreateInvite, CopyInvite, RevokeInvite,
    // Settings
    Login, Advanced, Save,
}
Intent :: struct {
    kind: Action,
    key, value, extra: string,
    field: ^string,
    index: int,
}

Job :: struct {path, owner: string, tty: bool}

// eco jobs is scoped to one remote principal. The local owner can see workers across scopes.
list_jobs :: proc(home: string) -> []Job {
    root, set := os.lookup_env("ECO_JOBS", context.temp_allocator)
    if !set { root = fmt.tprintf("%s/jobs", home) }
    if root == "" || eco.eco_check_private_dir(z(root)) != 1 { return nil }
    jobs := make([dynamic]Job, context.temp_allocator)
    dirs, _ := os.read_all_directory_by_path(root, context.temp_allocator)
    for dir in dirs {
        if dir.type != .Directory || !(hex_id(dir.name, 64) ||
            len(dir.name) == 129 && dir.name[64] == '-' &&
            hex_id(dir.name[:64], 64) && hex_id(dir.name[65:], 64)) { continue }
        items, _ := os.read_all_directory_by_path(dir.fullpath, context.temp_allocator)
        for item in items {
            if item.type != .Directory || !hex_id(item.name, 32) { continue }
            path := item.fullpath
            if eco.job_exists(path, "status") || !eco.job_exists(path, "claimed") { continue }
            lock := eco.worker_lock(path)
            if lock >= 0 { eco.close_fd(&lock); continue }
            append(&jobs, Job{path, dir.name[:64], eco.job_is_terminal(path)})
        }
    }
    return jobs[:]
}

forget :: proc(a: ^App, key: string) -> bool {
    path := eco.policy_path()
    lock := eco.config_lock(path)
    if lock < 0 { return false }
    defer eco.close_fd(&lock)
    policy, ok := eco.load_policy(path)
    pub, valid := eco.parse_peer(key)
    if !ok || !valid || eco.trust_cli({"revoke", a.clients, key}) != 0 { return false }
    if i := eco.peer_index(&policy, pub); i >= 0 {
        eco.set_peer(&policy, pub, false)
        ordered_remove(&policy.peers, i)
        if !eco.save_policy(path, &policy) { return false }
        eco.forget_agent_sessions(pub)
    }
    return true
}

// Whether this gives somebody more than they have.
widens :: proc(a: ^App, i: Intent) -> bool {
    r := device_access(a, i.key) if len(i.key) == 64 else {}
    #partial switch i.kind {
    case .Answer: return i.index != int(Answer.Deny)
    case .Screen:
        for row in a.status.screens { if row.key == i.key && !r.full { r.screen = max(r.screen, eco.Screen.Control if row.control else .Watch) } }
        return i.index > int(r.screen) && !r.full
    case .Full, .Accounts: return i.index == 1
    case .Provider: return i.index == 3 && r.agents.no_usage || i.index < 3 && provider_mask(r.agents) & (1<<uint(i.index)) == 0
    case .Folder:
        for f in r.folders { if f.name == i.value { return f.once || level_mask(i.index, f.mask) &~ f.mask != 0 } }
        return true
    case .Network:
        for f in r.folders { if f.name == i.value { return f.mask & eco.CAP_NET == 0 } }
    case .AskAgents:
        d := find_device(a, i.key)
        return d != nil && !agents_folder(a, d.key, i.value)
    case .AddFolder, .Browse, .Invitation, .CreateInvite, .CopyInvite, .Join, .Save, .T3Add: return true
    }
    return false
}

// Somebody controls this computer in a way that hides whose clicks are whose.
blind_control :: proc(a: ^App) -> bool {
    if !a.blind { return false }
    for row in a.status.screens { if row.control && !device_access(a, row.key).full { return true } }
    return false
}

// A folder that the owner chose, for a device or for the request that named it.
folder_chosen :: proc(a: ^App, path: string) {
    if blind_control(a) { notice(a, BLIND); return }
    policy, _ := eco.load_policy(eco.policy_path())
    name := strings.clone(a.browse_name, context.temp_allocator)
    if name == "" {
        for share in policy.shares { if share.path == path { name = share.name } }
    }
    if name == "" { name = share_name(&policy, path) }
    if eco.find_share(&policy, name) == nil && eco.policy_cli({"share", "add", name, path}) != 0 {
        notice(a, "Eco cannot open that folder.")
        return
    }
    a.refresh = 0
    if a.page == .Invite { replace(&a.offer.share, name) }
    if a.browse_name == "" && a.browse_for != "" { change(a, {"access", "grant", a.browse_for, name, "r"}) }
    if a.browse_ask != "" { ask(a, a.browse_ask, ASK_AGENTS, name) }
}

// A new name for a folder, from its own.
share_name :: proc(p: ^eco.Sharing, path: string) -> string {
    base := os.base(path)
    out := make([dynamic]byte, context.temp_allocator)
    for b in transmute([]byte)base {
        ok := b >= 'a' && b <= 'z' || b >= 'A' && b <= 'Z' || b >= '0' && b <= '9' || b == '.' || b == '_'
        if ok { append(&out, b) } else if len(out) > 0 && out[len(out)-1] != '-' { append(&out, '-') }
        if len(out) == 48 { break }
    }
    name := strings.trim_right(string(out[:]), "-")
    if !eco.valid_name(name) { name = "folder" }
    for i := 2; eco.find_share(p, name) != nil; i += 1 {
        name = fmt.tprintf("%s-%d", strings.trim_right(string(out[:]), "-") if eco.valid_name(string(out[:])) else "folder", i)
    }
    return name
}

change :: proc(a: ^App, args: []string) {
    if eco.policy_cli(args) != 0 { failed(a) }
    a.refresh = 0
}

failed :: proc(a: ^App) { notice(a, "That could not be saved. Try again.") }

BLIND :: "This could be a remote click. Choose Watch or None first."

dispatch :: proc(a: ^App, i: Intent) {
    a.dirty = true
    confirmed, menu := a.confirm, a.menu
    // Cancel takes back the question and not the menu that it is in.
    if i.kind != .Menu && i.kind != .Confirm && !(i.kind == .Cancel && confirmed != .None) { a.menu = .None }
    if i.kind != .Edit { a.confirm, a.confirm_since = .None, 0 }
    if widens(a, i) && blind_control(a) { notice(a, BLIND); return }
    switch i.kind {
    case .None:
    case .Page:
        if a.page == .Pair { stop(&a.task.process) }
        if a.page == .Settings { replace(&a.message, "") }
        a.code_wanted, a.selected = false, false
        a.page, a.scroll, a.refresh = Page(i.index), 0, 0
        a.advanced, a.naming_folder, a.focus = false, false, nil
        for text in ([]^string{&a.invite_code, &a.invite_input, &a.device, &a.result, &a.alias, &a.note}) { replace(text, "") }
        a.offer = {agents = 7, life = 1}
        if a.page == .Pair { a.code_wanted, a.focus, a.control.next = true, &a.invite_input, 0 }
    case .Device:
        dispatch(a, {kind = .Page, index = int(Page.Device)})
        replace(&a.device, i.key)
    case .Manage:
        dispatch(a, {kind = .Device, key = i.key})
        show(a, true)
    case .Edit: a.focus = i.field
    case .Cancel: a.naming_folder = false
    case .Menu:
        a.menu = .None if a.menu == Menu(i.index) else Menu(i.index)
        a.menu_first = 0
    case .Confirm:
        confirm(a, Confirm(i.index))
        replace(&a.confirm_name, i.value)
    case .Copy: put_clipboard(a, i.value)
    case .Start: a.wanted, a.refresh = true, 0
    case .Clean: clean(a)

    case .Screen:
        names := eco.screen_names
        send(a, fmt.tprintf("screen\t%s\t%s", i.key, names[eco.Screen(i.index)]))
    case .Full:
        if i.index == 0 && device_access(a, i.key).full_once { send(a, fmt.tprintf("end-once\t%s\t", i.key)); return }
        change(a, {"access", "set", i.key, "full" if i.index == 1 else "guest"})
    case .Folder, .Network:
        for f in device_access(a, i.key).folders {
            if f.name != i.value { continue }
            mask := f.mask ~ eco.CAP_NET if i.kind == .Network else level_mask(i.index, f.mask)
            change(a, {"access", "grant", i.key, i.value, eco.rights_text(mask)})
        }
    case .AddFolder: change(a, {"access", "grant", i.key, i.value, "r"})
    case .Browse:
        replace(&a.browse_for, i.key)
        replace(&a.browse_name, i.value)
        replace(&a.browse_ask, i.extra)
        if !a.visible { show(a, true) }
        s.ShowOpenFolderDialog(folder_callback, nil, a.window, nil, false)
    case .Revoke: change(a, {"access", "revoke", i.key, i.value})
    case .EndOnce: send(a, fmt.tprintf("end-once\t%s\t%s", i.key, i.value))
    case .DropShare:
        share := eco.find_share(&a.policy, i.value)
        if share == nil { return }
        if !share.workspace { change(a, {"share", "remove", i.value}) }
        else if confirmed == .Workspace { query(a, .Discard, i.value) }
    case .Accounts:
        if i.index == 1 {
            d := find_device(a, i.key)
            if d == nil || eco.agent_admin(d.host if d.host != "" else d.key, {"allow", "--no-usage"}, d.key) != 0 { failed(a) }
        } else {
            if pub, valid := eco.parse_peer(i.key); !valid || !eco.save_agent_grant(pub, {}) { failed(a) }
            if device_access(a, i.key).agents_once { send(a, fmt.tprintf("end-agents\t%s", i.key)) }
        }
        a.refresh = 0
    case .Provider:
        pub, valid := eco.parse_peer(i.key)
        grant := device_access(a, i.key).agents
        if i.index == 3 { grant.no_usage = !grant.no_usage }
        else {
            grant.providers = chosen_agents(provider_mask(grant) ~ (1<<uint(i.index)))
            if grant.providers == "" { grant = {} }
        }
        if !valid || !eco.save_agent_grant(pub, grant) { failed(a) }
        a.refresh = 0
    case .Forget:
        d := find_device(a, i.key)
        if confirmed != .Forget || d == nil { return }
        if d.key != "" && !forget(a, d.key) || d.host != "" && eco.host_cli({"remove", d.host}) != 0 { failed(a) }
        dispatch(a, {kind = .Page})
    case .Kill:
        if os.write_entire_file(fmt.tprintf("%s/cancel", i.key), "", {.Read_User, .Write_User}) != nil { failed(a) }

    case .View: open_desktop(a, i.key, i.index == 1)
    case .Shell: terminal(a, i.key, i.value)
    case .Ask:
        if i.value != ASK_AGENTS { ask(a, i.key, i.value); return }
        if d := find_device(a, i.key); d == nil || d.key == "" { tell(a, i.key, plain_error("pair both ways", i.key)) }
        else if menu != .Agents { a.menu, a.menu_first = .Agents, 0 }
    case .AskAgents:
        d := find_device(a, i.key)
        if d == nil { return }
        if !agents_folder(a, d.key, i.value) { change(a, {"access", "grant", d.key, i.value, "r"}) }
        ask(a, i.key, ASK_AGENTS, i.value)
    case .CancelAsk: stop(&a.ask.process)
    case .NameFolder:
        a.naming_folder, a.focus = true, &a.folder_name
        replace(&a.folder_name, "")
    case .AskFolder:
        name := strings.trim_space(a.folder_name)
        if !eco.valid_name(name) { tell(a, i.key, "Names have letters, numbers, dots and dashes, without spaces."); return }
        a.naming_folder = false
        ask(a, i.key, name)
    case .T3Add, .T3Remove: query(a, .T3Add if i.kind == .T3Add else .T3Remove, i.key)
    case .Retry: if r, ok := &a.remote_cache[i.key]; ok { r.known, r.next = false, 0 }

    case .Answer:
        command := answer_command(&a.status, i.key, Answer(i.index), a.agent_mask)
        if command == "" { return }
        if q := a.status.access; i.key == q.ticket && i.index != int(Answer.Deny) && !q.agents && !eco.valid_name(q.name) {
            // Ready before the other computer connects.
            a.helper_until, a.helper_retry = s.GetTicks()+15000, 0
            a.mac_due, a.mac_known, a.mac_next = true, false, 0
        }
        replace(&a.answered, i.key)
        if q := a.status.pending; i.key == q.ticket && i.index != int(Answer.Deny) && a.page == .Pair { replace(&a.accepted, q.key) }
        send(a, command)
    case .AskedProvider:
        if mask := a.agent_mask ~ (1<<uint(i.index)); mask & 7 != 0 { a.agent_mask = mask }
    case .MacAllow:
        when ODIN_OS == .Darwin {
            // The first request adds Eco to the list and shows the macOS dialog. It appears once.
            if !a.mac_asked[i.index] { detach(a, {eco.sibling("eco-desktop"), "--request-permissions", i.key}) }
            else { eco_mac_settings(i32(i.index)+1) }
            a.mac_asked[i.index], a.mac_next = true, 0
        }
    case .MacLater: a.mac_due = false

    case .Invitation:
        send(a, fmt.tprintf("invite\t%s", i.value))
        a.creating_code = a.control.action
    case .Join: query(a, .Redeem if eco.is_unattended(a.invite_input) else .Pair if is_address(a.invite_input) else .Join, a.alias if is_address(a.invite_input) else "")
    case .PasteCode:
        if clip := s.GetClipboardText(); clip != nil {
            replace(&a.invite_input, one_line(string(cstring(clip))))
            replace(&a.result, "")
            a.focus, a.selected = &a.invite_input, false
            s.free(clip)
        }
    case .CancelTask:
        stop(&a.task.process)
        replace(&a.result, "")
        a.focus = &a.invite_input
    case .OfferKind: a.offer.kind = eco.Invite_Kind(i.index)
    case .OfferAgent: a.offer.agents ~= u8(1)<<uint(i.index)
    case .OfferShare: replace(&a.offer.share, i.value)
    case .OfferRights: a.offer.rights = i.index
    case .OfferNetwork: a.offer.network = !a.offer.network
    case .OfferLife: a.offer.life = i.index
    case .CreateInvite:
        if a.offer.kind == .Full && confirmed != .Invite { confirm(a, .Invite); return }
        create_invite(a)
    case .CopyInvite: put_clipboard(a, a.invite_code)
    case .RevokeInvite: if !eco.revoke_unattended(i.key) { failed(a) }; a.refresh = 0

    case .Login:
        enabling, ok := !a.login, false
        a.login, ok = eco.autostart("enable" if enabling else "disable")
        when ODIN_OS == .Darwin {
            if enabling && !ok && eco.app_translocated(eco.sibling("eco")) {
                notice(a, "Move Eco to the Applications folder and open it from there first.")
                return
            }
            if enabling && ok && !a.login {
                notice(a, "Turn on Eco under Open at Login in System Settings.")
                eco_mac_settings(0)
                return
            }
        }
        if !ok { failed(a) }
    case .Advanced: a.advanced = !a.advanced; fill_drafts(a)
    case .Coordinator:
        a.draft_coordinator, a.invalid_coordinator = Coordinator(i.index), false
        a.focus = &a.draft_relay if a.draft_coordinator == .Own else nil
    case .Save: save_settings(a)
    }
}

confirm :: proc(a: ^App, what: Confirm) { a.confirm, a.confirm_since = what, max(1, s.GetTicks()) }

put_clipboard :: proc(a: ^App, text: string) {
    if !s.SetClipboardText(z(text)) { notice(a, "Eco cannot use the clipboard here."); return }
    replace(&a.copied, text)
    a.copied_until = s.GetTicks()+1500
}

// Puts a file that Eco cannot read aside and goes on without it.
clean :: proc(a: ^App) {
    name := strings.clone(a.broken, context.temp_allocator)
    if name == "" { return }
    path := eco.policy_path() if name == "policy.conf" else fmt.tprintf("%s/%s", a.home, name)
    if os.rename(path, fmt.tprintf("%s.old-%d", path, eco.unix_now())) != nil { failed(a); return }
    stop_server(a)
    replace(&a.broken, "")
    a.wanted, a.refresh = true, 0
    switch name {
    case "tray.conf": if !save_config(a.config_path, a.cfg) { failed(a) }
    case "policy.conf":
        // The devices are still paired and can ask again.
        if !eco.create_seed(path, transmute([]byte)string(eco.POLICY_HEADER)) { failed(a); return }
        for &peer in a.peers { if eco.trust_active(&peer, eco.unix_now()) { _ = eco.policy_cli({"access", "set", eco.hex_key(peer.key), "guest"}) } }
    }
}
