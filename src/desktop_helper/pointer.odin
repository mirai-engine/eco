// The pointer of whoever controls this computer: desktop_pointer.c decides when it needs the owner's
// pointer, and the backend runs the steps and draws it.
package main

import "core:c"
import "core:time"
import dw "../desktop_wire"

when ODIN_OS == .Windows {
    foreign import desktop "../../.eco-deps/eco_desktop.lib"
} else {
    foreign import desktop "../../.eco-deps/libeco_desktop.a"
}

// Mirrors desktop_pointer.h.
Pointer :: struct {
    x, y: f64,
    placed, direct, taken, held, dropped, pressed, clicks, button: c.int,
    press_x, press_y: f64,
    since, back_at: i64,
    last_button, count: c.int,
    last_x, last_y: f64,
    last: i64,
}
Step_Kind :: enum c.int { Take = 1, Move, Down, Up, Scroll, Give_Back }
Pointer_Step :: struct {
    kind: Step_Kind,
    button, count: c.int,
    x, y: f64,
}
#assert(size_of(Pointer) == 112 && size_of(Pointer_Step) == 32)
POINTER_STEPS :: 16
POINTER_TIP :: 3
POINTER_PIXELS :: 1200*200
Seen :: enum c.int { Owner_Holds, Own_Window }
Seen_Set :: bit_set[Seen; c.int]

@(default_calling_convention="c")
foreign desktop {
    eco_pointer_move :: proc(p: ^Pointer, x, y: f64, seen: Seen_Set, now: i64, out: [^]Pointer_Step) -> c.int ---
    eco_pointer_button :: proc(p: ^Pointer, button, down: c.int, seen: Seen_Set, now: i64, out: [^]Pointer_Step) -> c.int ---
    eco_pointer_scroll :: proc(p: ^Pointer, dx, dy: c.int, seen: Seen_Set, now: i64, out: [^]Pointer_Step) -> c.int ---
    eco_pointer_tick :: proc(p: ^Pointer, seen: Seen_Set, now: i64, out: [^]Pointer_Step) -> c.int ---
    eco_pointer_commit :: proc(p: ^Pointer, seen: Seen_Set, now: i64, out: [^]Pointer_Step) -> c.int ---
    eco_pointer_cancel :: proc(p: ^Pointer) ---
    eco_pointer_release :: proc(p: ^Pointer, out: [^]Pointer_Step) -> c.int ---
    eco_pointer_wait :: proc(p: ^Pointer, now: i64) -> c.int ---
    eco_pointer_target :: proc(p: ^Pointer, x, y: ^f64) ---
    eco_pointer_draw :: proc(name: cstring, arrow: c.int, scale: f64, out: [^]u32, capacity: c.int,
                             width, height: ^c.int) -> c.int ---
}

// How long the pointer of single commands stays on the screen.
POINTER_LINGER :: 3*time.Second
// How long a button that a single command pressed stays down without another one.
HOLD_LINGER :: 30*time.Second
OWNER_WAIT :: 500*time.Millisecond
OWNER_BUSY :: "the mouse of that computer is in use"
OWN_WINDOW :: "Eco's own windows take no remote input"

now_ms :: proc() -> i64 { return time.tick_now()._nsec/1_000_000 }

pointer_position :: proc(helper: ^Helper) -> (x, y: int, known: bool) {
    if helper.pointer.placed != 0 { return int(helper.pointer.x), int(helper.pointer.y), true }
    return backend_pointer_position(&helper.backend)
}

pointer_seen :: proc(helper: ^Helper) -> Seen_Set {
    x, y: f64
    eco_pointer_target(&helper.pointer, &x, &y)
    seen := backend_seen(&helper.backend, int(x), int(y))
    // Buttons that this side holds look like the owner's.
    if helper.pointer.held != 0 || helper.pointer.direct != 0 { seen -= {.Owner_Holds} }
    return seen
}

run_steps :: proc(helper: ^Helper, steps: []Pointer_Step) -> string {
    if len(steps) == 0 { return "" }
    defer backend_flush(&helper.backend)
    return backend_steps(&helper.backend, steps)
}

move_pointer :: proc(helper: ^Helper, x, y: int) -> string {
    steps: [POINTER_STEPS]Pointer_Step
    // Only a press that waits asks what is under it.
    waiting := helper.pointer.pressed != 0 || helper.pointer.clicks != 0
    seen := pointer_seen(helper) if waiting else {}
    return run_steps(helper, steps[:eco_pointer_move(&helper.pointer, f64(x), f64(y), seen, now_ms(), &steps[0])])
}

set_button :: proc(helper: ^Helper, button: dw.Button, down: bool) -> string {
    steps: [POINTER_STEPS]Pointer_Step
    n := eco_pointer_button(&helper.pointer, c.int(button), c.int(down), pointer_seen(helper), now_ms(), &steps[0])
    return run_steps(helper, steps[:n])
}

commit_pointer :: proc(helper: ^Helper) {
    if helper.pointer.pressed == 0 { return }
    steps: [POINTER_STEPS]Pointer_Step
    _ = run_steps(helper, steps[:eco_pointer_commit(&helper.pointer, pointer_seen(helper), now_ms(), &steps[0])])
}

// Nobody types into Eco's own windows from outside.
key_refused :: proc(helper: ^Helper) -> string {
    return OWN_WINDOW if backend_own_focus(&helper.backend) else ""
}

// Runs what is due, keeps the picture on the screen and returns how long the caller may sleep.
pump_pointer :: proc(helper: ^Helper, connections: []Connection, timeout: c.int) -> c.int {
    p := &helper.pointer
    if p.pressed != 0 || p.clicks != 0 || p.back_at != 0 {
        steps: [POINTER_STEPS]Pointer_Step
        _ = run_steps(helper, steps[:eco_pointer_tick(p, pointer_seen(helper), now_ms(), &steps[0])])
    }
    name := ""
    controlled := false
    for &connection in connections {
        if connection.fd < 0 || !connection.control { continue }
        controlled = true
        name = string(connection.label[:connection.label_len])
    }
    used := helper.pointer_used != {}
    if used && !controlled && p.held != 0 && time.tick_since(helper.pointer_used) >= HOLD_LINGER { release_held(helper) }
    ended := helper.controlled && !controlled
    helper.controlled = controlled
    if used && !controlled && p.held == 0 && (ended || time.tick_since(helper.pointer_used) >= POINTER_LINGER) {
        helper.pointer_used = {}
        backend_hide_pointer(&helper.backend)
        used = false
    }
    if used { backend_show_pointer(&helper.backend, int(p.x), int(p.y), name) }
    if wait := eco_pointer_wait(p, now_ms()); wait >= 0 { return min(timeout, wait) }
    return timeout
}

// Input coordinates of the image point of a pointer request, after the layout check.
Target :: struct {
    x, y, x2, y2: int,
}

pointer_target :: proc(helper: ^Helper, pointer: dw.Pointer) -> (target: Target, error: string) {
    if error = refresh_info(helper); error != "" { return }
    if pointer.layout != 0 && pointer.layout != helper.info.layout { return {}, dw.LAYOUT_CHANGED }
    monitor: ^dw.Monitor
    if monitor, error = dw.find_monitor(&helper.info, pointer.monitor); error != "" { return }
    points := [2][2]int{{pointer.x, pointer.y}, {pointer.x2, pointer.y2}}
    out: [2][2]int
    for point, i in points {
        if i == 1 && pointer.action != .Drag { break }
        px, py: int
        if px, py, error = dw.point_to_pixel(monitor, pointer.max_dim, point[0], point[1]); error != "" { return }
        out[i] = {dw.pixel_to_input(px, monitor.pixel_width, monitor.x, monitor.width),
                  dw.pixel_to_input(py, monitor.pixel_height, monitor.y, monitor.height)}
    }
    return {out[0][0], out[0][1], out[1][0], out[1][1]}, ""
}

// A single command cannot be taken back later, so it waits for the owner here and says when it fails.
pointer_ready :: proc(helper: ^Helper) -> string {
    deadline := time.tick_add(time.tick_now(), OWNER_WAIT)
    for {
        seen := pointer_seen(helper)
        if .Own_Window in seen { return OWN_WINDOW }
        if .Owner_Holds not_in seen { return "" }
        if time.tick_diff(time.tick_now(), deadline) <= 0 { return OWNER_BUSY }
        time.sleep(15*time.Millisecond)
    }
}

// `live` input comes from a person: a press may still become a click or a drag.
pointer_action :: proc(helper: ^Helper, pointer: dw.Pointer, live := false) -> string {
    target: Target
    if pointer.has_point {
        error: string
        if target, error = pointer_target(helper, pointer); error != "" { return error }
    } else if pointer.layout != 0 {
        if error := refresh_info(helper); error != "" { return error }
        if pointer.layout != helper.info.layout { return dw.LAYOUT_CHANGED }
    }
    p := &helper.pointer
    if p.placed == 0 {
        if x, y, known := backend_pointer_position(&helper.backend); known { p.x, p.y, p.placed = f64(x), f64(y), 1 }
    }
    if error := backend_open_pointer(&helper.backend, p); error != "" { return error }
    helper.pointer_used = time.tick_now()
    if pointer.has_point {
        if error := move_pointer(helper, target.x, target.y); error != "" { return error }
    }
    if !live && pointer.action != .Move && pointer.action != .Mouse_Up {
        if error := pointer_ready(helper); error != "" { return error }
        p.count = 0
    }
    if error := set_mods(helper, pointer.mods, true); error != "" { return error }
    error: string
    #partial switch pointer.action {
    case .Mouse_Down:
        error = set_button(helper, pointer.button, true)
        if !live { commit_pointer(helper) }
    case .Mouse_Up: error = set_button(helper, pointer.button, false)
    case .Click:
        for _ in 0..<pointer.count {
            if error = set_button(helper, pointer.button, true); error != "" { break }
            if error = set_button(helper, pointer.button, false); error != "" { break }
        }
    case .Drag:
        if error = set_button(helper, pointer.button, true); error != "" { break }
        commit_pointer(helper)
        for step in 1..=dw.DESKTOP_DRAG_STEPS {
            time.sleep(150*time.Millisecond/dw.DESKTOP_DRAG_STEPS)
            x := target.x + (target.x2-target.x)*step/dw.DESKTOP_DRAG_STEPS
            y := target.y + (target.y2-target.y)*step/dw.DESKTOP_DRAG_STEPS
            if error = move_pointer(helper, x, y); error != "" { break }
        }
        if release := set_button(helper, pointer.button, false); error == "" { error = release }
    case .Scroll:
        steps: [POINTER_STEPS]Pointer_Step
        n := eco_pointer_scroll(p, c.int(pointer.x2), c.int(pointer.y2), pointer_seen(helper), now_ms(), &steps[0])
        error = run_steps(helper, steps[:n])
    }
    if release := set_mods(helper, pointer.mods, false); error == "" { error = release }
    return error
}

MOD_ORDER :: [4]u8{dw.MOD_SHIFT, dw.MOD_CTRL, dw.MOD_ALT, dw.MOD_META}

set_mods :: proc(helper: ^Helper, mods: u8, down: bool) -> string {
    order := MOD_ORDER
    for i in 0..<4 {
        bit := order[i] if down else order[3-i]
        if mods & bit == 0 { continue }
        if error := backend_modifier(&helper.backend, bit, down); error != "" { return error }
        if down { helper.held_mods |= bit } else { helper.held_mods &~= bit }
    }
    return ""
}
