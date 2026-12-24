package tray

import "core:fmt"
import "core:strings"
import eco ".."

pair_page :: proc(a: ^App, y0: int) -> int {
    y, w := y0, a.width
    if a.task.process != nil && !t3_task(a) && a.task.kind != .Discard { return pairing(a, y) }
    if code := a.status.invitation; code != "" {
        fill(a, {M, y, w-2*M, CODE_H}, card, CARD_R)
        text(a, {M, y+12, w-2*M, 20}, "Enter this code on the other computer", muted, center = true)
        text(a, {M, y+36, w-2*M, 26}, code, accent, .Title, true)
        text(a, {M, y+CODE_H-30, w-2*M, 18}, fmt.tprintf("%d:%02d", a.status.seconds/60, a.status.seconds%60), muted, .Small, true)
        right := w-X+6
        button_left(a, &right, y+CODE_H-21, "Cancel", {kind = .Invitation, value = "cancel"}, .Quiet)
        return y+CODE_H+GAP
    }
    x := M+segment_width(a, {"Show a code", "Enter a code", "By address"})
    segment_left(a, &x, y+H/2, {"Show a code", "Enter a code", "By address"}, a.pair_mode, {kind = .PairMode})
    y += H+GAP
    right := w-X
    switch a.pair_mode {
    case 0:
        fill(a, {M, y, w-2*M, 2*ROW+2*PAD}, card, CARD_R)
        y += PAD
        button_left(a, &right, y+ROW/2, "Create code", {kind = .Invitation, value = "lan"}, .Primary)
        text(a, {X, y, right-X, ROW}, "On the same network")
        rule(a, y+ROW)
        right = w-X
        if has_coordinator(a) {
            button_left(a, &right, y+ROW+ROW/2, "Create code", {kind = .Invitation, value = "internet"}, .Primary)
        } else if external(a) { note_left(a, &right, y+ROW+ROW/2, "Needs a coordinator", muted) }
        else { button_left(a, &right, y+ROW+ROW/2, "Set coordinator", {kind = .Page, index = int(Page.Settings), field = &a.draft_relay}) }
        text(a, {X, y+ROW, right-X, ROW}, "Over the internet")
        y += 2*ROW+PAD+GAP
    case 1: y = code_card(a, y)
    case 2:
        fill(a, {M, y, w-2*M, FORM_H}, card, CARD_R)
        enter := Intent{kind = .Pair}
        labelled(a, y+12, "Name", &a.alias, "What you call it here", enter)
        labelled(a, y+12+LINE, "Address", &a.address, "IP:port", enter)
        button_left(a, &right, y+12+2*LINE+H/2, "Pair", enter, .Primary)
        y += FORM_H+GAP
    }
    if a.result != "" { y += paragraph(a, X, y, w-2*X, a.result, warn) }
    return y+GAP
}

LINE :: H+7    // of a form
COLUMN :: X+72 // where its fields start
FORM_H :: 2*LINE+H+24 // two fields and a button
CODE_H :: 100

labelled :: proc(a: ^App, y: int, label: string, target: ^string, hint: string, enter: Intent, end := 0) {
    text(a, {X, y, COLUMN-X, H}, label, muted)
    field(a, {COLUMN, y, a.width-X-COLUMN-end, H}, target, hint, enter)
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
    extra := 6+paragraph(a, 0, 0, w-X-COLUMN, note, draw = false, size = .Small) if note != "" else 0
    fill(a, {M, y, w-2*M, FORM_H+extra}, card, CARD_R)
    enter := Intent{kind = .Join}
    paste := button_width(a, "Paste")+8
    labelled(a, y+12, "Code", &a.invite_input, "Code or invite", enter, paste)
    right := w-X
    button_left(a, &right, y+12+H/2, "Paste", {kind = .PasteCode})
    if note != "" { _ = paragraph(a, COLUMN, y+12+LINE-1, w-X-COLUMN, note, color, .Small) }
    labelled(a, y+12+LINE+extra, "Name", &a.alias, "Optional", enter)
    right = w-X
    button_left(a, &right, y+12+2*LINE+H/2+extra, action, enter, .Primary)
    return y+FORM_H+GAP+extra
}

// While the other computer answers.
pairing :: proc(a: ^App, y: int) -> int {
    fill(a, {M, y, a.width-2*M, CODE_H}, card, CARD_R)
    digits := verification_digits(a.result)
    text(a, {M, y+12, a.width-2*M, 20}, "Accept on the other computer if it shows this number" if digits != "" else "Looking for the other computer…", muted, center = true)
    text(a, {M, y+36, a.width-2*M, 26}, digits, accent, .Title, true)
    right := a.width-X+6
    button_left(a, &right, y+CODE_H-21, "Cancel", {kind = .CancelTask}, .Quiet)
    return y+CODE_H+GAP
}
