// The window itself, its settings and what it shows when a file is broken.
package tray

import "core:fmt"
import "core:strings"
import s "vendor:sdl3"
import eco ".."

// Over the list only its mark, before the title.
draw_logo :: proc(a: ^App, list: bool) {
    logo, mark := s.FRect{px(a, a.side+13), px(a, 10), px(a, 78), px(a, 28)}, s.FRect{0, 0, f32(a.icon.logo.w)*0.36, f32(a.icon.logo.h)}
    if !list { _ = s.RenderTexture(a.renderer, a.icon.logo, nil, &logo); return }
    logo.w *= 0.36
    _ = s.RenderTexture(a.renderer, a.icon.logo, &mark, &logo)
    text(a, {a.side+48, 0, 120, HEADER}, "Devices", ink, .Title)
}

draw :: proc(a: ^App) {
    if !measure(a) { return }
    if a.menu == .None { a.cover = {} }
    when ODIN_OS == .Darwin { a.side = int(eco_mac_header_start()) }
    fill(a, {0, 0, a.width, a.height}, bg)
    d := find_device(a, a.device) if a.page == .Device else nil
    toast := 20+paragraph(a, 0, 0, a.width-2*M, a.message, draw = false) if a.message != "" else 0
    top := HEADER
    switch {
    case a.broken != "": header(a); a.scroll = 0
    case a.page == .Device && d != nil: header(a, d.name, accent if online(a, d) else switch_off)
    case a.page == .Pair: header(a, "Pair a computer")
    case a.page == .Invite: header(a, "Invite a friend")
    case a.page == .Settings: header(a, "Settings")
    case:
        header(a)
        gear := Box{a.width-M-H+4, HEADER/2-H/2, H, H}
        hover := hit_area(a, grow(gear), {kind = .Page, index = int(Page.Settings)})
        if hover { fill(a, gear, control_bg, R) }
        icon(a, .Gear, gear.x+5, HEADER/2, ink if hover else muted, 16)
        if len(a.devices) > 0 {
            right := gear.x-6
            button_left(a, &right, HEADER/2, "Pair", {kind = .Page, index = int(Page.Pair)}, glyph = .Plus)
            button_left(a, &right, HEADER/2, "Invite", {kind = .Page, index = int(Page.Invite)}, .Quiet)
        }
    }
    set_clip(a, {0, top, a.width, a.height-top-toast})
    y := top-a.scroll
    switch {
    case a.broken != "": y = broken_page(a, y)
    case a.page == .Device: y = device_page(a, y)
    case a.page == .Pair: y = pair_page(a, y)
    case a.page == .Invite: y = invite_page(a, y)
    case a.page == .Settings: y = settings_page(a, y)
    case: y = devices_page(a, y)
    }
    a.bottom = max(0, y+a.scroll-a.height+toast)
    if a.scroll > a.bottom { a.scroll, a.dirty = a.bottom, true }
    if a.bottom > 0 {
        room := a.height-top-toast
        thumb := max(20, room*room/(room+a.bottom))
        fill(a, {a.width-6, top+(room-thumb)*a.scroll/a.bottom, 3, thumb}, switch_off, 1)
    }
    set_clip(a, {0, 0, a.width, a.height})
    if toast != 0 { _ = paragraph(a, max(M, (a.width-text_width(a, a.message))/2), a.height-toast+10, a.width-2*M, a.message, warn) }
    _ = s.RenderPresent(a.renderer)
}

// A server that runs from a terminal takes no settings from here.
external :: proc(a: ^App) -> bool { return a.status.mode != "" && a.server == nil }

has_coordinator :: proc(a: ^App) -> bool { return a.relay.address != "" }

// Who introduces this computer to those of other networks: the coordinator that Eco comes with, the owner's or none.
Coordinator :: enum { Eco, Own, Off }

coordinator_of :: proc(r: eco.Saved_Relay) -> Coordinator { return .Own if r.own else .Off if r.address == "" else .Eco }

settings_page :: proc(a: ^App, y0: int) -> int {
    y, w := y0, a.width
    external := external(a)
    open := a.advanced && !external
    relay_env := eco.env("ECO_RELAY") != ""
    rows := 3 if relay_env else 5 if a.draft_coordinator == .Own else 4
    height := (1 if external else 2)*ROW+2*PAD+(rows*LINE+H+12 if open else 0)
    fill(a, {M, y, w-2*M, height}, card, CARD_R)
    y += PAD
    switch_row(a, y, .Power, "Open at login", a.login, {kind = .Login}, first = true)
    if external { return y0+height+GAP }
    y += ROW
    hover := hit_area(a, {M, y, w-2*M, ROW}, {kind = .Advanced})
    row(a, y, ROW, .Sliders, "Advanced", hover || open)
    icon(a, .Up if open else .Down, w-X-ICON, y+ROW/2, ink if hover else muted)
    if !open { return y0+height+GAP }
    y += ROW
    for label, i in ([3]string{"Address", "Start folder", "Terminal"}) {
        text(a, {L, y, 84, H}, label, muted)
        targets, hints := [3]^string{&a.draft_address, &a.draft_path, &a.draft_terminal}, [3]string{"IP:port", "/path", "Command"}
        field(a, {L+88, y, w-X-L-88, H}, targets[i], hints[i], {kind = .Save})
        y += LINE
    }
    if !relay_env {
        text(a, {L, y, 84, H}, "Coordinator", muted)
        labels := []string{"Eco", "Yours", "Off"}
        x := L+88+segment_width(a, labels)
        segment_left(a, &x, y+H/2, labels, int(a.draft_coordinator), {kind = .Coordinator})
        x = L+88+segment_width(a, labels)+10
        if a.draft_coordinator == .Off { text(a, {x, y, w-X-x, H}, "Only your network finds this computer", muted, .Small) }
        y += LINE
        if a.draft_coordinator == .Own {
            field(a, {L+88, y, w-X-L-88, H}, &a.draft_relay, "IP:port and its key", {kind = .Save})
            y += LINE
        }
    }
    right := w-X
    button_left(a, &right, y+H/2, "Save", {kind = .Save}, .Primary)
    if a.invalid_coordinator && a.draft_coordinator == .Own && !relay_env {
        text(a, {L+88, y, right-L-88, H}, "Enter a valid IP:port and key.", warn, .Small)
    }
    return y0+height+GAP
}

fill_drafts :: proc(a: ^App) {
    a.invalid_coordinator = false
    replace(&a.draft_address, a.cfg.address)
    replace(&a.draft_path, a.cfg.root)
    replace(&a.draft_terminal, a.cfg.terminal)
    replace(&a.draft_relay, relay_text(a.relay))
    a.draft_coordinator = coordinator_of(a.relay)
}

// The owner's coordinator as one line, with its key.
relay_text :: proc(r: eco.Saved_Relay) -> string { return "" if !r.own else fmt.tprintf("%s %s", r.address, r.key) }

save_settings :: proc(a: ^App) {
    old := a.cfg
    next := Config{strings.trim_space(a.draft_address), strings.trim_space(a.draft_path), strings.trim_space(a.draft_terminal)}
    text := fmt.tprintf("listen_addr=%s\nroot_path=%s\nterminal_command=%s\n", next.address, next.root, next.terminal)
    if parsed, ok := parse_config(text, ""); !ok || parsed != next {
        notice(a, "The address needs a number and a port, and the folder its whole path.")
        return
    }
    chosen := a.draft_coordinator
    if eco.env("ECO_RELAY") == "" && (chosen != coordinator_of(a.relay) || chosen == .Own && strings.trim_space(a.draft_relay) != relay_text(a.relay)) {
        args: []string
        switch chosen {
        case .Eco: args = {"clear"}
        case .Off: args = {eco.RELAY_OFF}
        case .Own:
            f := strings.fields(a.draft_relay, context.temp_allocator)
            if len(f) == 2 { args = {"set", f[0], f[1], "--map"} if a.relay.mapped else {"set", f[0], f[1]} }
        }
        if chosen == .Own {
            valid := false
            if args != nil { _, valid = eco.parse_relay(args[1], args[2], "") }
            if !valid {
                a.focus, a.invalid_coordinator = &a.draft_relay, true
                return
            }
        }
        if eco.relay_settings(args) != 0 {
            failed(a)
            return
        }
    }
    if !save_config(a.config_path, next) { failed(a); return }
    a.cfg = {strings.clone(next.address), strings.clone(next.root), strings.clone(next.terminal)}
    delete(old.address); delete(old.root); delete(old.terminal)
    a.advanced = false
    stop_server(a)
    a.wanted, a.refresh = true, 0
    notice(a, "Saved")
}

BROKEN_H :: 160
broken_page :: proc(a: ^App, y0: int) -> int {
    what, loses := "", ""
    switch a.broken {
    case "policy.conf": what, loses = "The permissions are damaged", "Your devices stay paired, with no access until you give it again."
    case "clients": what, loses = "The list of paired devices is damaged", "Devices that connect here would have to pair again."
    case "servers", "hosts.conf": what, loses = "The list of your computers is damaged", "You would have to pair again with the computers you connect to."
    case "invites.conf": what, loses = "The invites are damaged", "Invites that nobody used yet stop working."
    case "tray.conf": what, loses = "The settings are damaged", "Address, start folder and terminal go back to the usual ones."
    }
    y := y0+max(8, (a.height-HEADER-BROKEN_H)/2)
    icon(a, .Warn, (a.width-26)/2, y+13, warn, 26)
    text(a, {M, y+34, a.width-2*M, 24}, what, ink, .Title, true)
    text(a, {M, y+62, a.width-2*M, 20}, loses, muted, .Body, true)
    w := button_width(a, "Start over", .Primary)
    button(a, {(a.width-w)/2, y+94, w, H}, "Start over", {kind = .Clean}, .Primary)
    text(a, {M, y+130, a.width-2*M, 18}, fmt.tprintf("The old file stays in %s.", a.home), muted, .Small, true)
    return y+BROKEN_H
}
