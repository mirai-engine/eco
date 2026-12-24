// What this computer may do on another one, and asking for the rest.
package tray

import "core:c"
import "core:fmt"
import "core:strings"
import s "vendor:sdl3"
import eco ".."

Remote_Cache :: struct {text, error: string, known, ok: bool, next: u64}
Allowed :: struct {
    full, control, view: bool,
    agents, agents_folder: string,
    folders: [dynamic]Allowed_Folder,
}
Allowed_Folder :: struct {name: string, rights: u8}
ASK_AGENTS :: "--agents"

// Rows of "eco permissions".
parse_allowed :: proc(text: string) -> (r: Allowed) {
    r.folders = make([dynamic]Allowed_Folder, context.temp_allocator)
    rest := text
    for line in strings.split_lines_iterator(&rest) {
        f := strings.split(line, "\t", context.temp_allocator)
        if len(f) < 2 { continue }
        switch f[0] {
        case eco.REQUEST_PC: r.full, r.control, r.view = true, true, true
        case eco.REQUEST_CONTROL: r.control, r.view = true, true
        case eco.REQUEST_WATCH: r.view = true
        case eco.PERMISSION_AGENTS:
            if len(f) == 3 && eco.valid_providers(f[1]) { r.agents, r.agents_folder = f[1], f[2] }
        case: if eco.valid_name(f[0]) { append(&r.folders, Allowed_Folder{f[0], eco.parse_rights(f[1])}) }
        }
    }
    return
}

// The last error of a command, for a person. Empty when there is nothing to tell.
plain_error :: proc(output, name: string) -> string {
    text := strings.trim_space(output)
    if at := strings.last_index(text, "eco: "); at >= 0 { text = text[at+5:] }
    if at := strings.index_byte(text, '\n'); at >= 0 { text = text[:at] }
    has :: strings.contains
    switch {
    case text == "": return fmt.tprintf("%s did not answer.", name)
    case has(text, "replaced by a newer"): return ""
    case has(text, "declined"): return fmt.tprintf("%s said no.", name)
    case has(text, "request expired"): return fmt.tprintf("Nobody answered on %s.", name)
    case has(text, "not enabled access requests"), has(text, "open Eco Control"): return fmt.tprintf("Eco is not open on %s.", name)
    case has(text, "only paired"): return fmt.tprintf("%s no longer knows this computer. Pair again.", name)
    case has(text, "client unavailable"): return fmt.tprintf("Cannot connect to %s. Pair again.", name)
    case has(text, "pair both ways"): return fmt.tprintf("%s has to be able to connect here too. Pair again with a code.", name)
    }
    heading, detail := eco.view_reason(text, name, false)
    if !strings.has_prefix(heading, "Cannot show the screen") { return fmt.tprintf("%s.", heading) }
    return detail
}

set_remote :: proc(a: ^App, host, text, error: string, ok: bool, next: u64) {
    if host not_in a.remote_cache { a.remote_cache[strings.clone(host)] = {} }
    r := &a.remote_cache[host]
    if !r.known || r.ok != ok || r.text != text || r.error != error { a.dirty = true }
    // What was said about the old answer is over.
    if r.known && r.text != text && a.note_device == host { replace(&a.note, "") }
    replace(&r.text, text)
    replace(&r.error, error)
    r.known, r.ok, r.next = true, ok, next
}

page_host :: proc(a: ^App) -> string {
    d := find_device(a, a.device) if a.page == .Device else nil
    return d.host if d != nil else ""
}

poll_allowed :: proc(a: ^App, now: u64) {
    task, host := &a.asking, page_host(a)
    wanted := a.visible && (a.page == .Devices || host != "")
    if task.process != nil {
        code: c.int
        drain(task)
        if wait(task.process, &code) {
            drain(task)
            output := string(task.bytes[:task.used])
            if code == 0 { set_remote(a, task.host, output, "", true, now+(4000 if host == task.host else 30000)) }
            else { set_remote(a, task.host, "", plain_error(output, task.host), false, now+(8000 if host == task.host else 30000)) }
            s.DestroyProcess(task.process)
            task.process = nil
        } else if !wanted || host != "" && task.host != host { stop(&task.process) }
        return
    }
    if !wanted { return }
    target := ""
    for h in a.hosts {
        if host != "" && h.name != host { continue }
        if cached := a.remote_cache[h.name]; !cached.known || now >= cached.next || host != "" && now+4000 < cached.next { target = h.name; break }
    }
    if target == "" { return }
    task.used = 0
    replace(&task.host, target)
    task.process = spawn(a, .Query, {eco.sibling("eco"), "--host", target, "--pc", "permissions"})
    if task.process == nil { set_remote(a, target, "", "Eco cannot start its own program. Install it again.", false, now+30000) }
}

// One request at a time. A new one takes the place of the one that waits, here and on the other computer.
ask :: proc(a: ^App, host, name: string, share := "") {
    stop(&a.ask.process)
    replace(&a.note, "")
    args := []string{eco.sibling("eco"), "--host", host, "request", name}
    if name == ASK_AGENTS { args = {eco.sibling("eco"), "--host", host, "--share", share, "agents", "request"} }
    a.ask.used = 0
    a.ask.process = spawn(a, .Query, args)
    replace(&a.ask.host, host)
    replace(&a.ask.name, name)
    if a.ask.process == nil { tell(a, host, "Eco cannot start its own program. Install it again.") }
}

// Under the card of that computer, until something else is asked.
tell :: proc(a: ^App, host, text: string) {
    replace(&a.note_device, host)
    replace(&a.note, text)
    a.dirty = true
}

asked :: proc(a: ^App, host, name: string) -> bool {
    return a.ask.process != nil && a.ask.host == host && a.ask.name == name
}

poll_ask :: proc(a: ^App) {
    task := &a.ask
    if task.process == nil { return }
    code: c.int
    drain(task)
    if !wait(task.process, &code) { return }
    drain(task)
    s.DestroyProcess(task.process)
    task.process = nil
    a.dirty = true
    if r, ok := &a.remote_cache[task.host]; ok { r.next = 0 }
    if code != 0 { tell(a, task.host, plain_error(string(task.bytes[:task.used]), task.host)); return }
    switch task.name {
    case eco.REQUEST_WATCH: open_desktop(a, task.host, false)
    case eco.REQUEST_CONTROL: open_desktop(a, task.host, true)
    }
}

open_desktop :: proc(a: ^App, host: string, control: bool) {
    detach(a, {eco.sibling("eco"), "--host", host, "--pc", "desktop", "control" if control else "view"})
}

// A thing that can be done, or asked for, or that waits for its answer and can be taken back.
offer_button :: proc(a: ^App, right: ^int, y: int, host, name: string, allowed: bool, do_label, ask_label, wait_label: string, do_it: Intent, style := Style.Primary) {
    if allowed { button_left(a, right, y, do_label, do_it, style); return }
    if !asked(a, host, name) { button_left(a, right, y, ask_label, {kind = .Ask, key = host, value = name}); return }
    w := text_width(a, wait_label)+15+34
    right^ -= w
    r := Box{right^, y-17, w, 34}
    hover := hit_area(a, r, {kind = .CancelAsk})
    fill(a, r, hover_bg if hover else 0x2c2f28, 9)
    text(a, {r.x+15, r.y, w-49, 34}, wait_label, warn)
    icon(a, .Cross, r.x+w-29, y, danger if hover else warn)
    right^ -= 10
}

remote_card :: proc(a: ^App, y0: int, d: ^Device) -> int {
    y, host, cached := y0, d.host, a.remote_cache[d.host]
    added: ^T3_Entry
    for &entry in a.t3 { if entry.host == host { added = &entry } }
    if !cached.ok {
        fill(a, {24, y, a.width-48, ROW+8}, card, 12)
        right := a.width-42
        if cached.known { button_left(a, &right, y+4+ROW/2, "Try again", {kind = .Retry, key = host}) }
        text(a, {42, y+4, right-42, ROW}, cached.error if cached.known else "Connecting…", muted)
        return y+ROW+24
    }
    r := parse_allowed(cached.text)
    pending_folder := a.ask.process != nil && a.ask.host == host && eco.valid_name(a.ask.name)
    subs := len(r.folders)+int(pending_folder)+int(a.naming_folder) if !r.full else 0
    note := a.note if a.note_device == host else ""
    if t3_task(a) && a.task.host == host { note = a.result }
    height := (3 if r.full else 4)*ROW+subs*SUB+8
    fill(a, {24, y, a.width-48, height}, card, 12)
    y += 4
    right, middle := a.width-42, y+ROW/2
    offer_button(a, &right, middle, host, eco.REQUEST_CONTROL, r.control, "Control", "Ask to control", "Asking to control",
                 {kind = .View, key = host, index = 1})
    offer_button(a, &right, middle, host, eco.REQUEST_WATCH, r.view, "Watch", "Ask to watch", "Asking to watch",
                 {kind = .View, key = host, index = 0}, .Normal if r.control else .Primary)
    row(a, y, ROW, .Pointer if r.control else .Eye, "Screen", r.view, right, true)
    y += ROW
    if !r.full {
        right = a.width-42
        if !a.naming_folder { button_left(a, &right, y+ROW/2, "Ask for a folder", {kind = .NameFolder}) }
        row(a, y, ROW, .Folder, "Folders", len(r.folders) > 0, right)
        y += ROW
        if a.naming_folder {
            right = a.width-42
            enter := Intent{kind = .AskFolder, key = host}
            button_left(a, &right, y+SUB/2, "Ask", enter, .Primary)
            button_left(a, &right, y+SUB/2, "Cancel", {kind = .Cancel}, .Quiet)
            field(a, {71, y+7, right-71, 35}, &a.folder_name, "Its name there", enter)
            y += SUB
        }
        if pending_folder {
            right = a.width-42
            offer_button(a, &right, y+SUB/2, host, a.ask.name, false, "", "", "Asking", {})
            text(a, {71, y, right-71, SUB}, a.ask.name, muted)
            y += SUB
        }
        labels := folder_labels
        for f in r.folders {
            right = a.width-42
            if f.rights & eco.CAP_RUN != 0 { button_left(a, &right, y+SUB/2, "Terminal", {kind = .Shell, key = host, value = f.name}) }
            else { note_left(a, &right, y+SUB/2, labels[folder_level(f.rights)], muted) }
            text(a, {71, y, right-71, SUB}, f.name)
            y += SUB
        }
    }
    right, middle = a.width-42, y+ROW/2
    menu_y := middle+20
    busy := t3_task(a) && a.task.process != nil && a.task.host == host
    if busy { note_left(a, &right, middle, "Working…", muted) }
    else {
        same := added != nil && added.providers == r.agents && added.share == r.agents_folder
        if added != nil { button_left(a, &right, middle, "Remove from T3 Code", {kind = .T3Remove, key = host}, .Quiet) }
        if r.agents != "" && !same {
            button_left(a, &right, middle, "Update T3 Code" if added != nil else "Add to T3 Code", {kind = .T3Add, key = host}, .Primary)
        } else if r.agents == "" {
            offer_button(a, &right, middle, host, ASK_AGENTS, false, "", "Ask", "Asking", {})
        }
    }
    row(a, y, ROW, .Spark, "Its AI accounts", r.agents != "", right)
    y += ROW
    right, middle = a.width-42, y+ROW/2
    offer_button(a, &right, middle, host, eco.REQUEST_PC, r.full, "Open", "Ask", "Asking", {kind = .Shell, key = host}, .Normal)
    row(a, y, ROW, .Terminal, "Full access and terminal", r.full, right)
    y = y0+height
    if note != "" { y += 10+paragraph(a, 28, y+10, a.width-56, note, warn, .Small) }
    if a.menu == .Agents { agents_menu(a, menu_y, d) }
    return y+16
}

// Its agents work here in a folder that this computer gives it.
agents_folders :: proc(a: ^App, d: ^Device) -> []string {
    names := make([dynamic]string, context.temp_allocator)
    pub, valid := eco.parse_peer(d.key)
    if valid { for share in a.policy.shares { if eco.share_grant(&a.policy, pub, share.name).mask != 0 { append(&names, share.name) } } }
    return names[:]
}

agents_menu :: proc(a: ^App, y: int, d: ^Device) {
    items := make([dynamic]Menu_Item, context.temp_allocator)
    for name in agents_folders(a, d) {
        append(&items, Menu_Item{label = fmt.tprintf("For %s", name), glyph = .Folder, intent = {kind = .Ask, key = d.host, value = ASK_AGENTS, extra = name}})
    }
    draw_menu(a, y, items[:])
}

t3_task :: proc(a: ^App) -> bool { return a.task.kind == .T3Add || a.task.kind == .T3Remove }
