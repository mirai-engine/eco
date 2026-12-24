// The two windows that come by themselves: a request, and who is using the screen. Neither takes the keyboard.
package tray

import "core:fmt"
import "core:math"
import "core:strings"
import win "core:sys/windows"
import s "vendor:sdl3"
import eco ".."

Marker :: struct {
    using pane: Pane,
    key: string,
    row: Screen_Row, // of this frame
    placed, dragging: bool,
    grab: Point,
}

POPUP_W :: 400
POPUP_BG :: 0x143630
MARKER_H :: 40
FLOAT_GAP :: 12
// A click meant for what was there before does not answer.
CLICK_GUARD :: 700 // ms

open_float :: proc(p: ^Pane, title: cstring) -> bool {
    props := s.CreateProperties()
    defer s.DestroyProperties(props)
    _ = s.SetStringProperty(props, s.PROP_WINDOW_CREATE_TITLE_STRING, title)
    _ = s.SetNumberProperty(props, s.PROP_WINDOW_CREATE_WIDTH_NUMBER, POPUP_W)
    _ = s.SetNumberProperty(props, s.PROP_WINDOW_CREATE_HEIGHT_NUMBER, MARKER_H)
    flags := s.WindowFlags{.HIDDEN, .BORDERLESS, .ALWAYS_ON_TOP, .UTILITY, .NOT_FOCUSABLE, .HIGH_PIXEL_DENSITY}
    when ODIN_OS != .Windows { flags += {.TRANSPARENT} }
    _ = s.SetNumberProperty(props, s.PROP_WINDOW_CREATE_FLAGS_NUMBER, transmute(i64)flags)
    when ODIN_OS == .Darwin {
        if s.GetCurrentVideoDriver() == "cocoa" { _ = s.SetPointerProperty(props, s.PROP_WINDOW_CREATE_COCOA_WINDOW_POINTER, eco_mac_panel()) }
    }
    // Without a window manager in between, X11 shows it on every workspace and never focuses it.
    _ = s.SetHint(s.HINT_X11_FORCE_OVERRIDE_REDIRECT, "1")
    p.window = s.CreateWindowWithProperties(props)
    _ = s.SetHint(s.HINT_X11_FORCE_OVERRIDE_REDIRECT, "0")
    if p.window == nil { return false }
    p.renderer = s.CreateRenderer(p.window, nil)
    return p.renderer != nil && open_pane(p) && measure(p)
}

// The marker has to be ready before anybody uses the screen, as the server asks for it first.
open_floating :: proc(a: ^App) {
    a.marker_ok = open_float(&a.markers[0], "Eco marker")
    if !a.marker_ok { notice(a, "Eco cannot show who uses this screen here, so only devices with full access can."); a.notice_until = max(u64) }
    if !open_float(&a.popup, "Eco request") { close_pane(&a.popup) }
}

close_floating :: proc(a: ^App) {
    close_pane(&a.popup)
    for &m in a.markers { close_pane(&m.pane); delete(m.key) }
}

resize :: proc(p: ^Pane, w, h: int) {
    if w == p.width && h == p.height { return }
    ww, wh := i32(math.ceil(f32(w)*p.window_scale)), i32(math.ceil(f32(h)*p.window_scale))
    _ = s.SetWindowSize(p.window, ww, wh)
    _ = s.SyncWindow(p.window)
    when ODIN_OS == .Windows {
        hwnd := win.HWND(s.GetPointerProperty(s.GetWindowProperties(p.window), s.PROP_WINDOW_WIN32_HWND_POINTER, nil))
        round := i32(f32(min(h, 40))*p.window_scale)
        if hwnd != nil { win.SetWindowRgn(hwnd, CreateRoundRectRgn(0, 0, ww+1, wh+1, round, round), true) }
    }
}

when ODIN_OS == .Windows {
    foreign import gdi "system:gdi32.lib"
    @(default_calling_convention = "system")
    foreign gdi { CreateRoundRectRgn :: proc(x1, y1, x2, y2, w, h: i32) -> win.HRGN --- }
}

// Clears the window and draws its background, with a thin edge to tell it from what is behind.
begin_float :: proc(p: ^Pane, color: u32, radius: int) -> bool {
    if !measure(p) { return false }
    p.base = color
    _ = s.SetRenderDrawColor(p.renderer, u8(line>>16 & 255), u8(line>>8 & 255), u8(line & 255), 255 when ODIN_OS == .Windows else 0)
    _ = s.RenderClear(p.renderer)
    fill(p, {0, 0, p.width, p.height}, 0x2f4a4b, radius)
    fill(p, {1, 1, p.width-2, p.height-2}, color, radius-1)
    return true
}

end_float :: proc(p: ^Pane) {
    _ = s.RenderPresent(p.renderer)
    if p.shown { return }
    p.shown = true
    _ = s.SetHint(s.HINT_WINDOW_ACTIVATE_WHEN_SHOWN, "0")
    _ = s.ShowWindow(p.window)
    _ = s.SetHint(s.HINT_WINDOW_ACTIVATE_WHEN_SHOWN, "1")
    when ODIN_OS == .Darwin {
        if panel := s.GetPointerProperty(s.GetWindowProperties(p.window), s.PROP_WINDOW_COCOA_WINDOW_POINTER, nil); panel != nil { eco_mac_front(panel) }
    }
    _ = s.RenderPresent(p.renderer)
}

hide_float :: proc(p: ^Pane) {
    if !p.shown { return }
    _ = s.HideWindow(p.window)
    p.shown, p.mx, p.my = false, -1, -1
}

// Keeps what floats in its place and on top. True when something has to be drawn.
poll_floating :: proc(a: ^App, now: u64) -> (dirty: bool) {
    if a.popup_since != 0 && now >= a.popup_since+CLICK_GUARD { a.popup_since = 0; dirty = true }
    when ODIN_OS == .Darwin {
        // macOS tells only the window with the keyboard that the mouse is over it.
        hover :: proc(p: ^Pane) -> bool {
            if !p.shown { return false }
            x, y: f32
            wx, wy: i32
            _ = s.GetGlobalMouseState(&x, &y)
            _ = s.GetWindowPosition(p.window, &wx, &wy)
            mx, my := int(x)-int(wx), int(y)-int(wy)
            if !inside({0, 0, p.width, p.height}, mx, my) { mx, my = -1, -1 }
            defer p.mx, p.my = mx, my
            return mx != p.mx || my != p.my
        }
        dirty |= hover(&a.popup)
        for &m in a.markers { dirty |= hover(&m) }
    }
    when ODIN_OS == .Linux {
        // Another full-screen window may have covered it since.
        @(static) next: u64
        if now >= next {
            next = now+1000
            _ = s.SetHint(s.HINT_WINDOW_ACTIVATE_WHEN_RAISED, "0")
            for &m in a.markers { if m.shown { _ = s.RaiseWindow(m.window) } }
            if a.popup.shown { _ = s.RaiseWindow(a.popup.window) }
            _ = s.SetHint(s.HINT_WINDOW_ACTIVATE_WHEN_RAISED, "1")
        }
    }
    return
}

draw_floating :: proc(a: ^App, now: u64) {
    draw_markers(a)
    draw_popup(a, now)
}

// One for each person. The marker of someone stays where the owner left it until they go.
draw_markers :: proc(a: ^App) {
    for &m in a.markers { m.row = {} }
    next: for r in a.status.screens {
        for &m in a.markers { if m.key == r.key { m.row = {r.key, r.label, r.control || m.row.control, r.once}; continue next } }
        for &m in a.markers {
            if m.key != "" { continue }
            if m.window == nil && !open_float(&m.pane, "Eco marker") { close_pane(&m.pane); break }
            replace(&m.key, r.key)
            m.row, m.placed = r, false
            continue next
        }
        // Nobody uses this screen without a marker.
        a.marker_ok = false
        break
    }
    for &m, i in a.markers {
        if m.key == "" { continue }
        if m.row.key == "" { hide_float(&m); m.dragging = false; replace(&m.key, ""); continue }
        name := device_name(a, m.key, m.row.label)
        labels := screen_labels
        name_w := min(text_width(&m, name), 180)
        resize(&m, 13+17+9+name_w+14+segment_width(&m, labels[:])+4, MARKER_H)
        if !m.placed {
            m.placed = true
            area, scale := float_area(s.GetPrimaryDisplay()), m.window_scale
            _ = s.SetWindowPosition(m.window, area.x+(area.w-i32(f32(m.width)*scale))/2,
                                    area.y+i32(f32(FLOAT_GAP+i*(MARKER_H+8))*scale))
        }
        if !begin_float(&m, bg, MARKER_H/2) { a.marker_ok = false; continue }
        icon(&m, .Pointer if m.row.control else .Eye, 13, MARKER_H/2, warn if m.row.control else accent)
        text(&m, {39, 0, name_w, MARKER_H}, name)
        right := m.width-4
        segment_left(&m, &right, MARKER_H/2, labels[:], 2 if m.row.control else 1, {kind = .Screen, key = m.key}, true, 16)
        end_float(&m)
    }
}

float_area :: proc(display: s.DisplayID) -> (area: s.Rect) {
    if !s.GetDisplayUsableBounds(display, &area) { area = {0, 0, 1280, 720} }
    return
}

drag :: proc(m: ^Marker, x, y: f32) {
    wx, wy, w, h: i32
    _ = s.GetWindowPosition(m.window, &wx, &wy)
    _ = s.GetWindowSize(m.window, &w, &h)
    to := s.Point{wx+i32(x-m.grab.x), wy+i32(y-m.grab.y)}
    // It can go to any display and never out of them.
    area := float_area(s.GetDisplayForPoint({to.x+w/2, to.y+h/2}))
    _ = s.SetWindowPosition(m.window, clamp(to.x, area.x, area.x+area.w-w), clamp(to.y, area.y, area.y+area.h-h))
}

// "NAME wants to ...".
request_text :: proc(a: ^App) -> string {
    q := &a.status.access
    if a.status.pending.ticket != "" {
        label := a.status.pending.label
        if strings.has_prefix(label, "both:") { label = label[strings.last_index_byte(label, ':')+1:] }
        return fmt.tprintf("%s wants to pair", label)
    }
    name := device_name(a, q.key, q.label)
    switch {
    case q.agents: return fmt.tprintf("%s wants to use your AI accounts", name)
    case q.name == eco.REQUEST_PC: return fmt.tprintf("%s wants full access to this computer", name)
    case q.name == eco.REQUEST_CONTROL: return fmt.tprintf("%s wants to control your screen", name)
    case q.name == eco.REQUEST_WATCH: return fmt.tprintf("%s wants to watch your screen", name)
    case q.mask == 0: return fmt.tprintf("%s asks for a folder called %s", name, q.name)
    }
    verbs := [3]string{"read", "edit", "edit and run programs in"}
    return fmt.tprintf("%s wants to %s %s", name, verbs[folder_level(q.mask)], q.name)
}

draw_popup :: proc(a: ^App, now: u64) {
    p := &a.popup
    if p.window == nil { return }
    ticket := a.status.pending.ticket if a.status.pending.ticket != "" else a.status.access.ticket
    if ticket == "" || ticket == a.answered {
        if ticket == "" { replace(&a.popup_ticket, "") }
        if a.mac_due && a.mac_known && mac_missing(a) { draw_mac_popup(a) } else { hide_float(p) }
        return
    }
    if ticket != a.popup_ticket {
        replace(&a.popup_ticket, ticket)
        a.popup_since, a.agent_mask = now, 7
    }
    pair, agents := a.status.pending.ticket != "", a.status.access.agents
    unknown := !pair && !agents && a.status.access.mask == 0
    title := request_text(a)
    height := 18+paragraph(p, 20, 0, POPUP_W-40, title, draw = false, size = .Large)
    body := height+14
    if pair { height += 80 }
    if agents { height += 48 }
    note := a.message if !a.visible else ""
    if note != "" { height += 10+paragraph(p, 20, 0, POPUP_W-40, note, draw = false, size = .Small) }
    height += 16+34+18
    popup_place(p, height)
    if !begin_float(p, POPUP_BG, 14) { return }
    y := 18+paragraph(p, 20, 18, POPUP_W-40, title, ink, .Large)
    if pair {
        text(p, {20, body, 200, 34}, a.status.pending.code, accent, .Title)
        text(p, {20, body+38, POPUP_W-40, 20}, "Pair only if the other screen shows this number.", 0xc3d6d3, .Small)
        y += 80
    }
    if agents { provider_chips(p, 20, body+15, a.agent_mask, {kind = .AskedProvider}); y += 48 }
    if note != "" { y += 10+paragraph(p, 20, y+10, POPUP_W-40, note, warn, .Small) }
    p.dim = a.popup_since != 0
    y += 16+17
    button(p, {14, y-17, button_width(p, "Deny", .Danger), 34}, "Deny", {kind = .Answer, key = ticket, index = int(Answer.Deny)}, .Danger)
    right := p.width-20
    switch {
    case pair: button_left(p, &right, y, "Pair", {kind = .Answer, key = ticket, index = int(Answer.Always)}, .Primary)
    case unknown: button_left(p, &right, y, "Choose folder", {kind = .Browse, value = a.status.access.name}, .Primary)
    case:
        button_left(p, &right, y, "Allow once", {kind = .Answer, key = ticket, index = int(Answer.Once)}, .Primary)
        button_left(p, &right, y, "Always allow", {kind = .Answer, key = ticket, index = int(Answer.Always)})
    }
    p.dim = false
    end_float(p)
}

// At the top right of the display where the mouse is.
popup_place :: proc(p: ^Pane, height: int) {
    resize(p, POPUP_W, height)
    if p.shown { return }
    x, y: f32
    _ = s.GetGlobalMouseState(&x, &y)
    area := float_area(s.GetDisplayForPoint({i32(x), i32(y)}))
    gap := i32(FLOAT_GAP*p.window_scale)
    _ = s.SetWindowPosition(p.window, area.x+area.w-i32(POPUP_W*p.window_scale)-gap, area.y+gap)
}

// The owner allowed the screen, and macOS has a switch of its own for it.
draw_mac_popup :: proc(a: ^App) {
    p := &a.popup
    popup_place(p, 62+48*mac_rows(a))
    if !begin_float(p, POPUP_BG, 14) { return }
    text(p, {20, 16, POPUP_W-80, 28}, "macOS has to allow it too", ink, .Large)
    right := POPUP_W-14
    cross_left(p, &right, 30, {kind = .MacLater})
    mac_switches(a, p, 20, 52, POPUP_W-20)
    end_float(p)
}
