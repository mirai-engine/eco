// What this computer may do on another one, and asking for the rest.
package tray

import "core:c"
import "core:fmt"
import "core:strings"
import s "vendor:sdl3"
import eco ".."

Remote_Cache :: struct {text, error: string, known, ok, seen: bool, next: u64}
Allowed :: struct {
    full, control, view: bool,
    agents, agents_folder: string,
    folders: [dynamic]Allowed_Folder,
}
Allowed_Folder :: struct {name: string, rights: u8}
ASK_AGENTS :: "--agents"
// The answers that a row says by itself.
SAID_NO :: "Said no"
NO_ANSWER :: "No answer"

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
    case has(text, "declined"): return SAID_NO
    case has(text, "pairing denied"): return "The other computer did not accept."
    case has(text, "request expired"), has(text, "pairing timed out"): return NO_ANSWER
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
    text := text
    // What it allowed stays known while it is away, but not once it forgot this computer.
    r.seen = ok || r.seen && !strings.contains(error, "Pair again")
    if !ok && r.seen { text = r.text }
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

// Under the card of that computer, or in the row of what was asked, until something else is asked.
tell :: proc(a: ^App, host, text: string, name := "") {
    replace(&a.note_device, host)
    replace(&a.note_name, name)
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
    if code != 0 {
        text := plain_error(string(task.bytes[:task.used]), task.host)
        tell(a, task.host, text, task.name if text == SAID_NO || text == NO_ANSWER else "")
        return
    }
    switch task.name {
    case eco.REQUEST_WATCH: open_desktop(a, task.host, false)
    case eco.REQUEST_CONTROL: open_desktop(a, task.host, true)
    }
}

open_desktop :: proc(a: ^App, host: string, control: bool) {
    detach(a, {eco.sibling("eco"), "--host", host, "--pc", "desktop", "control" if control else "view"})
}

// A thing that can be done, or asked for, or that waits for its answer and can be taken back.
offer_button :: proc(a: ^App, right: ^int, y: int, host, name: string, allowed: bool, do_label, ask_label, wait_label: string, do_it: Intent) {
    if allowed { button_left(a, right, y, do_label, do_it); return }
    if !asked(a, host, name) {
        button_left(a, right, y, ask_label, {kind = .Ask, key = host, value = name})
        // The row of the screen has two buttons, so it says itself which one.
        screen := name == eco.REQUEST_WATCH || name == eco.REQUEST_CONTROL
        if a.note_device == host && a.note_name == name && !screen { note_left(a, right, y, a.note) }
        return
    }
    w := text_width(a, wait_label)+10+ICON+13
    right^ -= w
    r := Box{right^, y-H/2, w, H}
    hover := hit_area(a, grow(r), {kind = .CancelAsk})
    fill(a, r, hover_bg if hover else 0x2c2f28, R)
    text(a, {r.x+10, r.y, w-ICON-23, H}, wait_label, warn)
    icon(a, .Cross, r.x+w-ICON-7, y, danger if hover else warn)
    right^ -= 8
}

remote_card :: proc(a: ^App, y0: int, d: ^Device) -> int {
    y, host, cached := y0, d.host, a.remote_cache[d.host]
    added: ^T3_Entry
    for &entry in a.t3 { if entry.host == host { added = &entry } }
    if !cached.ok {
        fill(a, {M, y, a.width-2*M, ROW+2*PAD}, card, CARD_R)
        right := a.width-X
        if cached.known { button_left(a, &right, y+PAD+ROW/2, "Try again", {kind = .Retry, key = host}) }
        text(a, {X, y+PAD, right-X, ROW}, cached.error if cached.known else "Connecting…", muted)
        return y+ROW+2*PAD+GAP
    }
    r := parse_allowed(cached.text)
    pending_folder := a.ask.process != nil && a.ask.host == host && eco.valid_name(a.ask.name)
    refused := a.note_name if a.note != "" && a.note_device == host && eco.valid_name(a.note_name) else ""
    for f in r.folders { if f.name == refused { refused = "" } }
    subs := len(r.folders)+int(pending_folder)+int(refused != "")+int(a.naming_folder) if !r.full else 0
    note := a.note if a.note_device == host && a.note_name == "" else ""
    if t3_task(a) && a.task.host == host { note = a.result }
    height := (3 if r.full else 4)*ROW+subs*SUB+2*PAD
    fill(a, {M, y, a.width-2*M, height}, card, CARD_R)
    y += PAD
    right, middle := a.width-X, y+ROW/2
    offer_button(a, &right, middle, host, eco.REQUEST_CONTROL, r.control, "Control", "Ask to control", "Asking to control",
                 {kind = .View, key = host, index = 1})
    offer_button(a, &right, middle, host, eco.REQUEST_WATCH, r.view, "Watch", "Ask to watch", "Asking to watch",
                 {kind = .View, key = host, index = 0})
    if a.note != "" && a.note_device == host && a.ask.process == nil {
        switch a.note_name {
        case eco.REQUEST_WATCH: note_left(a, &right, middle, fmt.tprintf("%s to watch", a.note))
        case eco.REQUEST_CONTROL: note_left(a, &right, middle, fmt.tprintf("%s to control", a.note))
        }
    }
    row(a, y, ROW, .Pointer if r.control else .Eye, "Screen", r.view, right, true)
    y += ROW
    if !r.full {
        right = a.width-X
        if !a.naming_folder { button_left(a, &right, y+ROW/2, "Ask for a folder", {kind = .NameFolder}) }
        row(a, y, ROW, .Folder, "Folders", len(r.folders) > 0, right)
        y += ROW-2
        if a.naming_folder {
            right = a.width-X
            enter := Intent{kind = .AskFolder, key = host}
            button_left(a, &right, y+SUB/2, "Ask", enter, .Primary)
            button_left(a, &right, y+SUB/2, "Cancel", {kind = .Cancel}, .Quiet)
            field(a, {L, y+(SUB-H)/2, right-L, H}, &a.folder_name, "Its name there", enter)
            y += SUB
        }
        if pending_folder {
            right = a.width-X
            offer_button(a, &right, y+SUB/2, host, a.ask.name, false, "", "", "Asking", {})
            text(a, {L, y, right-L, SUB}, a.ask.name, muted)
            y += SUB
        }
        if refused != "" {
            right = a.width-X
            offer_button(a, &right, y+SUB/2, host, refused, false, "", "Ask", "", {})
            text(a, {L, y, right-L, SUB}, refused, muted)
            y += SUB
        }
        for f in r.folders {
            right = a.width-X
            if f.rights & eco.CAP_RUN != 0 { button_left(a, &right, y+SUB/2, "Terminal", {kind = .Shell, key = host, value = f.name}) }
            command := fmt.tprintf("eco --host %s --share %s list .", host, f.name)
            copy_left(a, &right, y+SUB/2, "Copy command", command, {kind = .Copy, value = command})
            note_left(a, &right, y+SUB/2, level_name(f.rights), muted)
            text(a, {L, y, right-L, SUB}, f.name)
            y += SUB
        }
        y += 2
    }
    right, middle = a.width-X, y+ROW/2
    if a.menu == .Agents { a.menu_at = middle }
    busy := t3_task(a) && a.task.process != nil && a.task.host == host
    if busy { note_left(a, &right, middle, "Working…", muted) }
    else {
        same := added != nil && added.providers == r.agents && added.share == r.agents_folder
        if added != nil { button_left(a, &right, middle, "Remove from T3 Code", {kind = .T3Remove, key = host}, .Quiet) }
        if r.agents != "" && !same && !a.t3_here {
            command := fmt.tprintf("eco --host %s agents", host)
            copy_left(a, &right, middle, "Copy command", command, {kind = .Copy, value = command})
        } else if r.agents != "" && !same {
            button_left(a, &right, middle, "Update T3 Code" if added != nil else "Add to T3 Code", {kind = .T3Add, key = host}, .Primary)
        } else if r.agents == "" {
            offer_button(a, &right, middle, host, ASK_AGENTS, false, "", "Ask", "Asking", {})
        }
    }
    row(a, y, ROW, .Spark, "Its AI accounts", r.agents != "", right)
    y += ROW
    right, middle = a.width-X, y+ROW/2
    offer_button(a, &right, middle, host, eco.REQUEST_PC, r.full, "Open", "Ask", "Asking", {kind = .Shell, key = host})
    row(a, y, ROW, .Terminal, FULL_LABEL, r.full, right)
    y = y0+height
    if note != "" { y += 8+paragraph(a, X, y+8, a.width-2*X, note, warn, .Small) }
    return y+GAP
}

// Its agents work here in a folder that this computer gives it.
agents_folder :: proc(a: ^App, key, name: string) -> bool {
    pub, valid := eco.parse_peer(key)
    return valid && eco.share_grant(&a.policy, pub, name).mask != 0
}

agents_menu :: proc(a: ^App, y: int, d: ^Device) {
    items := make([dynamic]Menu_Item, context.temp_allocator)
    for share in a.policy.shares {
        if !agents_folder(a, d.key, share.name) && share.workspace && share_used(a, share.name) { continue }
        append(&items, Menu_Item{label = share.name, glyph = .Folder, intent = {kind = .AskAgents, key = d.host, value = share.name}})
    }
    choose := Menu_Item{label = CHOOSE, glyph = .Plus, intent = {kind = .Browse, key = d.key, extra = d.host}}
    draw_menu(a, y, items[:], &choose, "Folder its agents can read")
}

t3_task :: proc(a: ^App) -> bool { return a.task.kind == .T3Add || a.task.kind == .T3Remove }
