package tray

import "core:fmt"
import "core:strings"
import "core:net"
import s "vendor:sdl3"
import eco ".."

// The invite that the owner is making.
Offer :: struct {
    kind: eco.Invite_Kind,
    agents: u8,   // of agent_names, and OFFER_LIMITS
    share: string,
    extras: u8, // CAP_NET and CAP_GPU, for what runs in the folder
    rights, period, life: int,
    name: string,
}

OFFER_LIMITS :: 3 // the bit that shares the subscription limits
OFFER_DEFAULT :: Offer{agents = 15, period = 2, life = 1}

offer_kinds :: [?]string{"Use my AI agents", "Sandbox workspace", "Share a folder", "Full PC access"}
offer_rights :: [?]u8{eco.CAP_READ, eco.CAP_READ|eco.CAP_WRITE, eco.CAP_READ|eco.CAP_WRITE|eco.CAP_RUN}
offer_rights_labels :: [?]string{"Read only", "Read & write", "Read, write & run"}
offer_lives :: [?]string{"1h", "24h", "7d"}
offer_life_labels :: [?]string{"1 hour", "24 hours", "7 days"}

when ODIN_OS == .Darwin {
    NETWORK_NOTE :: "Network lets what runs there send and download over the internet and your local network, with any file of the folder. The programs of this computer stay out of its reach."
} else when ODIN_OS == .Windows {
    NETWORK_NOTE :: "Network lets what runs there send and download over the internet, with any file of the folder. Your local network and the programs of this computer stay out of its reach."
} else {
    NETWORK_NOTE :: "Network lets what runs there send and download over the internet and your local network, with any file of the folder. It also reaches the programs that listen on this computer."
}

// What this invite would give. False while something is not chosen.
offer_grant :: proc(o: ^Offer) -> (g: eco.Invite_Grant, ok: bool) {
    periods, rights := agent_periods, offer_rights
    g.kind = o.kind
    g.ttl = eco.agent_duration(periods[o.period+1]) or_return // the first is once
    switch o.kind {
    case .Agents:
        g.what, g.no_usage = chosen_agents(o.agents), o.agents & (1<<OFFER_LIMITS) == 0
        return g, g.what != ""
    case .Workspace:
        g.mask = eco.WORKSPACE_RIGHTS | o.extras
        return g, true
    case .Share:
        g.what, g.mask = o.share, rights[o.rights]
        if g.mask & eco.CAP_RUN != 0 { g.mask |= o.extras }
        return g, g.what != ""
    case .Full: return g, true
    }
    return
}

offer_mask :: proc(g: eco.Invite_Grant) -> u8 {
    switch g.kind {
    case .Agents: return 0
    case .Workspace, .Share: return g.mask
    case .Full: return eco.SHARE_ALL
    }
    return 0
}

create_invite :: proc(a: ^App) {
    grant, ok := offer_grant(&a.offer)
    if !ok { notice(a, "Choose what the invite allows."); return }
    listen, valid := net.parse_endpoint(a.cfg.address)
    lives := offer_lives
    life, _ := eco.invite_life(lives[a.offer.life])
    code, error := eco.create_unattended(grant, life, eco.listen_addresses(listen) if valid else nil, a.offer.name)
    if error != "" { notice(a, fmt.tprintf("No invite was made: %s.", error)); return }
    replace(&a.invite_code, code)
    replace(&a.offer.name, "")
    a.refresh, a.scroll = 0, 0
    copy_invite(a)
    if a.server != nil && limited_rights(a, offer_mask(grant)) != 0 { raise_limit(a, mode_for(offer_mask(grant), current_mode(a))) }
}

copy_invite :: proc(a: ^App) {
    notice(a, "Invite copied" if s.SetClipboardText(z(a.invite_code)) else "Cannot reach the clipboard")
}

open_invites :: proc(a: ^App) -> int {
    count, now := 0, eco.unix_now()
    for &v in a.invites { if eco.invite_unused(&v, now) { count += 1 } }
    return count
}

invite_summary :: proc(g: eco.Invite_Grant) -> string {
    what := ""
    switch g.kind {
    case .Agents: what = fmt.tprintf("%s in any folder", provider_names(g.what))
    case .Workspace, .Share:
        folder := "Sandbox workspace" if g.kind == .Workspace else fmt.tprintf("Folder %s", g.what)
        what = fmt.tprintf("%s, %s", folder, strings.to_lower(rights_summary(g.mask), context.temp_allocator))
    case .Full: what = "Full access"
    }
    return fmt.tprintf("%s   ·   %s", what, "always" if g.ttl == 0 else fmt.tprintf("for %s", span(g.ttl)))
}

span :: proc(seconds: u64) -> string { left := time_left(seconds, 0); return strings.trim_suffix(left, " left") }

invite_rows :: proc(a: ^App, y0: int) -> int {
    y, w, now := y0, a.width, eco.unix_now()
    if open_invites(a) == 0 { return y }
    y = section(a, y, "Open invites")
    for &v in a.invites {
        if !eco.invite_unused(&v, now) { continue }
        name := v.name if v.name != "" else "Whoever brings it"
        text(a, {36, y, w-210, 26}, name)
        text(a, {36, y+27, w-210, 24}, fmt.tprintf("%s   ·   Can be used for %s", invite_summary(v.grant), span(v.expires-now)), muted, 0)
        button(a, {w-156, y+6, 120, 38}, "Revoke", {kind = .RevokeInvite, key = eco.invite_id(&v)}, danger)
        y += 64
    }
    return y+8
}

caution :: proc(a: ^App, y: int, note: string) -> int {
    height := 32+paragraph_height(a, a.width-108, note)
    fill(a, {36, y, a.width-72, height}, 0x322a20, true, 12)
    _ = paragraph(a, 54, y+16, a.width-108, note, warn)
    return y+height+14
}

offer_extras :: proc(a: ^App, y0: int) -> int {
    y, width := y0, (a.width-212)/2
    text(a, {36, y, 132, 42}, "Also allow")
    for bit, i in ([?]int{6, 5}) { // CAP_NET and CAP_GPU
        names := right_names
        toggle(a, {176+i*width, y, width, 42}, names[bit], {kind = .OfferExtra, index = bit}, a.offer.extras & (u8(1)<<uint(bit)) != 0)
    }
    y += 54
    if a.offer.extras & eco.CAP_NET != 0 { y += 14+paragraph(a, 36, y, a.width-72, NETWORK_NOTE, warn) }
    return y
}

invite_page :: proc(a: ^App, y0: int) -> int {
    y, w, o := y0, a.width, &a.offer
    heading(a, y, "Invite a friend", "All devices", {kind = .Page, index = int(Page.Devices)})
    y += 58
    if a.invite_code != "" {
        fill(a, {36, y, w-72, 112}, 0x10392f, true, 12)
        text(a, {54, y+12, w-108, 26}, "Copied. Send it to your friend in a private chat.", accent)
        text(a, {54, y+40, w-108, 24}, "They paste it in Devices > Pair computer > Enter code. You do not have to be here.", ink, 0)
        text(a, {54, y+68, w-262, 30}, a.invite_code, muted, 0)
        button(a, {w-196, y+66, 142, 36}, "Copy again", {kind = .CopyInvite})
        y += 128
    } else {
        y += 14+paragraph(a, 36, y, w-72, "One code that works once, also while you are away. Whoever has it gets what you choose here, so send it in private.")
    }
    kinds := offer_kinds
    segment(a, {36, y, w-72, 44}, kinds[:], int(o.kind), .OfferKind)
    y += 60
    switch o.kind {
    case .Agents:
        step := (w-250)/3
        for name, i in ([?]string{"Codex", "Claude Code", "Antigravity"}) {
            button(a, {36+i*step, y, step-8, 38}, name, {kind = .OfferAgent, index = i}, ink, o.agents & (u8(1)<<uint(i)) != 0)
        }
        toggle(a, {w-220, y, 202, 38}, "Share limits", {kind = .OfferAgent, index = OFFER_LIMITS}, o.agents & (1<<OFFER_LIMITS) != 0)
        y += 50
        y += 12+paragraph(a, 36, y, w-72, "They use your subscriptions and work in any folder of your friend’s computer. It gives no access to your files or screen.")
    case .Workspace:
        y += 12+paragraph(a, 36, y, w-72, "Eco makes an empty folder here when they use the code. They read, write and run programs in it, and your own files stay closed to them.")
        y = offer_extras(a, y)
    case .Share:
        for share in a.policy.shares {
            option(a, y, share.name, share.path, {kind = .OfferShare, value = share.name}, o.share == share.name)
            y += 64
        }
        if len(a.policy.shares) == 0 {
            text(a, {36, y, w-260, 38}, "No shared folders on this computer.", muted)
            button(a, {w-220, y, 184, 38}, "Share a folder…", {kind = .NewShare})
            y += 54
        } else {
            labels := offer_rights_labels
            text(a, {36, y+6, 132, 42}, "Access")
            segment(a, {176, y+6, w-212, 42}, labels[:], o.rights, .OfferRights)
            y += 64
            if rights := offer_rights; rights[o.rights] & eco.CAP_RUN != 0 { y = offer_extras(a, y) }
        }
    case .Full:
        y = caution(a, y, "Whoever uses this code can control this screen, use the clipboard, open your files and run commands as your user. Give it only to somebody you trust with all of that.")
    }
    periods, lives := agent_labels, offer_life_labels
    text(a, {36, y, 132, 42}, "Access lasts")
    segment(a, {176, y, w-212, 42}, periods[1:], o.period, .OfferPeriod)
    y += 54
    text(a, {36, y, 132, 42}, "Use it within")
    segment(a, {176, y, w-212, 42}, lives[:], o.life, .OfferLife)
    y += 54
    text(a, {36, y, 132, 42}, "For")
    field(a, {176, y, w-212, 42}, &o.name, "Optional name, to recognize this device")
    y += 60
    if a.status.mode == "" { y += 8+paragraph(a, 36, y, w-72, "Server is offline. Check Settings > Advanced.", warn) }
    if a.relay.address == "" {
        y += 8+paragraph(a, 36, y, w-72, "LAN only without a coordinator (set one in Settings > Advanced).", warn)
    }
    grant, ready := offer_grant(o)
    if limited_rights(a, offer_mask(grant)) != 0 {
        y += 8+paragraph(a, 36, y, w-72, raise_note(a, mode_for(offer_mask(grant), current_mode(a)), ""), warn)
    }
    if a.confirm == .Invite {
        text(a, {36, y+4, w-420, 40}, "Give full access?", warn)
        button(a, {w-374, y+4, 110, 40}, "Cancel", {kind = .OfferKind, index = int(o.kind)})
        button(a, {w-252, y+4, 216, 40}, "Yes, create & copy", {kind = .CreateInvite}, ink, true)
    } else if ready {
        button(a, {w-216, y+4, 180, 40}, "Create & copy", {kind = .CreateInvite}, ink, true)
    } else {
        text(a, {36, y+4, w-72, 40}, "Choose at least one agent." if o.kind == .Agents else "Choose a folder.", warn, 0)
    }
    return invite_rows(a, y+68)
}

// A code of eight characters or a whole invite, in the same field.
redeem_section :: proc(a: ^App, y0: int) -> int {
    y, w := y0, a.width
    text(a, {36, y, 140, 42}, "Code", muted)
    field(a, {176, y, w-332, 42}, &a.invite_input, "Code or invite that you received")
    button(a, {w-146, y, 110, 42}, "Paste", {kind = .PasteCode})
    y += 58
    text(a, {36, y, 140, 42}, "Name", muted)
    field(a, {176, y, w-212, 42}, &a.alias, "Optional name for this computer in Devices")
    y += 62
    code, whole := eco.parse_unattended(a.invite_input)
    note, action := "You’ll verify the pairing on the other computer.", "Connect"
    if eco.is_unattended(a.invite_input) {
        note = "This invite is not complete. Copy all of it again."
        if whole {
            note = fmt.tprintf("Connects to %s right away. Nobody has to approve it there.", code.name if code.name != "" else "the other computer")
            if conflict, _ := eco.unattended_conflict(&code); conflict {
                y += 10+paragraph(a, 36, y, w-72, "This invite uses another coordinator, which will replace the one of this computer. Devices that you reach through yours may stop answering.", warn)
                action = "Change and connect"
            }
        }
    }
    text(a, {36, y, w-272, 40}, note, muted, 0)
    button(a, {w-216, y, 180, 40}, action, {kind = .Join}, ink, true)
    return y+56
}

// What is left to do after an invite for the agents, before anything else on the page.
joined_banner :: proc(a: ^App, y0: int, host: string) -> int {
    if a.joined != host || a.task.process != nil { return y0 }
    y, w := y0, a.width
    fill(a, {36, y, w-72, 84}, 0x10392f, true, 12)
    text(a, {54, y+14, w-290, 28}, "Paired. One step left", accent)
    text(a, {54, y+42, w-290, 24}, fmt.tprintf("Add the agents of %s to T3 Code on this computer.", host), ink, 0)
    button(a, {w-226, y+22, 172, 40}, "Add to T3 Code", {kind = .T3Add, key = host}, ink, true)
    return y+104
}

// The coordinator as one line, with its key. Empty for none.
relay_text :: proc(r: eco.Saved_Relay) -> string {
    return "" if r.address == "" else fmt.tprintf("%s %s", r.address, r.key)
}

save_relay :: proc(a: ^App) -> bool {
    f := strings.fields(a.draft_relay, context.temp_allocator)
    args: []string
    switch {
    case len(f) == 0: args = {"clear"}
    case len(f) == 2 && a.relay.mapped: args = {"set", f[0], f[1], "--map"}
    case len(f) == 2: args = {"set", f[0], f[1]}
    case: return false
    }
    if eco.relay_settings(args) != 0 { return false }
    if a.server != nil { stop_server(a); start_server(a) }
    return true
}

relay_section :: proc(a: ^App, x, y0, w: int) -> int {
    y := y0
    text(a, {x, y, w, 22}, "Coordinator", accent, 0)
    y += 26
    if eco.env("ECO_RELAY") != "" { text(a, {x, y, w, 26}, "Set by ECO_RELAY", muted, 0); return y+30 }
    field(a, {x, y, w-172, 36}, &a.draft_relay, "IP:port public_key (optional)")
    button(a, {x+w-160, y, 160, 36}, "Save" if a.server == nil else "Save & restart", {kind = .SaveRelay})
    return y+42
}
