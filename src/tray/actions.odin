package tray

import "core:fmt"
import "core:os"
import "core:strings"
import s "vendor:sdl3"
import eco ".."

Action :: enum {
    Page, Edit, Hide, Quit, Login, Mode, Save,
    Answer, Browse, Add, Remove, Select, Forget, Right, TTL, Grant, QuickGrant, Revoke,
    Inspect, Kill, Pair, Default, Control, View, Agent, Shell, Shares, Cancel, Attach,
    Provider, Preset, Request, Scope, New, Settings, Host, Access, PC,
    DiscoverAgents, ConfirmAgents, AllowAgents, RevokeAgents,
    Full, GiveFull, Watch, GiveWatch, Raise, RaiseAnswer, NewShare, T3Add, T3Remove, MacAllow,
    RequestAgents, AgentChoice, AgentPeriod, ManualPeriod,
    PairMode, Join, PasteCode,
    Invite, OfferKind, OfferAgent, OfferShare, OfferRights, OfferExtra, OfferPeriod, OfferLife, CreateInvite, CopyInvite, RevokeInvite,
    ManualFolder, SaveRelay,
}
Intent :: struct {
    kind: Action,
    key, value: string,
    field: ^string,
    index: int,
}

Job :: struct {path, id, owner: string, tty: bool}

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
            append(&jobs, Job{path, item.name, dir.name[:64], eco.job_is_terminal(path)})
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

save :: proc(a: ^App, restart: bool) -> bool {
    if !save_config(a.config_path, a.cfg) {
        notice(a, "Check IP:port, absolute root and non-empty commands")
        return false
    }
    notice(a, "Settings saved")
    if restart && a.server != nil { stop_server(a); start_server(a) }
    return true
}

ttl_labels :: [?]string{"1h", "6h", "12h", "1 day", "1 week", "Always"}
grant_seconds :: [?]u64{3600, 21600, 43200, 86400, 604800, 0}
grant_args :: proc(key, name: string, mask: u8, ttl: int) -> []string {
    if mask == 0 || ttl < 0 || ttl >= len(ttl_labels) { return nil }
    seconds := grant_seconds
    args := make([]string, 6, context.temp_allocator)
    args[0], args[1], args[2], args[3] = "access", "grant", key, name
    args[4], args[5] = eco.rights_text(mask), fmt.tprintf("%d", seconds[ttl])
    return args[:5] if seconds[ttl] == 0 else args
}

dispatch :: proc(a: ^App, i: Intent) {
    a.dirty = true
    ok := true
    confirmed := a.confirm if a.peer == i.key else .None
    if i.kind != .ManualPeriod && i.kind != .ManualFolder && !(i.kind == .Edit && i.field == &a.manual_share) {
        a.confirm = .None
    }
    switch i.kind {
    case .Page:
        a.choosing_agent_folder = false
        a.page, a.scroll, a.refresh = Page(i.index), 0, 0
        a.adding, a.settings, a.inviting, a.focus = false, false, false, nil
        replace(&a.invite_code, "")
        replace(&a.invite_input, "")
        replace(&a.host, "")
        replace(&a.peer, "")
        replace(&a.grant, "")
        return
    case .NewShare:
        dispatch(a, {kind=.Page, index=int(Page.Shares)})
        dispatch(a, {kind=.New})
        return
    case .New:
        a.adding, a.scroll = true, 0
        a.focus = &a.share if a.page == .Shares else &a.alias
        if a.page == .Devices && a.server != nil && a.status.mode != "" {
            a.pair_mode, a.focus = 0, nil
        }
        return
    case .PairMode:
        if a.task.process != nil { return }
        a.pair_mode, a.scroll = i.index, 0
        a.focus = &a.invite_input if i.index == 1 else (&a.alias if i.index == 2 else nil)
        replace(&a.result, "")
        return
    case .Join: query(a, .Redeem if eco.is_unattended(a.invite_input) else .Join, a.alias); return
    case .PasteCode:
        if clip := s.GetClipboardText(); clip != nil {
            replace(&a.invite_input, one_line(string(cstring(clip))))
            s.free(clip)
        }
        return
    case .Invite:
        a.inviting, a.offer, a.scroll = true, OFFER_DEFAULT, 0
        replace(&a.invite_code, "")
        return
    case .OfferKind: a.offer.kind = eco.Invite_Kind(i.index); return
    case .OfferAgent: a.offer.agents ~= u8(1)<<uint(i.index); return
    case .OfferShare: replace(&a.offer.share, i.value); return
    case .OfferRights: a.offer.rights = i.index; return
    case .OfferExtra: a.offer.extras ~= u8(1)<<uint(i.index); return
    case .OfferPeriod: a.offer.period = i.index; return
    case .OfferLife: a.offer.life = i.index; return
    case .CreateInvite:
        if a.offer.kind == .Full && confirmed != .Invite { a.confirm = .Invite; return }
        create_invite(a)
        return
    case .CopyInvite: copy_invite(a); return
    case .RevokeInvite: ok = eco.revoke_unattended(i.key)
    case .SaveRelay: ok = save_relay(a)
    case .T3Add, .T3Remove:
        query(a, .T3Add if i.kind == .T3Add else .T3Remove, i.key)
        return
    case .Host:
        a.choosing_agent_folder = false
        replace(&a.peer, "")
        replace(&a.grant, "")
        replace(&a.host, i.key)
        a.scroll, a.ask_next = 0, 0
        return
    case .Settings:
        a.settings = !a.settings
        if !a.settings || a.page != .Server { a.scroll = 0 }
        if a.settings {
            replace(&a.draft_address, a.cfg.address)
            replace(&a.draft_path, a.cfg.root if a.page == .Server else a.cfg.terminal)
            replace(&a.draft_relay, relay_text(a.relay))
        }
        return
    case .Edit: a.focus = i.field; return
    case .Hide: show(a, false); return
    case .Quit: a.quit = true; return
    case .Login:
        enabling := !a.login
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
    case .Mode, .Raise: raise_limit(a, i.index); return
    case .RaiseAnswer:
        a.raise_requested = request(&a.control, i.key, s.GetTicks())
        if !a.raise_requested { notice(a, "Control request unavailable") }
        return
    case .Full, .Watch:
        // Turning access off never needs a second click.
        if i.index == 0 { a.confirm = .Full if i.kind == .Full else .Watch; return }
        if i.kind == .Full { ok = eco.policy_cli({"access", "set", i.key, "guest"}) == 0 }
        else { ok = eco.policy_cli({"access", "view", i.key, "revoke"}) == 0 }
    case .GiveFull:
        ok = confirmed == .Full && eco.policy_cli({"access", "set", i.key, "trusted"}) == 0
        if ok && limited_rights(a, eco.SHARE_ALL) != 0 { raise_limit(a, len(modes)-1) }
    case .GiveWatch:
        ok = confirmed == .Watch && eco.policy_cli({"access", "view", i.key, "allow"}) == 0
        if ok && limited_rights(a, eco.CAP_VIEW) != 0 { raise_limit(a, len(modes)-1) }
    case .Save:
        old := a.cfg
        if a.page == .Server { a.cfg.address, a.cfg.root = a.draft_address, a.draft_path }
        else { a.cfg.terminal = a.draft_path }
        if !save(a, a.page == .Server) { a.cfg = old; return }
        if a.page == .Server { a.draft_address, a.draft_path = old.address, old.root }
        else { a.draft_path = old.terminal }
        a.settings, a.scroll = false, 0
        return
    case .MacAllow:
        when ODIN_OS == .Darwin {
            // The first request adds Eco to the list and shows the macOS dialog. It appears once.
            if !a.mac_asked[i.index] { detach(a, {eco.sibling("eco-desktop"), "--request-permissions", i.key}) }
            else { eco_mac_settings(i32(i.index)+1) }
            a.mac_asked[i.index], a.mac_next = true, 0
        }
        return
    case .Answer:
        if strings.has_prefix(i.key, "allow-share\t") && !eco.valid_name(a.status.access.name) {
            // Ready before the other computer connects.
            a.helper_until, a.helper_retry = s.GetTicks()+15000, 0
            sync_helper(a, s.GetTicks())
        }
        if !request(&a.control, i.key, s.GetTicks()) { notice(a, "Control request unavailable") }
        return
    case .Browse: s.ShowOpenFolderDialog(folder_callback, nil, a.window, nil, false); return
    case .Add:
        ok = eco.policy_cli({"share", "add", a.share, a.folder}) == 0
        if ok {
            replace(&a.grant, a.share)
            a.adding, a.custom, a.scroll = false, false, 0
            a.rights, a.ttl = eco.CAP_READ, 0
            replace(&a.share, "")
            replace(&a.folder, "")
        }
    case .Remove:
        if share := eco.find_share(&a.policy, i.value); share != nil && share.workspace {
            // Its files go too, and they can be many.
            if confirmed != .Workspace { a.confirm = .Workspace; return }
            query(a, .Discard, i.value)
            return
        }
        ok = eco.policy_cli({"share", "remove", i.value}) == 0
    case .Select:
        if i.key != "" { a.page, a.adding, a.settings = .Devices, false, false }
        replace(&a.peer, i.key)
        replace(&a.grant, i.value)
        a.rights, a.ttl, a.scroll = 1, 0, 0
        if a.peer == "" {
            if share := eco.find_share(&a.policy, a.grant); share != nil {
                a.rights = share.mask
                for ttl, j in eco.PRESET_TTLS { if ttl == share.ttl { a.ttl = j } }
            }
        } else if key, valid := eco.parse_peer(a.peer); valid {
            if j := eco.rule_index(&a.policy, key, a.grant); j >= 0 {
                a.rights = a.policy.rules[j].mask
                if a.policy.rules[j].expiry == 0 { a.ttl = len(grant_seconds)-1 }
            }
        }
        a.custom = a.rights != eco.CAP_READ && a.rights != eco.CAP_READ|eco.CAP_WRITE
        return
    case .Access:
        a.custom = i.index == 2
        if !a.custom { a.rights = eco.CAP_READ if i.index == 0 else eco.CAP_READ|eco.CAP_WRITE }
        return
    case .Forget: ok = forget(a, i.key)
    case .Right: a.rights ~= u8(1)<<uint(i.index); return
    case .TTL: a.ttl = i.index; return
    case .Preset:
        durations := eco.PRESET_TTLS
        ok = a.rights != 0 && eco.policy_cli({"share", "preset", i.value,
             eco.rights_text(a.rights), fmt.tprintf("%d", durations[a.ttl])}) == 0
    case .Grant:
        args := grant_args(i.key, i.value, a.rights, a.ttl)
        ok = len(args) > 0 && eco.policy_cli(args) == 0
    case .QuickGrant:
        mask: u8 = eco.CAP_READ
        ttl: u64 = 0
        if share := eco.find_share(&a.policy, i.value); share != nil {
            if share.mask != 0 { mask = share.mask }
            ttl = share.ttl
        }
        if ttl == 0 {
            ok = eco.policy_cli({"access", "grant", i.key, i.value, eco.rights_text(mask)}) == 0
        } else {
            ok = eco.policy_cli({"access", "grant", i.key, i.value, eco.rights_text(mask), fmt.tprintf("%d", ttl)}) == 0
        }
    case .Revoke: ok = eco.policy_cli({"access", "revoke", i.key, i.value}) == 0
    case .Inspect: replace(&a.inspected, "" if a.inspected == i.key else i.key); return
    case .Kill:
        ok = eco.job_exists(i.key, "claimed") && !eco.job_exists(i.key, "status") &&
             os.write_entire_file(fmt.tprintf("%s/cancel", i.key), "", {.Read_User,.Write_User}) == nil
    case .Pair: query(a, .Pair, a.alias); return
    case .Default: ok = eco.use_cli({"--default", i.key}) == 0
    case .Control: query(a,.Control,i.key); return
    case .View: query(a,.View,i.key); return
    case .Agent: query(a, .Agent, i.key); return
    case .RequestAgents:
        if a.task.process != nil { notice(a, "Finish or cancel the current request first"); return }
        if i.value == "" {
            a.choosing_agent_folder = !a.choosing_agent_folder
            replace(&a.result, "")
            return
        }
        a.choosing_agent_folder = false
        query(a, .RequestAgents, i.key, i.value)
        return
    case .AgentChoice: a.agent_mask ~= u8(1)<<uint(i.index); return
    case .AgentPeriod: a.agent_period = i.index; return
    case .ManualPeriod: a.manual_period = i.index; return
    case .DiscoverAgents: query(a, .DiscoverAgents, i.key); return
    case .ConfirmAgents:
        a.confirm, a.manual_period = .Agents if a.peer == i.key else .None, 0
        replace(&a.manual_share, "")
        a.manual_one = false
        return
    case .ManualFolder:
        a.manual_one = i.index == 1
        if !a.manual_one { replace(&a.manual_share, "") }
        a.focus = &a.manual_share if a.manual_one else nil
        return
    case .AllowAgents:
        periods := agent_periods
        ok = confirmed == .Agents && eco.agent_admin(i.value, {"allow","--for",periods[a.manual_period+1]},
                                         i.key, a.manual_share) == 0
    case .RevokeAgents:
        pub, valid := eco.parse_peer(i.key)
        ok = valid && a.peer == i.key && eco.save_agent_grant(pub, {})
    case .Provider:
        previous := a.cfg.agent
        a.cfg.agent = Agent(i.index)
        if !save(a, false) { a.cfg.agent = previous }
        return
    case .Shell: terminal(a, i.key, ""); return
    case .Shares:
        if a.task.process != nil { notice(a, "Finish or cancel the current request first"); return }
        if a.request_host == i.key {
            replace(&a.request_host, "")
            replace(&a.result, "")
            return
        }
        replace(&a.request_host, i.key)
        replace(&a.request_name, "")
        query(a, .Shares, i.key)
        return
    case .Request: query(a, .Request, i.key); return
    case .PC: query(a,.PC,i.key); return
    case .Scope:
        if a.task.process != nil { notice(a, "Finish or cancel the current request first"); return }
        if i.value == "clear" { ok = eco.host_cli({"scope", i.key}) == 0 }
        else { ok = eco.valid_name(a.request_name) && eco.host_cli({"scope", i.key, a.request_name}) == 0 }
        if ok {
            replace(&a.request_host, "")
            replace(&a.result, "")
        }
    case .Attach: terminal(a, i.key, i.value); return
    case .Cancel: stop(&a.task.process); replace(&a.result, "Request canceled"); return
    }
    if ok {
        #partial switch i.kind {
        case .Preset, .Grant, .Remove, .Revoke, .Forget:
            was_editor := a.grant != ""
            replace(&a.grant, "")
            if i.kind == .Forget { replace(&a.peer, "") }
            if was_editor || i.kind != .Revoke { a.scroll = 0 }
        }
    }
    a.refresh = 0
    notice(a, "Saved" if ok else "Action failed. Check the selection and permissions.")
}
