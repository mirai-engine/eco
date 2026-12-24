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
    rights, life: int,
    name: string,
}

OFFER_LIMITS :: 3 // the bit that shares the subscription limits

offer_kinds :: [?]string{"My AI accounts", "A new empty folder", "One of my folders", "Full access"}
offer_lives :: [?]string{"1h", "24h", "7d"}
offer_life_labels :: [?]string{"1 hour", "24 hours", "7 days"}

// What this invite would give. False while something is not chosen.
offer_grant :: proc(o: ^Offer) -> (g: eco.Invite_Grant, ok: bool) {
    rights := folder_masks
    g.kind = o.kind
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
}

copy_invite :: proc(a: ^App) {
    if !s.SetClipboardText(z(a.invite_code)) { notice(a, "Eco cannot use the clipboard here.") }
}

open_invites :: proc(a: ^App) -> int {
    count, now := 0, eco.unix_now()
    for &v in a.invites { if eco.invite_unused(&v, now) { count += 1 } }
    return count
}

provider_names :: proc(value: string) -> string {
    names := make([dynamic]string, context.temp_allocator)
    for label, i in provider_labels { if provider_mask({providers = value}) & (1<<uint(i)) != 0 { append(&names, label) } }
    return strings.join(names[:], ", ", context.temp_allocator)
}

invite_summary :: proc(g: eco.Invite_Grant) -> string {
    labels := folder_labels
    switch g.kind {
    case .Agents: return provider_names(g.what)
    case .Workspace: return "A new empty folder"
    case .Share: return fmt.tprintf("%s, %s", g.what, strings.to_lower(labels[folder_level(g.mask)], context.temp_allocator))
    case .Full: return "Full access"
    }
    return ""
}

time_left :: proc(seconds: u64) -> string {
    minutes := (seconds+59)/60
    if minutes >= 2880 { return fmt.tprintf("%d days", (minutes+720)/1440) }
    if minutes >= 120 { return fmt.tprintf("%d hours", (minutes+30)/60) }
    return fmt.tprintf("%d min", minutes)
}

invite_rows :: proc(a: ^App, y0: int) -> int {
    y, now, count := y0, eco.unix_now(), open_invites(a)
    if count == 0 { return y }
    y = section(a, y, "Invites not used yet")
    fill(a, {24, y, a.width-48, count*ROW+8}, card, 12)
    y += 4
    first := true
    for &v in a.invites {
        if !eco.invite_unused(&v, now) { continue }
        if !first { rule(a, y) }
        first = false
        right := a.width-42
        button_left(a, &right, y+ROW/2, "Revoke", {kind = .RevokeInvite, key = eco.invite_id(&v)}, .Danger)
        note_left(a, &right, y+ROW/2, time_left(v.expires-now), muted)
        summary := invite_summary(v.grant)
        text(a, {42, y, right-42, ROW}, fmt.tprintf("%s: %s", v.name, summary) if v.name != "" else summary)
        y += ROW
    }
    return y+20
}

invite_page :: proc(a: ^App, y0: int) -> int {
    y, w, o := y0, a.width, &a.offer
    if a.invite_code != "" {
        fill(a, {24, y, w-48, 66}, POPUP_BG, 12)
        right := w-42
        button_left(a, &right, y+33, "Copy again", {kind = .CopyInvite})
        text(a, {42, y, right-42, 66}, "Copied. Send it to one person, it works once.", accent)
        y += 82
    }
    kinds, labels, lives := offer_kinds, folder_labels, offer_life_labels
    x := 24+segment_width(a, kinds[:])
    segment_left(a, &x, y+17, kinds[:], int(o.kind), {kind = .OfferKind})
    y += 50
    start := y
    runs := o.kind == .Workspace || o.kind == .Share && o.rights == 2
    lines := 2
    if o.kind == .Agents || o.kind == .Workspace { lines += 1 }
    if o.kind == .Share { lines += max(1, len(a.policy.shares))+1+int(runs) }
    fill(a, {24, y, w-48, lines*48+16}, card, 12)
    y += 8
    label :: proc(a: ^App, y: int, name: string) { text(a, {42, y, 110, 48}, name, muted) }
    extras :: proc(a: ^App, y: int) {
        label(a, y, "Programs can")
        x := chip(a, 160, y+24, "Use the network", a.offer.extras & eco.CAP_NET != 0, {kind = .OfferExtra, index = int(eco.CAP_NET)})
        _ = chip(a, x, y+24, "Use the GPU", a.offer.extras & eco.CAP_GPU != 0, {kind = .OfferExtra, index = int(eco.CAP_GPU)})
    }
    switch o.kind {
    case .Agents:
        label(a, y, "Accounts")
        x = provider_chips(a, 160, y+24, o.agents, {kind = .OfferAgent})
        _ = chip(a, x+8, y+24, "Show my limits", o.agents & (1<<OFFER_LIMITS) != 0, {kind = .OfferAgent, index = OFFER_LIMITS})
        y += 48
    case .Workspace: extras(a, y); y += 48
    case .Share:
        label(a, y, "Folder")
        right := w-42
        if len(a.policy.shares) == 0 {
            button(a, {160, y+7, button_width(a, "Choose a folder"), 34}, "Choose a folder", {kind = .Browse})
            y += 48
        }
        for share in a.policy.shares {
            on := o.share == share.name
            hover := hit_area(a, {152, y+4, w-194, 40}, {kind = .OfferShare, value = share.name})
            if on || hover { fill(a, {152, y+4, w-194, 40}, chosen_bg if on else control_bg, 9) }
            text(a, {164, y, 200, 48}, share.name, chosen if on else ink)
            text(a, {372, y+1, w-430, 48}, share.path, muted, .Small)
            y += 48
        }
        label(a, y, "They can")
        x = 160+segment_width(a, labels[:])
        segment_left(a, &x, y+24, labels[:], o.rights, {kind = .OfferRights})
        y += 48
        if runs { extras(a, y); y += 48 }
    case .Full:
    }
    label(a, y, "Valid for")
    x = 160+segment_width(a, lives[:])
    segment_left(a, &x, y+24, lives[:], o.life, {kind = .OfferLife})
    y += 48
    label(a, y, "Name")
    field(a, {160, y+6, w-202, 36}, &o.name, "Optional", {kind = .CreateInvite})
    y = start+lines*48+16+12
    right := w-24
    _, ready := offer_grant(o)
    if a.confirm == .Invite {
        button_left(a, &right, y+17, "Create it", {kind = .CreateInvite}, .Danger)
        button_left(a, &right, y+17, "Cancel", {kind = .Cancel}, .Quiet)
        text(a, {28, y, right-28, 34}, "Whoever has this code can do anything here.", warn)
    } else {
        a.dim, a.base = !ready, bg
        button_left(a, &right, y+17, "Create and copy", {kind = .CreateInvite}, .Primary)
        a.dim, a.base = false, card
        if a.relay.address == "" && eco.env("ECO_RELAY") == "" { text(a, {28, y, right-28, 34}, "Works on your network only. A coordinator, in Settings, takes it further.", muted, .Small) }
    }
    return invite_rows(a, y+58)
}
