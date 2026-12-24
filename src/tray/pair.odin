package tray

import "core:fmt"
import "core:strings"
import eco ".."

pair_page :: proc(a: ^App, y0: int) -> int {
    y, w := y0, a.width
    if a.task.process != nil && !t3_task(a) && a.task.kind != .Discard { return pairing(a, y) }
    if code := a.status.invitation; code != "" {
        fill(a, {24, y, w-48, 150}, card, 12)
        text(a, {24, y+16, w-48, 24}, "Enter this code on the other computer", muted, center = true)
        text(a, {24, y+46, w-48, 44}, code, accent, .Title, true)
        text(a, {24, y+96, w-48, 24}, fmt.tprintf("%d:%02d", a.status.seconds/60, a.status.seconds%60), muted, .Small, true)
        right := w-36
        button_left(a, &right, y+123, "Cancel", {kind = .Invitation, value = "cancel"}, .Quiet)
        return y+166
    }
    x := 24+segment_width(a, {"Show a code", "Enter a code", "By address"})
    segment_left(a, &x, y+17, {"Show a code", "Enter a code", "By address"}, a.pair_mode, {kind = .PairMode})
    y += 50
    right := w-42
    switch a.pair_mode {
    case 0:
        fill(a, {24, y, w-48, 2*ROW+8}, card, 12)
        button_left(a, &right, y+4+ROW/2, "Create code", {kind = .Invitation, value = "lan"}, .Primary)
        text(a, {42, y+4, right-42, ROW}, "On the same network")
        rule(a, y+4+ROW)
        right = w-42
        if a.relay.address != "" || eco.env("ECO_RELAY") != "" {
            button_left(a, &right, y+4+ROW+ROW/2, "Create code", {kind = .Invitation, value = "internet"}, .Primary)
        } else { note_left(a, &right, y+4+ROW+ROW/2, "Needs a coordinator, in Settings", muted) }
        text(a, {42, y+4+ROW, right-42, ROW}, "Over the internet")
        y += 2*ROW+24
    case 1: y = code_card(a, y)
    case 2:
        fill(a, {24, y, w-48, 162}, card, 12)
        enter := Intent{kind = .Pair}
        labelled(a, y+14, "Name", &a.alias, "What you call it here", enter)
        labelled(a, y+60, "Address", &a.address, "IP:port", enter)
        button_left(a, &right, y+130, "Pair", enter, .Primary)
        y += 178
    }
    if a.result != "" { y += 8+paragraph(a, 28, y, w-56, a.result, warn) }
    return y+8
}

labelled :: proc(a: ^App, y: int, label: string, target: ^string, hint: string, enter: Intent, end := 0) {
    text(a, {42, y, 100, 36}, label, muted)
    field(a, {142, y, a.width-184-end, 36}, target, hint, enter)
}

// A code of eight characters or a whole invite, in the same field.
code_card :: proc(a: ^App, y0: int) -> int {
    y, w := y0, a.width
    code, whole := eco.parse_unattended(a.invite_input)
    note, action, color := "", "Pair", u32(muted)
    if eco.is_unattended(a.invite_input) {
        switch {
        case !whole: note, color = "Part of this invite is missing. Copy it again.", warn
        case:
            if code.name != "" { note = fmt.tprintf("From %s", code.name) }
            if conflict, _ := eco.unattended_conflict(&code); conflict {
                note, action, color = "It replaces your coordinator. Computers that you reach through yours may stop answering.", "Replace and pair", warn
            }
        }
    }
    extra := 10+paragraph(a, 0, 0, w-184, note, draw = false, size = .Small) if note != "" else 0
    fill(a, {24, y, w-48, 162+extra}, card, 12)
    enter := Intent{kind = .Join}
    paste := button_width(a, "Paste")+10
    labelled(a, y+14, "Code", &a.invite_input, "Code or invite", enter, paste)
    right := w-42
    button_left(a, &right, y+32, "Paste", {kind = .PasteCode})
    if note != "" { _ = paragraph(a, 142, y+58, w-184, note, color, .Small) }
    labelled(a, y+60+extra, "Name", &a.alias, "Optional", enter)
    right = w-42
    button_left(a, &right, y+130+extra, action, enter, .Primary)
    return y+178+extra
}

// While the other computer answers.
pairing :: proc(a: ^App, y: int) -> int {
    fill(a, {24, y, a.width-48, 150}, card, 12)
    digits := verification_digits(a.result)
    text(a, {24, y+16, a.width-48, 24}, "Accept on the other computer if it shows this number" if digits != "" else "Looking for the other computer…", muted, center = true)
    text(a, {24, y+46, a.width-48, 44}, digits, accent, .Title, true)
    right := a.width-36
    button_left(a, &right, y+123, "Cancel", {kind = .CancelTask}, .Quiet)
    return y+166
}
