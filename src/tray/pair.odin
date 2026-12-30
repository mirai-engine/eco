package tray

import "core:fmt"
import "core:strings"
import eco ".."

// Joining another computer never requires creating a code here.
pair_page :: proc(a: ^App, y0: int) -> int {
    y, w := y0, a.width
    if a.task.process != nil && !t3_task(a) && a.task.kind != .Discard { return pairing(a, y) }
    code := a.status.invitation
    height := CODE_H if code != "" || a.creating_code else ROW+2*PAD
    fill(a, {M, y, w-2*M, height}, card, CARD_R)
    if code != "" {
        text(a, {M, y+12, w-2*M, 20}, "Enter this code on the other computer", muted, center = true)
        text(a, {M, y+36, w-2*M, 26}, code, accent, .Title, true)
        text(a, {M, y+CODE_H-30, w-2*M, 18}, fmt.tprintf("%d:%02d", a.status.seconds/60, a.status.seconds%60), muted, .Small, true)
        if !has_coordinator(a) { text(a, {X, y+CODE_H-30, w/2-X, 18}, "Works on your network only.", muted, .Small) }
        right := w-X
        copy_left(a, &right, y+CODE_H-21, "Copy", code, {kind = .Copy, value = code})
    } else if a.status.mode == "" {
        text(a, {M, y, w-2*M, height}, "Eco is starting…", muted, center = true)
    } else if a.creating_code {
        text(a, {M, y, w-2*M, height}, "Creating code…", muted, center = true)
    } else {
        right := w-X
        if a.status.pending.code != "" {
            text(a, {X, y, right-X, height}, "A computer waits for your answer", muted)
            return y+height+GAP
        }
        button_left(a, &right, y+height/2, "Create code", {kind = .Invitation})
        text(a, {X, y, right-X, height}, "Code for the other computer", muted)
    }
    y = code_card(a, y+height+GAP)
    if a.result != "" { y += paragraph(a, X, y, w-2*X, a.result, warn) }
    return y+GAP
}

LINE :: H+7    // of a form
COLUMN :: X+72 // where its fields start
CODE_H :: 100

labelled :: proc(a: ^App, y: int, label: string, target: ^string, hint: string, enter: Intent, end := 0) {
    text(a, {X, y, COLUMN-X, H}, label, muted)
    field(a, {COLUMN, y, a.width-X-COLUMN-end, H}, target, hint, enter)
}

// A code of eight characters, a whole invite or an address, in the same field.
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
    address := is_address(a.invite_input)
    apart := action != "Pair" // a longer one gets a line of its own
    extra := 6+paragraph(a, 0, 0, w-X-COLUMN, note, draw = false, size = .Small) if note != "" else 0
    height := H+24+extra+(LINE if address || apart else 0)
    fill(a, {M, y, w-2*M, height}, card, CARD_R)
    enter := Intent{kind = .Join}
    right := w-X
    if !apart { button_left(a, &right, y+12+H/2, action, enter, .Primary) }
    button_left(a, &right, y+12+H/2, "Paste", {kind = .PasteCode})
    labelled(a, y+12, "Pair with", &a.invite_input, "Its code, an invite or its address", enter, w-X-right)
    if note != "" { _ = paragraph(a, COLUMN, y+12+LINE-1, w-X-COLUMN, note, color, .Small) }
    if address { labelled(a, y+12+LINE, "Name", &a.alias, "What you call it here", enter) }
    right = w-X
    if apart { button_left(a, &right, y+height-12-H/2, action, enter, .Primary) }
    return y+height+GAP
}

is_address :: proc(input: string) -> bool { return !eco.is_unattended(input) && strings.index_byte(input, ':') >= 0 }

// While the other computer answers.
pairing :: proc(a: ^App, y: int) -> int {
    fill(a, {M, y, a.width-2*M, CODE_H}, card, CARD_R)
    // By address the two compare a number. With a code there is nothing to compare.
    digits, found := verification_digits(a.result), strings.contains(a.result, eco.PAIR_WAITS)
    said := "Looking for the other computer…"
    if digits != "" { said = "Press Pair on the other computer if it shows this number" }
    else if found { said = "Press Pair on the other computer" }
    text(a, {M, y+(12 if digits != "" else 40), a.width-2*M, 20}, said, muted, center = true)
    text(a, {M, y+36, a.width-2*M, 26}, digits, accent, .Title, true)
    right := a.width-X+6
    button_left(a, &right, y+CODE_H-21, "Cancel", {kind = .CancelTask}, .Quiet)
    return y+CODE_H+GAP
}
