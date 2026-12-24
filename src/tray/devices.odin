// The list of devices and what each one may do on this computer.
package tray

import "core:fmt"
import "core:strings"
import eco ".."

screen_labels :: [?]string{"None", "Watch", "Control"}
folder_labels :: [?]string{"Read", "Edit", "Edit and run"}
folder_masks :: [?]u8{eco.CAP_READ, eco.CAP_READ|eco.CAP_WRITE, eco.CAP_READ|eco.CAP_WRITE|eco.CAP_RUN}
provider_labels :: [?]string{"Codex", "Claude Code", "Antigravity"}

folder_level :: proc(mask: u8) -> int { return 2 if mask & eco.CAP_RUN != 0 else (1 if mask & eco.CAP_WRITE != 0 else 0) }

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

HEADER :: 66
// Where one page goes back from, or the logo.
header :: proc(a: ^App, title := "", color: u32 = 0) {
    if title == "" { draw_logo(a); return }
    hover := hit_area(a, {12, 14, 34, 38}, {kind = .Page})
    if hover { fill(a, {14, 18, 30, 30}, control_bg, 8) }
    icon(a, .Back, 20, HEADER/2, ink if hover else muted)
    x := 54
    if color != 0 { dot(a, 58, HEADER/2, 4, color); x = 74 }
    text(a, {x, 0, a.width-x-24, HEADER}, title, ink, .Title)
}

devices_page :: proc(a: ^App, y0: int) -> int {
    y := y0+8
    y = trouble_card(a, y)
    y = mac_card(a, y, "")
    if len(a.devices) == 0 {
        text(a, {24, y+96, a.width-48, 30}, "No devices yet", muted, .Large, true)
        pair, invite := button_width(a, "Pair a computer"), button_width(a, "Invite a friend")
        x := (a.width-pair-invite-10)/2
        button(a, {x, y+142, pair, 34}, "Pair a computer", {kind = .Page, index = int(Page.Pair)}, .Primary)
        button(a, {x+pair+10, y+142, invite, 34}, "Invite a friend", {kind = .Page, index = int(Page.Invite)})
        y += 200
    } else {
        fill(a, {24, y, a.width-48, len(a.devices)*ROW+8}, card, 12)
        for &d, i in a.devices { device_row(a, y+4+i*ROW, &d, i == 0) }
        y += len(a.devices)*ROW+8+16
    }
    y = invite_rows(a, y)
    return job_rows(a, y)
}

device_row :: proc(a: ^App, y: int, d: ^Device, first: bool) {
    if hit_area(a, {24, y, a.width-48, ROW}, {kind = .Device, key = device_id(d)}) { fill(a, {28, y+2, a.width-56, ROW-4}, control_bg, 9) }
    else if !first { rule(a, y) }
    dot(a, 46, y+ROW/2, 4, accent if online(a, d) else switch_off)
    right := a.width-42
    if d.key != "" {
        mark :: proc(a: ^App, right: ^int, y: int, glyph: Glyph, once: bool, count := "") {
            color: u32 = warn if once else accent
            if count != "" { note_left(a, right, y, count, color); right^ += 7 }
            icon(a, glyph, right^-17, y, color)
            right^ -= 17+18
        }
        r := device_access(a, d.key)
        middle := y+ROW/2
        if r.full { mark(a, &right, middle, .Terminal, r.full_once) }
        if r.agents != {} { mark(a, &right, middle, .Spark, r.agents_once) }
        if !r.full && len(r.folders) > 0 {
            once := true
            for f in r.folders { once &&= f.once }
            mark(a, &right, middle, .Folder, once, fmt.tprintf("%d", len(r.folders)))
        }
        if !r.full && r.screen != .None { mark(a, &right, middle, .Pointer if r.screen == .Control else .Eye, r.screen_once) }
    }
    text(a, {66, y, right-66, ROW}, d.name)
}

// The commands of other devices that still run here.
job_rows :: proc(a: ^App, y0: int) -> int {
    if len(a.jobs) == 0 { return y0 }
    y := section(a, y0, "Running here")
    fill(a, {24, y, a.width-48, len(a.jobs)*SUB+8}, card, 12)
    for job, i in a.jobs {
        ry, right := y+4+i*SUB, a.width-42
        button_left(a, &right, ry+SUB/2, "Stop", {kind = .Kill, key = job.path}, .Danger)
        kind := "Terminal" if job.tty else "Command"
        name := device_name(a, job.owner, "a removed device")
        row(a, ry, SUB, .Terminal, fmt.tprintf("%s of %s", kind, name), right = right, first = i == 0)
    }
    return y+len(a.jobs)*SUB+24
}

section :: proc(a: ^App, y: int, label: string) -> int {
    text(a, {28, y, a.width-56, 24}, label, muted, .Small)
    return y+28
}

device_page :: proc(a: ^App, y0: int) -> int {
    d := find_device(a, a.device)
    if d == nil { return y0 }
    y, both := y0, d.key != "" && d.host != ""
    if d.key != "" {
        if both { y = section(a, y, fmt.tprintf("%s on %s", d.name, THIS)) }
        y = access_card(a, y, d)
        y = mac_card(a, y, d.key)
    }
    if d.host != "" {
        if both { y = section(a, y, fmt.tprintf("You on %s", d.name)) }
        y = remote_card(a, y, d)
    }
    right := a.width-24
    if a.confirm == .Forget {
        button_left(a, &right, y+17, "Remove", {kind = .Forget, key = device_id(d)}, .Danger)
        button_left(a, &right, y+17, "Cancel", {kind = .Cancel}, .Quiet)
        text(a, {28, y, right-28, 34}, fmt.tprintf("Remove %s? You would have to pair again.", d.name), warn)
    } else { button_left(a, &right, y+17, "Remove device", {kind = .Confirm, index = int(Confirm.Forget)}, .Quiet) }
    return y+50
}

access_card :: proc(a: ^App, y0: int, d: ^Device) -> int {
    r, y := device_access(a, d.key), y0
    accounts := r.agents != {}
    height := 4*ROW+len(r.folders)*SUB+8+(SUB if accounts else 0)
    fill(a, {24, y, a.width-48, height}, card, 12)
    y += 4
    // Full access covers these. They count again without it.
    a.dim = r.full
    right := a.width-42
    labels := screen_labels
    segment_left(a, &right, y+ROW/2, labels[:], int(r.screen), {kind = .Screen, key = d.key}, true)
    if r.screen_once { note_left(a, &right, y+ROW/2, "Once") }
    row(a, y, ROW, .Pointer if r.screen == .Control else .Eye, "Screen", r.screen != .None, right, true)
    y += ROW
    right = a.width-42
    button_left(a, &right, y+ROW/2, "Add folder", {kind = .Menu, index = int(Menu.Folders)}, glyph = .Plus)
    row(a, y, ROW, .Folder, "Folders", len(r.folders) > 0, right)
    menu_y := y+ROW/2+20
    y += ROW
    for &f in r.folders { folder_row(a, y, d.key, &f); y += SUB }
    a.dim = false
    in_folder := fmt.tprintf("Only in %s", r.agents.share) if r.agents.share != "" else ""
    switch_row(a, y, .Spark, "Use my AI accounts", accounts, {kind = .Accounts, key = d.key, index = int(!accounts)},
               "Once" if r.agents_once else in_folder)
    y += ROW
    if accounts {
        mask := provider_mask(r.agents)
        a.dim = r.agents_once
        x := provider_chips(a, 71, y+17, mask, {kind = .Provider, key = d.key})
        chip(a, x+8, y+17, "Show my limits", !r.agents.no_usage, {kind = .Provider, key = d.key, index = 3})
        a.dim = false
        y += SUB
    }
    switch_row(a, y, .Terminal, "Full access and terminal", r.full, {kind = .Full, key = d.key, index = int(!r.full)}, "Once" if r.full_once else "")
    if a.menu == .Folders && !r.full { folder_menu(a, menu_y, d.key, r.folders[:]) }
    return y0+height+16
}

folder_row :: proc(a: ^App, y: int, key: string, f: ^Folder) {
    right := a.width-42+7
    if a.confirm == .Workspace && a.confirm_name == f.name {
        // Its files go too, and they can be many.
        right -= 7
        button_left(a, &right, y+SUB/2, "Delete files", {kind = .DropShare, value = f.name}, .Danger)
        button_left(a, &right, y+SUB/2, "Keep files", {kind = .Revoke, key = key, value = f.name})
        button_left(a, &right, y+SUB/2, "Cancel", {kind = .Cancel}, .Quiet)
        text(a, {71, y, right-71, SUB}, f.name)
        return
    }
    if f.once { cross_left(a, &right, y+SUB/2, {kind = .EndOnce, key = key, value = f.name}) }
    else if f.workspace { cross_left(a, &right, y+SUB/2, {kind = .Confirm, index = int(Confirm.Workspace), value = f.name}) }
    else { cross_left(a, &right, y+SUB/2, {kind = .Revoke, key = key, value = f.name}) }
    labels, level := folder_labels, folder_level(f.mask)
    segment_left(a, &right, y+SUB/2, labels[:], level, {kind = .Folder, key = key, value = f.name})
    if f.once { note_left(a, &right, y+SUB/2, "Once") }
    else if level == 2 {
        open := f.mask & eco.CAP_NET != 0
        label := "Network on" if open else "Network off"
        w := text_width(a, label, .Small)
        hover := hit_area(a, {right-w-8, y+8, w+12, SUB-16}, {kind = .Network, key = key, value = f.name})
        note_left(a, &right, y+SUB/2, label, ink if hover else (accent if open else muted))
    }
    text(a, {71, y, right-71, SUB}, f.name)
    // The rest of the row says which folder it is.
    w := min(text_width(a, f.name), right-71)
    if !a.dim && a.menu == .None && inside({71, y, right-71, SUB}, a.mx, a.my) && inside(a.clip, a.mx, a.my) {
        text(a, {71+w+12, y+1, right-71-w-12, SUB}, f.path, muted, .Small)
    }
}

provider_mask :: proc(g: eco.Agent_Grant) -> (mask: u8) {
    for name, i in ([?]string{"codex", "claude", "agy"}) { if strings.contains(g.providers, name) { mask |= 1<<uint(i) } }
    return
}

chip :: proc(p: ^Pane, x, y: int, label: string, on: bool, intent: Intent) -> int {
    r := Box{x, y-14, text_width(p, label, .Small)+22, 28}
    hover := hit_area(p, r, intent)
    fill(p, r, chosen_bg if on else (hover_bg if hover else control_bg), 8)
    text(p, r, label, chosen if on else (ink if hover else 0xa1b7b6), .Small, true)
    return x+r.w+6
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
MENU_ROW :: 35
MENU_MAX :: 8

draw_menu :: proc(a: ^App, y0: int, items: []Menu_Item, last: ^Menu_Item = nil) {
    a.menu_first = clamp(a.menu_first, 0, max(0, len(items)-MENU_MAX))
    shown := items[a.menu_first:min(len(items), a.menu_first+MENU_MAX)]
    extra := 0 if last == nil else 1
    h := (len(shown)+extra)*MENU_ROW+12
    // Up when there is no room below.
    y := y0
    if y+h > a.height-8 { y = max(a.clip.y+4, a.height-8-h) }
    r := Box{a.width-42-250, y, 250, h}
    a.cover, a.on_top = r, true
    defer a.on_top = false
    fill(a, {r.x-1, r.y, r.w+2, r.h+2}, 0x0a1213, 11)
    fill(a, r, menu_bg, 10)
    for i in 0..<len(shown)+extra {
        item := shown[i] if i < len(shown) else last^
        part := Box{r.x+6, r.y+6+i*MENU_ROW, r.w-12, MENU_ROW}
        if hit_area(a, part, item.intent) { fill(a, part, hover_bg, 7) }
        icon(a, item.glyph, part.x+10, part.y+MENU_ROW/2, ink)
        right := part.x+part.w-4
        if item.drop.kind != .None && inside(part, a.mx, a.my) { cross_left(a, &right, part.y+MENU_ROW/2, item.drop) }
        text(a, {part.x+36, part.y, right-part.x-36, MENU_ROW}, item.label)
    }
    if len(items) > MENU_MAX {
        track := MENU_MAX*MENU_ROW
        fill(a, {r.x+r.w-5, r.y+6+track*a.menu_first/len(items), 3, track*MENU_MAX/len(items)}, switch_off, 1)
    }
}

// What is shared already, except what this device has and the sandboxes of others.
folder_menu :: proc(a: ^App, y: int, key: string, has: []Folder) {
    items := make([dynamic]Menu_Item, context.temp_allocator)
    next: for share in a.policy.shares {
        for f in has { if f.name == share.name { continue next } }
        used := false
        for rule in a.policy.rules { used ||= rule.name == share.name }
        if used && share.workspace { continue }
        item := Menu_Item{label = share.name, glyph = .Folder, intent = {kind = .AddFolder, key = key, value = share.name}}
        if a.confirm == .Workspace && a.confirm_name == share.name {
            item.label, item.intent = "Delete its files?", {kind = .DropShare, value = share.name}
        } else if share.workspace { item.drop = {kind = .Confirm, index = int(Confirm.Workspace), value = share.name} }
        else if !used { item.drop = {kind = .DropShare, value = share.name} }
        append(&items, item)
    }
    choose := Menu_Item{label = fmt.tprintf("Choose from %s", THIS), glyph = .Plus, intent = {kind = .Browse, key = key}}
    draw_menu(a, y, items[:], &choose)
}

// macOS keeps two switches of its own. Mention them only when a device needs them and they are off.
mac_missing :: proc(a: ^App) -> bool { return mac_rows(a) > 0 }

mac_needs :: proc(a: ^App) -> (screen, input: bool) {
    watch, control := screen_devices(a)
    return ODIN_OS == .Darwin && a.mac_known && watch && !a.mac_screen, ODIN_OS == .Darwin && a.mac_known && control && !a.mac_input
}

mac_rows :: proc(a: ^App) -> int { screen, input := mac_needs(a); return int(screen)+int(input) }

mac_switches :: proc(a: ^App, p: ^Pane, x, y0, end: int) {
    screen, input := mac_needs(a)
    y := y0
    for missing, i in ([2]bool{screen, input}) {
        if !missing { continue }
        right := end
        button_left(p, &right, y+17, "Open Settings" if a.mac_asked[i] else "Allow", {kind = .MacAllow, index = i, key = "input" if i == 1 else "screen"}, .Primary)
        text(p, {x, y, right-x, 34}, "Accessibility" if i == 1 else "Screen Recording")
        y += 48
    }
}

// On the list, and on the page of a device that needs it.
mac_card :: proc(a: ^App, y: int, key: string) -> int {
    rows := mac_rows(a)
    if key != "" { if r := device_access(a, key); r.screen == .None && !r.full { rows = 0 } }
    if rows == 0 { return y }
    height := 56+48*rows
    fill(a, {24, y, a.width-48, height}, warn_bg, 12)
    icon(a, .Warn, 42, y+27, warn)
    text(a, {71, y+12, a.width-130, 30}, "macOS has to allow the screen too", warn)
    mac_switches(a, a, 71, y+48, a.width-42)
    return y+height+16
}

trouble_card :: proc(a: ^App, y: int) -> int {
    if a.trouble == "" { return y }
    right := a.width-42
    fill(a, {24, y, a.width-48, 60}, warn_bg, 12)
    button_left(a, &right, y+30, "Try again", {kind = .Start})
    icon(a, .Warn, 42, y+30, warn)
    text(a, {71, y, right-71, 60}, a.trouble, warn)
    return y+76
}
