// The list of devices and what each one may do on this computer.
package tray

import "core:fmt"
import "core:strings"
import eco ".."

FULL_LABEL :: "Full access: screen, files and terminal"
LIMITS_LABEL :: "Share my usage limits"
CHOOSE :: "Choose from "+THIS

screen_labels :: [?]string{"None", "Watch", "Control"}
folder_labels :: [?]string{"Read", "Edit", "Run"}
folder_masks :: [?]u8{eco.CAP_READ, eco.CAP_READ|eco.CAP_WRITE, eco.CAP_READ|eco.CAP_WRITE|eco.CAP_RUN}
provider_labels :: [?]string{"Codex", "Claude Code", "Antigravity"}

folder_level :: proc(mask: u8) -> int { return 2 if mask & eco.CAP_RUN != 0 else (1 if mask & eco.CAP_WRITE != 0 else 0) }

// Run includes the rest, unless the owner took writing away from a terminal.
level_name :: proc(mask: u8) -> string {
    labels := folder_labels
    return "Read and run" if mask & (eco.CAP_RUN|eco.CAP_WRITE) == eco.CAP_RUN else labels[folder_level(mask)]
}

// The rest of the rights belong to programs, and go with them.
level_mask :: proc(level: int, old: u8) -> u8 {
    masks := folder_masks
    return masks[level] | (old if level == 2 && old & eco.CAP_RUN != 0 else 0)
}

Folder :: struct {name, path: string, mask: u8, once, workspace: bool}
// What a device may do now, saved or only once.
Access :: struct {
    screen: eco.Screen,
    screen_once, full, full_once, agents_once: bool,
    agents: eco.Agent_Grant,
    folders: [dynamic]Folder,
}

device_access :: proc(a: ^App, key: string) -> (r: Access) {
    r.folders = make([dynamic]Folder, context.temp_allocator)
    pub, valid := eco.parse_peer(key)
    i := eco.peer_index(&a.policy, pub)
    if !valid { return }
    if i >= 0 { r.screen, r.full, r.agents = a.policy.peers[i].screen, a.policy.peers[i].full, a.policy.peers[i].agents }
    for name in a.status.once[key] {
        screen := eco.Screen.None
        switch name {
        case eco.REQUEST_PC: if !r.full { r.full, r.full_once = true, true }
        case eco.REQUEST_CONTROL: screen = .Control
        case eco.REQUEST_WATCH: screen = .Watch
        }
        if screen > r.screen { r.screen, r.screen_once = screen, true }
    }
    if once, ok := a.status.agent_once[key]; ok { r.agents, r.agents_once = once, true }
    for &share in a.policy.shares {
        f := Folder{name = share.name, path = share.path, workspace = share.workspace}
        if j := eco.rule_index(&a.policy, pub, share.name); j >= 0 { f.mask = a.policy.rules[j].mask }
        else {
            for name in a.status.once[key] { if name == share.name { f.mask, f.once = share.mask, true } }
        }
        if f.mask != 0 { append(&r.folders, f) }
    }
    return
}

online :: proc(a: ^App, d: ^Device) -> bool {
    return d.key != "" && a.status.sessions[d.key] > 0 || d.host != "" && a.remote_cache[d.host].ok
}

// Where one page goes back from, or the logo.
header :: proc(a: ^App, title := "", color: u32 = 0) {
    if title == "" {
        draw_logo(a, len(a.devices) > 0 && a.broken == "")
        return
    }
    hover := hit_area(a, {8, 6, 32, HEADER-12}, {kind = .Page})
    if hover { fill(a, {12, HEADER/2-H/2, H, H}, control_bg, R) }
    icon(a, .Back, 17, HEADER/2, ink if hover else muted)
    x := 44
    if color != 0 { dot(a, 48, HEADER/2, 3, color); x = 60 }
    text(a, {x, 0, a.width-x-M, HEADER}, title, ink, .Title)
}

devices_page :: proc(a: ^App, y0: int) -> int {
    y := y0+4
    y = trouble_card(a, y)
    y = mac_card(a, y, "")
    if len(a.devices) == 0 {
        text(a, {M, y+90, a.width-2*M, 20}, "No devices yet", muted, center = true)
        pair, invite := button_width(a, "Pair a computer"), button_width(a, "Invite a friend")
        x := (a.width-pair-invite-8)/2
        button(a, {x, y+122, pair, H}, "Pair a computer", {kind = .Page, index = int(Page.Pair)}, .Primary)
        button(a, {x+pair+8, y+122, invite, H}, "Invite a friend", {kind = .Page, index = int(Page.Invite)})
        y += 170
    } else {
        y = device_list(a, y)
    }
    y = invite_rows(a, y)
    return job_rows(a, y)
}

LIST_ROW :: 46
LIST_LINE :: 17
LIST_GAP :: 14
LIST_HEAD :: 24

// What a computer may do on another one. A row is as high as its lines need.
Use :: struct {glyph: Glyph, label: string, once: bool}
Uses :: struct {items: [3]Use, count: int, known: bool}

uses :: proc(full, full_once: bool, screen: eco.Screen, screen_once: bool, folders: []Folder, agents, agents_once: bool) -> (r: Uses) {
    add :: proc(r: ^Uses, use: Use) { r.items[r.count] = use; r.count += 1 }
    r.known = true
    if full { add(&r, {.Terminal, "Full access", full_once}) }
    else {
        if screen != .None { add(&r, {.Pointer if screen == .Control else .Eye, "Control screen" if screen == .Control else "Watch screen", screen_once}) }
        if len(folders) > 0 {
            once := true
            for f in folders { once &&= f.once }
            add(&r, {.Folder, folders[0].name if len(folders) == 1 else fmt.tprintf("%d folders", len(folders)), once})
        }
    }
    if agents { add(&r, {.Spark, "AI accounts", agents_once}) }
    return
}

uses_here :: proc(a: ^App, d: ^Device) -> Uses {
    if d.key == "" { return {} }
    r := device_access(a, d.key)
    return uses(r.full, r.full_once, r.screen, r.screen_once, r.folders[:], r.agents != {}, r.agents_once)
}

// The last answer of this run counts while the other computer is away. Without one there is nothing to say.
uses_there :: proc(a: ^App, d: ^Device) -> Uses {
    cached := a.remote_cache[d.host] if d.host != "" else {}
    if !cached.seen { return {} }
    r := parse_allowed(cached.text)
    folders := make([dynamic]Folder, context.temp_allocator)
    for f in r.folders { append(&folders, Folder{name = f.name}) }
    return uses(r.full, false, .Control if r.control else (.Watch if r.view else .None), false, folders[:], r.agents != "", false)
}

// Where the columns of the list start, and how wide the last two are.
list_columns :: proc(a: ^App) -> (here, there, w: int) {
    w = (a.width-2*X-2*LIST_GAP)*100/305
    there = a.width-X-w
    return there-LIST_GAP-w, there, w
}

device_list :: proc(a: ^App, y0: int) -> int {
    here, there, w := list_columns(a)
    rows := make([][2]Uses, len(a.devices), context.temp_allocator)
    height := 2*PAD
    tall :: proc(row: [2]Uses) -> int { return max(LIST_ROW, max(row[0].count, row[1].count)*LIST_LINE+10) }
    for &d, i in a.devices { rows[i] = {uses_here(a, &d), uses_there(a, &d)}; height += tall(rows[i]) }
    end, clip := y0+LIST_HEAD+height, a.clip
    // The headings stay while their rows go by.
    head := min(max(y0, clip.y+4), end-LIST_HEAD)
    text(a, {here, head, w, 18}, "They can use here", muted, .Small)
    text(a, {there, head, w, 18}, "You can use there", muted, .Small)
    top := max(clip.y, head+LIST_HEAD-2)
    set_clip(a, {clip.x, top, clip.w, clip.y+clip.h-top})
    y := y0+LIST_HEAD
    fill(a, {M, y, a.width-2*M, height}, card, CARD_R)
    y += PAD
    for &d, i in a.devices { device_row(a, y, tall(rows[i]), &d, rows[i], i == 0); y += tall(rows[i]) }
    set_clip(a, clip)
    return end+GAP
}

device_row :: proc(a: ^App, y, h: int, d: ^Device, row: [2]Uses, first: bool) {
    under: u32 = card
    if hit_area(a, {M, y, a.width-2*M, h}, {kind = .Device, key = device_id(d)}) {
        under = control_bg
        fill(a, {M+4, y+2, a.width-2*M-8, h-4}, under, R)
    } else if !first { rule(a, y) }
    here, there, w := list_columns(a)
    up, middle := online(a, d), y+h/2
    icon(a, .Computer, X, middle, ink if up else muted, 20)
    dot(a, X+18, middle+6, 5, under)
    dot(a, X+18, middle+6, 3, accent if up else switch_off)
    name := Box{X+31, middle-17, here-LIST_GAP-X-31, 18}
    text(a, name, d.name)
    waits := !up && d.host != "" && !a.remote_cache[d.host].known
    text(a, {name.x, middle, name.w, 16}, "Online" if up else ("Connecting…" if waits else "Offline"), muted, .Small)
    for i in 0..<2 {
        cell := row[i]
        x := there if i == 1 else here
        if cell.known && cell.count == 0 { text(a, {x, middle-LIST_LINE/2, w, LIST_LINE}, "Nothing", 0x7d9392, .Small) }
        for use, j in cell.items[:cell.count] {
            line := middle-cell.count*LIST_LINE/2+j*LIST_LINE
            icon(a, use.glyph, x, line+LIST_LINE/2, warn if use.once else accent, 13)
            text(a, {x+19, line, w-19, LIST_LINE}, use.label, warn if use.once else ink, .Small)
        }
    }
}

// The commands of other devices that still run here.
job_rows :: proc(a: ^App, y0: int) -> int {
    if len(a.jobs) == 0 { return y0 }
    y := section(a, y0, "Running here")
    fill(a, {M, y, a.width-2*M, len(a.jobs)*SUB+2*PAD}, card, CARD_R)
    for job, i in a.jobs {
        ry, right := y+PAD+i*SUB, a.width-X
        button_left(a, &right, ry+SUB/2, "Stop", {kind = .Kill, key = job.path}, .Danger)
        kind := "Terminal" if job.tty else "Command"
        name := device_name(a, job.owner, "a removed device")
        row(a, ry, SUB, .Terminal, fmt.tprintf("%s of %s", kind, name), right = right, first = i == 0)
    }
    return y+len(a.jobs)*SUB+2*PAD+GAP
}

section :: proc(a: ^App, y: int, label: string) -> int {
    text(a, {X, y, a.width-2*X, 18}, label, muted, .Small)
    return y+22
}

// Who may do what on which computer. The name gives way when it is long.
direction :: proc(a: ^App, y: int, before, name, after: string) -> int {
    name, room := name, a.width-2*X-text_width(a, before)-text_width(a, after)
    if text_width(a, name) > room {
        for name != "" && text_width(a, name)+text_width(a, "…") > room { name = name[:len(name)-1]; for name != "" && name[len(name)-1] >= 0x80 { name = name[:len(name)-1] } }
        name = fmt.tprintf("%s…", name)
    }
    text(a, {X, y, a.width-2*X, 20}, fmt.tprintf("%s%s%s", before, name, after))
    return y+26
}

device_page :: proc(a: ^App, y0: int) -> int {
    d := find_device(a, a.device)
    if d == nil { return y0 }
    y := y0
    if d.key != "" {
        y = direction(a, y, "What ", d.name, " can do on "+THIS)
        y = access_card(a, y, d)
        y = mac_card(a, y, d.key)
    }
    if d.host != "" {
        y = direction(a, y, "What you can do on ", d.name, "")
        y = remote_card(a, y, d)
    }
    // The words end where those of the cards do.
    right, height := a.width-X+6, H
    if a.confirm == .Forget {
        right -= 6
        a.base = bg
        ask_left(a, &right, y+H/2, button_width(a, "Remove device", .Quiet), "Remove", {kind = .Forget, key = device_id(d)})
        a.base = card
        height = wrapped(a, X, y, right-X, "You would have to pair again.", warn)
    } else { button_left(a, &right, y+H/2, "Remove device", {kind = .Confirm, index = int(Confirm.Forget)}, .Quiet) }
    // Over everything else.
    #partial switch a.menu {
    case .Folders: if r := device_access(a, d.key); !r.full { folder_menu(a, a.menu_at, d.key, r.folders[:]) }
    case .Agents: agents_menu(a, a.menu_at, d)
    }
    return y+height+GAP
}

access_card :: proc(a: ^App, y0: int, d: ^Device) -> int {
    r, y := device_access(a, d.key), y0
    accounts := r.agents != {}
    // Full access covers the screen and the folders. Their values are kept for when it goes.
    height := (2*ROW if r.full else 4*ROW+len(r.folders)*SUB)+2*PAD+(SUB if accounts else 0)
    fill(a, {M, y, a.width-2*M, height}, card, CARD_R)
    y += PAD
    if a.menu == .Folders { a.menu_at = y+ROW+ROW/2 }
    if !r.full {
        right := a.width-X
        labels := screen_labels
        segment_left(a, &right, y+ROW/2, labels[:], int(r.screen), {kind = .Screen, key = d.key}, true)
        if r.screen_once { note_left(a, &right, y+ROW/2, "Once") }
        row(a, y, ROW, .Pointer if r.screen == .Control else .Eye, "Screen", r.screen != .None, right, true)
        y += ROW
        right = a.width-X
        button_left(a, &right, y+ROW/2, "Add folder", {kind = .Menu, index = int(Menu.Folders)}, glyph = .Plus)
        row(a, y, ROW, .Folder, "Folders", len(r.folders) > 0, right)
        y += ROW
        // A little closer to their heading than to the rule under them.
        for &f in r.folders { folder_row(a, y-2, d.key, &f); y += SUB }
    }
    in_folder := fmt.tprintf("Only in %s", r.agents.share) if r.agents.share != "" else ""
    switch_row(a, y, .Spark, "Use my AI accounts", accounts, {kind = .Accounts, key = d.key, index = int(!accounts)},
               "Once" if r.agents_once else in_folder, r.full)
    y += ROW
    if accounts {
        mask := provider_mask(r.agents)
        a.dim = r.agents_once
        x := provider_chips(a, L, y+H/2, mask, {kind = .Provider, key = d.key})
        chip(a, x+6, y+H/2, LIMITS_LABEL, !r.agents.no_usage, {kind = .Provider, key = d.key, index = 3})
        a.dim = false
        y += SUB
    }
    switch_row(a, y, .Terminal, FULL_LABEL, r.full, {kind = .Full, key = d.key, index = int(!r.full)}, "Once" if r.full_once else "")
    return y0+height+GAP
}

folder_row :: proc(a: ^App, y: int, key: string, f: ^Folder) {
    right := a.width-X
    if a.confirm == .Workspace && a.confirm_name == f.name {
        // Its files go too, and they can be many.
        ask_left(a, &right, y+SUB/2, 0, "Delete files", {kind = .DropShare, value = f.name}, "Keep files", {kind = .Revoke, key = key, value = f.name})
        text(a, {L, y, right-L, SUB}, f.name)
        return
    }
    if f.once { cross_left(a, &right, y+SUB/2, {kind = .EndOnce, key = key, value = f.name}) }
    else if f.workspace { cross_left(a, &right, y+SUB/2, {kind = .Confirm, index = int(Confirm.Workspace), value = f.name}) }
    else { cross_left(a, &right, y+SUB/2, {kind = .Revoke, key = key, value = f.name}) }
    level_left(a, &right, y+SUB/2, fmt.tprintf("%s/%s", key, f.name), f.mask, {kind = .Folder, key = key, value = f.name})
    if f.once { note_left(a, &right, y+SUB/2, "Once") }
    else if f.mask & eco.CAP_RUN != 0 {
        right -= chip_width(a, "Network")
        _ = chip(a, right, y+SUB/2, "Network", f.mask & eco.CAP_NET != 0, {kind = .Network, key = key, value = f.name})
        right -= GAP
    }
    text(a, {L, y, right-L, SUB}, f.name)
    // The rest of the row says which folder it is.
    w := min(text_width(a, f.name), right-L)
    if !a.dim && a.menu == .None && inside({L, y, right-L, SUB}, a.mx, a.my) && inside(a.clip, a.mx, a.my) {
        text(a, {L+w+10, y, right-L-w-10, SUB}, f.path, muted, .Small)
    }
}

provider_mask :: proc(g: eco.Agent_Grant) -> (mask: u8) {
    for name, i in ([?]string{"codex", "claude", "agy"}) { if strings.contains(g.providers, name) { mask |= 1<<uint(i) } }
    return
}

chip_width :: proc(p: ^Pane, label: string) -> int { return text_width(p, label, .Small)+18 }

chip :: proc(p: ^Pane, x, y: int, label: string, on: bool, intent: Intent) -> int {
    r := Box{x, y-11, chip_width(p, label), 22}
    hover := hit_area(p, grow(r), intent)
    fill(p, r, chosen_bg if on else (hover_bg if hover else control_bg), R)
    text(p, r, label, chosen if on else (ink if hover else 0xa1b7b6), .Small, true)
    return x+r.w+5
}

provider_chips :: proc(p: ^Pane, x0, y: int, mask: u8, intent: Intent) -> int {
    x := x0
    for label, i in provider_labels {
        intent := intent
        intent.index = i
        x = chip(p, x, y, label, mask & (1<<uint(i)) != 0, intent)
    }
    return x
}

Menu_Item :: struct {label: string, glyph: Glyph, intent, drop: Intent}
MENU_ROW :: 28
MENU_W :: 236
MENU_MAX :: 8

// Under the button whose middle is at y0, or over it when there is no room below.
draw_menu :: proc(a: ^App, y0: int, items: []Menu_Item, last: ^Menu_Item = nil, title := "") {
    a.menu_first = clamp(a.menu_first, 0, max(0, len(items)-MENU_MAX))
    shown := items[a.menu_first:min(len(items), a.menu_first+MENU_MAX)]
    extra := 0 if last == nil else 1
    asking := -1 // the row that the question about its files goes under
    for item, i in shown { if a.confirm == .Workspace && item.drop.kind == .Confirm && item.drop.value == a.confirm_name { asking = i } }
    head := 24 if title != "" else 0
    h := head+(len(shown)+extra+int(asking >= 0))*MENU_ROW+10
    y := y0+H/2+3
    if y+h > a.height-8 { y = max(a.clip.y+4, y0-H/2-3-h) }
    r := Box{a.width-X-MENU_W, y, MENU_W, h}
    a.cover, a.on_top = r, true
    defer a.on_top = false
    fill(a, {r.x-1, r.y, r.w+2, r.h+2}, 0x0a1213, CARD_R)
    fill(a, r, menu_bg, CARD_R-1)
    text(a, {r.x+13, r.y+5, r.w-26, head}, title, muted, .Small)
    top := r.y+5+head
    for i in 0..<len(shown)+extra {
        item := shown[i] if i < len(shown) else last^
        part := Box{r.x+5, top, r.w-10, MENU_ROW}
        top += MENU_ROW
        if hit_area(a, part, item.intent) { fill(a, part, hover_bg, R-1) }
        icon(a, item.glyph, part.x+8, part.y+MENU_ROW/2, ink)
        right := part.x+part.w-6
        if item.drop.kind != .None && i != asking && inside(part, a.mx, a.my) { cross_left(a, &right, part.y+MENU_ROW/2, item.drop) }
        text(a, {part.x+ICON+16, part.y, right-part.x-ICON-16, MENU_ROW}, item.label)
        if i != asking { continue }
        right, a.base = part.x+part.w-2, menu_bg
        ask_left(a, &right, top+MENU_ROW/2, 0, "Delete files", {kind = .DropShare, value = a.confirm_name})
        a.base = card
        top += MENU_ROW
    }
    if len(items) > MENU_MAX {
        track := MENU_MAX*MENU_ROW
        fill(a, {r.x+r.w-4, r.y+5+head+track*a.menu_first/len(items), 3, track*MENU_MAX/len(items)}, switch_off, 1)
    }
}

share_used :: proc(a: ^App, name: string) -> bool {
    for rule in a.policy.rules { if rule.name == name { return true } }
    return false
}

// What is shared already, except what this device has and the sandboxes of others.
folder_menu :: proc(a: ^App, y: int, key: string, has: []Folder) {
    items := make([dynamic]Menu_Item, context.temp_allocator)
    next: for share in a.policy.shares {
        for f in has { if f.name == share.name { continue next } }
        used := share_used(a, share.name)
        if used && share.workspace { continue }
        item := Menu_Item{label = share.name, glyph = .Folder, intent = {kind = .AddFolder, key = key, value = share.name}}
        if share.workspace { item.drop = {kind = .Confirm, index = int(Confirm.Workspace), value = share.name} }
        else if !used { item.drop = {kind = .DropShare, value = share.name} }
        append(&items, item)
    }
    choose := Menu_Item{label = CHOOSE, glyph = .Plus, intent = {kind = .Browse, key = key}}
    draw_menu(a, y, items[:], &choose)
}

// macOS keeps two switches of its own. Mention them only when a device needs them and they are off.
MAC_TITLE :: "macOS also has to let Eco share this screen"
mac_missing :: proc(a: ^App) -> bool { return mac_rows(a) > 0 }

mac_needs :: proc(a: ^App) -> (screen, input: bool) {
    watch, control := screen_devices(a)
    return ODIN_OS == .Darwin && a.mac_known && watch && !a.mac_screen, ODIN_OS == .Darwin && a.mac_known && control && !a.mac_input
}

mac_rows :: proc(a: ^App) -> int { screen, input := mac_needs(a); return int(screen)+int(input) }

// Only the first one that is missing stands out.
MAC_ROW :: 32
mac_switches :: proc(a: ^App, p: ^Pane, x, y0, end: int, size := Size.Body) {
    screen, input := mac_needs(a)
    y, style := y0, Style.Primary
    for missing, i in ([2]bool{screen, input}) {
        if !missing { continue }
        right := end
        button_left(p, &right, y+MAC_ROW/2, "Settings" if a.mac_asked[i] else "Allow", {kind = .MacAllow, index = i, key = "input" if i == 1 else "screen"}, style)
        text(p, {x, y, right-x, MAC_ROW}, "Accessibility, for mouse and keyboard" if i == 1 else "Screen Recording", size = size)
        y += MAC_ROW
        style = .Normal
    }
}

// On the list, and on the page of a device that needs it.
mac_card :: proc(a: ^App, y: int, key: string) -> int {
    rows := mac_rows(a)
    if key != "" { if r := device_access(a, key); r.screen == .None && !r.full { rows = 0 } }
    if rows == 0 { return y }
    height := ROW+MAC_ROW*rows+2*PAD
    fill(a, {M, y, a.width-2*M, height}, warn_bg, CARD_R)
    icon(a, .Warn, X, y+PAD+ROW/2, warn)
    text(a, {L, y+PAD, a.width-X-L, ROW}, MAC_TITLE, warn)
    mac_switches(a, a, L, y+PAD+ROW-2, a.width-X)
    return y+height+GAP
}

trouble_card :: proc(a: ^App, y: int) -> int {
    if a.trouble == "" { return y }
    right := a.width-X
    room := right-L-button_width(a, "Try again")-8-(button_width(a, "Change address")+8 if a.trouble_address else 0)
    height := max(ROW+2*PAD, paragraph(a, 0, 0, room, a.trouble, draw = false)+20)
    fill(a, {M, y, a.width-2*M, height}, warn_bg, CARD_R)
    button_left(a, &right, y+height/2, "Try again", {kind = .Start})
    if a.trouble_address { button_left(a, &right, y+height/2, "Change address", {kind = .Page, index = int(Page.Settings), field = &a.draft_address}) }
    icon(a, .Warn, X, y+height/2, warn)
    _ = wrapped(a, L, y+(height-max(H, height-20))/2, room, a.trouble, warn)
    return y+height+GAP
}
