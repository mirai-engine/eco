package tray

import "core:fmt"
import "core:strings"
import "core:net"
import eco ".."

// The invite that the owner is making.
Offer :: struct {
    kind: eco.Invite_Kind,
    agents: u8,   // of agent_names, and LIMITS
    share: string,
    network: bool, // for what runs in the folder
    rights, life: int,
    name: string,
}

offer_kinds :: [?]string{"My AI accounts", "A new empty folder", "One of my folders", "Full access"}
offer_lives :: [?]string{"1h", "24h", "7d"}
offer_life_labels :: [?]string{"1 hour", "24 hours", "7 days"}

// What this invite would give. False while something is not chosen.
offer_grant :: proc(o: ^Offer) -> (g: eco.Invite_Grant, ok: bool) {
    rights, network := folder_masks, eco.CAP_NET if o.network else u8(0)
    g.kind = o.kind
    switch o.kind {
    case .Agents:
        g.what, g.no_usage = chosen_agents(o.agents), o.agents & LIMITS == 0
        return g, g.what != ""
    case .Workspace:
        g.mask = eco.WORKSPACE_RIGHTS | network
        return g, true
    case .Share:
        g.what, g.mask = o.share, rights[o.rights]
        if g.mask & eco.CAP_RUN != 0 { g.mask |= network }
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
    put_clipboard(a, code)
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
    fill(a, {M, y, a.width-2*M, count*ROW+2*PAD}, card, CARD_R)
    y += PAD
    first := true
    for &v in a.invites {
        if !eco.invite_unused(&v, now) { continue }
        if !first { rule(a, y) }
        first = false
        right := a.width-X
        button_left(a, &right, y+ROW/2, "Revoke", {kind = .RevokeInvite, key = eco.invite_id(&v)}, .Danger)
        note_left(a, &right, y+ROW/2, time_left(v.expires-now), muted)
        summary := invite_summary(v.grant)
        text(a, {X, y, right-X, ROW}, fmt.tprintf("%s: %s", v.name, summary) if v.name != "" else summary)
        y += ROW
    }
    return y+PAD+GAP
}

invite_page :: proc(a: ^App, y0: int) -> int {
    y, w, o := y0, a.width, &a.offer
    if a.invite_code != "" {
        fill(a, {M, y, w-2*M, ROW+2*PAD}, POPUP_BG, CARD_R)
        right := w-X
        copy_left(a, &right, y+PAD+ROW/2, "Copy again", a.invite_code, {kind = .CopyInvite})
        text(a, {X, y+PAD, right-X, ROW}, "Copied. Send it to one person, it works once.", accent)
        y += ROW+2*PAD+GAP
    }
    kinds, labels, lives := offer_kinds, folder_labels, offer_life_labels
    x := M+segment_width(a, kinds[:])
    segment_left(a, &x, y+H/2, kinds[:], int(o.kind), {kind = .OfferKind})
    y += H+GAP
    start := y
    runs := o.rights == 2
    lines := 2
    if o.kind == .Agents || o.kind == .Workspace { lines += 1 }
    // The last chip goes under the others when it does not fit.
    chips := COLUMN+chip_width(a, LIMITS_LABEL)+6
    for name in provider_labels { chips += chip_width(a, name)+5 }
    under := o.kind == .Agents && chips > w-X
    lines += int(under)
    if o.kind == .Share { lines += max(1, len(a.policy.shares))+1 }
    fill(a, {M, y, w-2*M, lines*SUB+12}, card, CARD_R)
    y += 6
    label :: proc(a: ^App, y: int, name: string) { text(a, {X, y, COLUMN-X, SUB}, name, muted) }
    switch o.kind {
    case .Agents:
        label(a, y, "Accounts")
        x = provider_chips(a, COLUMN, y+SUB/2, o.agents, {kind = .OfferAgent})
        if under { x = COLUMN-6; y += SUB }
        _ = chip(a, x+6, y+SUB/2, LIMITS_LABEL, o.agents & LIMITS != 0, {kind = .OfferAgent, index = 3})
        y += SUB
    case .Workspace:
        label(a, y, "They can")
        text(a, {COLUMN, y, 200, SUB}, labels[2])
        _ = chip(a, COLUMN+text_width(a, labels[2])+GAP, y+SUB/2, "Network", o.network, {kind = .OfferNetwork})
        y += SUB
    case .Share:
        label(a, y, "Folder")
        right := w-X
        if len(a.policy.shares) == 0 {
            button(a, {COLUMN, y+(SUB-H)/2, button_width(a, "Choose a folder"), H}, "Choose a folder", {kind = .Browse})
            y += SUB
        }
        for share in a.policy.shares {
            on := o.share == share.name
            line := Box{COLUMN, y+2, w-X-COLUMN, SUB-4}
            hover := hit_area(a, line, {kind = .OfferShare, value = share.name})
            if on || hover { fill(a, line, chosen_bg if on else control_bg, R) }
            name := min(text_width(a, share.name), line.w/2)
            text(a, {COLUMN+9, y, name, SUB}, share.name, chosen if on else ink)
            text(a, {COLUMN+name+19, y, line.w-name-28, SUB}, share.path, muted, .Small)
            y += SUB
        }
        label(a, y, "They can")
        x = COLUMN+segment_width(a, labels[:])
        segment_left(a, &x, y+SUB/2, labels[:], o.rights, {kind = .OfferRights})
        if runs { _ = chip(a, COLUMN+segment_width(a, labels[:])+8, y+SUB/2, "Network", o.network, {kind = .OfferNetwork}) }
        y += SUB
    case .Full:
    }
    label(a, y, "Valid for")
    x = COLUMN+segment_width(a, lives[:])
    segment_left(a, &x, y+SUB/2, lives[:], o.life, {kind = .OfferLife})
    y += SUB
    label(a, y, "Name")
    field(a, {COLUMN, y+(SUB-H)/2, w-X-COLUMN, H}, &o.name, "Optional", {kind = .CreateInvite})
    y = start+lines*SUB+12+GAP
    right, height := w-M, H
    _, ready := offer_grant(o)
    if a.confirm == .Invite {
        a.base = bg
        ask_left(a, &right, y+H/2, button_width(a, "Create and copy"), "Create it", {kind = .CreateInvite})
        a.base = card
        height = wrapped(a, X, y, right-X, "Whoever has this code can do anything here.", warn)
    } else {
        a.dim, a.base = !ready, bg
        button_left(a, &right, y+H/2, "Create and copy", {kind = .CreateInvite}, .Primary)
        a.dim, a.base = false, card
        if !has_coordinator(a) {
            only :: "Works on your network only."
            text(a, {X, y, right-X, H}, only, muted, .Small)
            if !external(a) {
                button(a, {X+text_width(a, only, .Small)+10, y, button_width(a, "Set coordinator"), H}, "Set coordinator",
                       {kind = .Page, index = int(Page.Settings), field = &a.draft_relay})
            }
        }
    }
    return invite_rows(a, y+height+GAP+4)
}
