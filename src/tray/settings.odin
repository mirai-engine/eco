// The window itself, its settings and what it shows when a file is broken.
package tray

import "core:fmt"
import "core:strings"
import s "vendor:sdl3"
import eco ".."

draw_logo :: proc(a: ^App) {
    logo := s.FRect{px(a, 18), px(a, 13), px(a, 112), px(a, 40)}
    _ = s.RenderTexture(a.renderer, a.icon.logo, nil, &logo)
}

draw :: proc(a: ^App) {
    if !measure(a) { return }
    if a.menu == .None { a.cover = {} }
    fill(a, {0, 0, a.width, a.height}, bg)
    d := find_device(a, a.device) if a.page == .Device else nil
    toast := 44 if a.message != "" else 0
    top := HEADER
    switch {
    case a.broken != "": header(a); a.scroll = 0
    case a.page == .Device && d != nil: header(a, d.name, accent if online(a, d) else switch_off)
    case a.page == .Pair: header(a, "Pair a computer")
    case a.page == .Invite: header(a, "Invite a friend")
    case a.page == .Settings: header(a, "Settings")
    case:
        header(a)
        gear := Box{a.width-56, 16, 34, 34}
        hover := hit_area(a, gear, {kind = .Page, index = int(Page.Settings)})
        if hover { fill(a, gear, control_bg, 9) }
        icon(a, .Gear, gear.x+8, HEADER/2, ink if hover else muted, 18)
        if len(a.devices) > 0 {
            right := a.width-64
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
        thumb := max(24, room*room/(room+a.bottom))
        fill(a, {a.width-9, top+(room-thumb)*a.scroll/a.bottom, 4, thumb}, switch_off, 2)
    }
    set_clip(a, {0, 0, a.width, a.height})
    if toast != 0 { text(a, {24, a.height-toast, a.width-48, toast}, a.message, warn, center = true) }
    _ = s.RenderPresent(a.renderer)
}

settings_page :: proc(a: ^App, y0: int) -> int {
    y, w := y0, a.width
    external := a.status.mode != "" && a.server == nil
    open := a.advanced && !external
    relay_env := eco.env("ECO_RELAY") != ""
    rows := 3 if relay_env else 4
    height := (1 if external else 2)*ROW+8+(rows*46+50 if open else 0)
    fill(a, {24, y, w-48, height}, card, 12)
    y += 4
    switch_row(a, y, .Power, "Open at login", a.login, {kind = .Login}, first = true)
    if external { return y0+height+16 }
    y += ROW
    hover := hit_area(a, {24, y, w-48, ROW}, {kind = .Advanced})
    row(a, y, ROW, .Sliders, "Advanced", hover || open)
    icon(a, .Down, w-42-17, y+ROW/2, ink if hover else muted)
    if !open { return y0+height+16 }
    y += ROW
    labels := [4]string{"Address", "Start folder", "Terminal", "Coordinator"}
    hints := [4]string{"IP:port", "/path", "Command", "IP:port key"}
    targets := [4]^string{&a.draft_address, &a.draft_path, &a.draft_terminal, &a.draft_relay}
    for label, i in labels[:rows] {
        text(a, {71, y, 130, 36}, label, muted)
        field(a, {200, y, w-242, 36}, targets[i], hints[i], {kind = .Save})
        y += 46
    }
    right := w-42
    button_left(a, &right, y+19, "Save", {kind = .Save}, .Primary)
    return y0+height+16
}

fill_drafts :: proc(a: ^App) {
    replace(&a.draft_address, a.cfg.address)
    replace(&a.draft_path, a.cfg.root)
    replace(&a.draft_terminal, a.cfg.terminal)
    replace(&a.draft_relay, relay_text(a.relay))
}

// The coordinator as one line, with its key. Empty for none.
relay_text :: proc(r: eco.Saved_Relay) -> string { return "" if r.address == "" else fmt.tprintf("%s %s", r.address, r.key) }

save_settings :: proc(a: ^App) {
    old := a.cfg
    next := Config{strings.trim_space(a.draft_address), strings.trim_space(a.draft_path), strings.trim_space(a.draft_terminal)}
    text := fmt.tprintf("listen_addr=%s\nroot_path=%s\nterminal_command=%s\n", next.address, next.root, next.terminal)
    if parsed, ok := parse_config(text, ""); !ok || parsed != next {
        notice(a, "The address needs a number and a port, and the folder its whole path.")
        return
    }
    if eco.env("ECO_RELAY") == "" && strings.trim_space(a.draft_relay) != relay_text(a.relay) {
        f := strings.fields(a.draft_relay, context.temp_allocator)
        args: []string
        switch {
        case len(f) == 0: args = {"clear"}
        case len(f) == 2 && a.relay.mapped: args = {"set", f[0], f[1], "--map"}
        case len(f) == 2: args = {"set", f[0], f[1]}
        }
        if args == nil || eco.relay_settings(args) != 0 { notice(a, "The coordinator needs its address and its key."); return }
    }
    if !save_config(a.config_path, next) { failed(a); return }
    a.cfg = {strings.clone(next.address), strings.clone(next.root), strings.clone(next.terminal)}
    delete(old.address); delete(old.root); delete(old.terminal)
    a.advanced = false
    stop_server(a)
    a.wanted, a.refresh = true, 0
    notice(a, "Saved")
}

broken_page :: proc(a: ^App, y0: int) -> int {
    loses := ""
    switch a.broken {
    case "policy.conf": loses = "Your devices stay paired, with no access until you give it again."
    case "clients": loses = "Devices that connect here would have to pair again."
    case "servers", "hosts.conf": loses = "You would have to pair again with the computers you connect to."
    case "invites.conf": loses = "Invites that nobody used yet stop working."
    case "tray.conf": loses = "Address, start folder and terminal go back to the usual ones."
    }
    y := y0+max(20, (a.height-HEADER-220)/2)
    icon(a, .Warn, (a.width-34)/2, y+17, warn, 34)
    text(a, {24, y+50, a.width-48, 32}, fmt.tprintf("Eco cannot read %s", a.broken), ink, .Title, true)
    text(a, {24, y+88, a.width-48, 24}, loses, muted, .Body, true)
    w := button_width(a, "Start with a clean one", .Primary)
    button(a, {(a.width-w)/2, y+132, w, 34}, "Start with a clean one", {kind = .Clean}, .Primary)
    text(a, {24, y+176, a.width-48, 22}, fmt.tprintf("The old file stays in %s.", a.home), muted, .Small, true)
    return y+200
}
