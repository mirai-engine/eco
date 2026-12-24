// eco-desktop for Linux (X11 or portal) and Windows: one thread serves the eco server's requests over a
// private local endpoint and drives the desktop through the backend of its platform.
package main

import "core:c"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"
import dw "../desktop_wire"

when ODIN_OS == .Windows {
    foreign import desktop "../../.eco-deps/eco_desktop.lib"
} else {
    foreign import desktop "../../.eco-deps/libeco_desktop.a"
}

@(default_calling_convention="c")
foreign desktop {
    eco_install_signals :: proc() ---
    eco_stopping :: proc() -> c.int ---
    eco_poll :: proc(fds, events: [^]c.int, count, timeout: c.int) -> c.int ---
    eco_listen_local :: proc(name: cstring) -> c.int ---
    eco_accept_local :: proc(listener: c.int) -> c.int ---
    eco_read :: proc(fd: c.int, buf: rawptr, count: c.int) -> c.int ---
    eco_write :: proc(fd: c.int, buf: rawptr, count: c.int) -> c.int ---
    eco_close :: proc(fd: c.int) -> c.int ---
    eco_image_encode :: proc(rgb: [^]byte, width, height, format, quality: c.int,
                             out: [^]byte, capacity: c.int) -> c.int ---
}

POLL_READ :: 1
POLL_WRITE :: 4
POLL_CLOSED :: 8 | 16 | 32
CONNECTIONS_MAX :: 8
USAGE :: "usage: eco-desktop [--backend auto|x11|portal] ENDPOINT"

Connection :: struct {
    fd: c.int,
    header: [4]byte,
    received: int,
    request: [dynamic]byte,
    response: [dynamic]byte,
    sent: int,
    encoder: rawptr,
    video: Video_History,
    jpeg: bool, // no encoder here gives the codec it asked for, nor another
    control: bool,
    held: [64]Held_Key,
    buttons: bit_set[dw.Button],
}

Helper :: struct {
    backend: Backend,
    backend_name: string,
    ready: bool,
    last_active: time.Tick,
    info: dw.Info,
    // Native capture, scaled copy and encoded image, reused between captures.
    rgb, scaled, encoded: [dynamic]byte,
    held_buttons: bit_set[dw.Button],
    held_mods: u8,
}

fail :: proc(message: string, args: ..any) -> ! {
    fmt.eprintf("eco-desktop: ")
    fmt.eprintfln(message, ..args)
    os.exit(125)
}

main :: proc() {
    args := os.args[1:]
    backend_name := os.get_env("ECO_DESKTOP_BACKEND", context.temp_allocator)
    if len(args) == 3 && args[0] == "--backend" {
        backend_name, args = args[1], args[2:]
    }
    if len(args) != 1 || strings.has_prefix(args[0], "-") { fail(USAGE) }
    endpoint := args[0]

    helper := new(Helper)
    helper.backend_name = strings.clone(backend_name)
    defer delete(helper.backend_name)
    eco_install_signals()
    listener := listen_endpoint(endpoint)
    defer {
        if helper.ready {
            release_held(helper)
            backend_close(&helper.backend)
        }
        eco_close(listener)
        unlisten_endpoint(endpoint)
    }
    serve(helper, listener)
}

serve :: proc(helper: ^Helper, listener: c.int) {
    connections: [CONNECTIONS_MAX]Connection
    for &connection in connections { connection.fd = -1 }
    for eco_stopping() == 0 {
        free_all(context.temp_allocator)
        if helper.ready { backend_pump(&helper.backend) }
        fds: [CONNECTIONS_MAX+2]c.int
        events: [CONNECTIONS_MAX+2]c.int
        slots: [CONNECTIONS_MAX+2]int
        count := 0
        fds[0], events[0], slots[0] = listener, POLL_READ, -1
        count = 1
        for &connection, i in connections {
            if connection.fd < 0 { continue }
            fds[count], slots[count] = connection.fd, i
            events[count] = POLL_WRITE if len(connection.response) > 0 else POLL_READ
            count += 1
        }
        if helper.ready {
            if fd := backend_fd(&helper.backend); fd >= 0 {
                fds[count], events[count], slots[count] = fd, POLL_READ, -1
                count += 1
            }
        }
        if eco_poll(&fds[0], &events[0], c.int(count), backend_timeout()) < 0 { continue }
        if events[0] & POLL_READ != 0 {
            for {
                fd := eco_accept_local(listener)
                if fd < 0 { break }
                accepted := false
                if peer_allowed(fd) {
                    for &connection in connections {
                        if connection.fd >= 0 { continue }
                        connection = {fd = fd}
                        accepted = true
                        break
                    }
                }
                if !accepted { eco_close(fd) }
            }
        }
        for i in 1..<count {
            if slots[i] < 0 { continue }
            connection := &connections[slots[i]]
            if !pump_connection(helper, connection) {
                end_session(helper, connection)
                eco_close(connection.fd)
                delete(connection.request)
                delete(connection.response)
                connection^ = {fd = -1}
            }
        }
        when ODIN_OS == .Linux {
            if helper.ready && helper.backend.portal != nil {
                active := false
                for &connection in connections { if connection.fd >= 0 { active = true; break } }
                if active { helper.last_active = time.tick_now() }
                if !active && time.tick_since(helper.last_active) >= 30*time.Second {
                    release_held(helper)
                    backend_close(&helper.backend)
                    helper.backend, helper.ready = {}, false
                }
            }
        }
    }
    for &connection in connections {
        if connection.fd >= 0 { end_session(helper, &connection); eco_close(connection.fd) }
        delete(connection.request)
        delete(connection.response)
    }
}

// Reads one whole request, answers it, and writes the reply; false closes the connection.
pump_connection :: proc(helper: ^Helper, connection: ^Connection) -> bool {
    if len(connection.response) > 0 {
        left := connection.response[connection.sent:]
        n := eco_write(connection.fd, raw_data(left), c.int(min(len(left), 1 << 20)))
        if n == -2 { return true }
        if n <= 0 { return false }
        connection.sent += int(n)
        if connection.sent == len(connection.response) {
            clear(&connection.response)
            connection.sent = 0
            // Keep at most one capture-sized buffer per connection between requests.
            if cap(connection.response) > 1 << 20 { delete(connection.response); connection.response = {} }
        }
        return true
    }
    for {
        if connection.received < 4 {
            n := eco_read(connection.fd, &connection.header[connection.received], c.int(4-connection.received))
            if n == -2 { return true }
            if n <= 0 { return false }
            connection.received += int(n)
            if connection.received < 4 { continue }
            size := int(dw.get_u32(connection.header[:]))
            if size < 2 || size > dw.DESKTOP_REQUEST_MAX { return false }
            resize(&connection.request, size)
        }
        offset := connection.received-4
        if offset < len(connection.request) {
            left := connection.request[offset:]
            n := eco_read(connection.fd, raw_data(left), c.int(len(left)))
            if n == -2 { return true }
            if n <= 0 { return false }
            connection.received += int(n)
            if connection.received-4 < len(connection.request) { continue }
        }
        connection.received = 0
        handle_request(helper, connection, connection.request[:], &connection.response)
        return true
    }
}

respond :: proc(out: ^[dynamic]byte, ok: bool, payload: ..[]byte) {
    size := 1
    for part in payload { size += len(part) }
    reserve(out, 4+size)
    header: [5]byte
    dw.put_u32(header[:], u32(size))
    header[4] = 0 if ok else 1
    append(out, ..header[:])
    for part in payload { append(out, ..part) }
}

respond_error :: proc(out: ^[dynamic]byte, message: string) {
    text := message
    if len(text) > dw.DESKTOP_ERROR_MAX {
        end := dw.DESKTOP_ERROR_MAX
        for end > 0 && text[end] & 0xc0 == 0x80 { end -= 1 }
        text = text[:end]
    }
    if text == "" { text = "desktop helper failed" }
    respond(out, false, transmute([]byte)text)
}

handle_request :: proc(helper: ^Helper, connection: ^Connection, request: []byte, out: ^[dynamic]byte) {
    if len(request) < 2 || request[0] != dw.DESKTOP_VERSION {
        respond_error(out, dw.HELPER_MISMATCH)
        return
    }
    action := dw.Action(request[1])
    // Opening the Wayland portal can display a system permission dialog.
    if !helper.ready {
        if error := backend_open(&helper.backend,helper.backend_name); error != "" {
            respond_error(out,error)
            return
        }
        helper.ready = true
    }
    if action == .Video {
        if error := video_request(helper, connection, request, out); error != "" { respond_error(out, error) }
        return
    }
    if action == .Control && !connection.control && dw.validate(.Control, request) == "" {
        connection.control = true
        respond(out, true)
        return
    }
    if connection.control {
        if error := control_event(helper, connection, request); error != "" { respond_error(out, error) } else {
            respond(out, true)
        }
        return
    }
    if error := dw.validate_request(request); error != "" {
        respond_error(out, error)
        return
    }
    error: string
    #partial switch dw.Action(request[1]) {
    case .Info:
        if error = refresh_info(helper); error == "" {
            body := make([dynamic]byte, context.temp_allocator)
            dw.encode_info(&body, &helper.info)
            respond(out, true, body[:])
            return
        }
    case .Capture:
        capture, _ := dw.decode_capture(request)
        meta: [dw.DESKTOP_META_SIZE]byte
        image: []byte
        if image, error = capture_image(helper, capture, meta[:]); error == "" {
            respond(out, true, meta[:], image)
            return
        }
    case .Move ..= .Scroll:
        pointer, _ := dw.decode_pointer(request)
        error = pointer_action(helper, pointer)
    case .Type:
        error = backend_type(&helper.backend, string(request[2:]))
    case .Key:
        keys: [dw.DESKTOP_KEYS_MAX]dw.Key
        count, _ := dw.decode_keys(request, keys[:])
        error = press_keys(helper, keys[:count])
    case .Clipboard_Get:
        text := make([dynamic]byte, context.temp_allocator)
        if error = backend_clipboard_get(&helper.backend, &text); error == "" {
            if len(text) > dw.DESKTOP_CLIPBOARD_GET_MAX {
                error = "the clipboard holds more than 1 MiB of text"
            } else {
                respond(out, true, text[:])
                return
            }
        }
    case .Clipboard_Set:
        error = backend_clipboard_set(&helper.backend, request[2:])
    }
    if error != "" { respond_error(out, error) } else { respond(out, true) }
}

refresh_info :: proc(helper: ^Helper) -> string {
    helper.info = {}
    if error := backend_monitors(&helper.backend, &helper.info); error != "" { return error }
    info := &helper.info
    if info.count == 0 { return "no desktop monitor found" }
    // Ids follow the bounds sorted by (x, y); exactly one monitor answers to id 0.
    for i in 1..<info.count {
        for j := i; j > 0; j -= 1 {
            a, b := info.monitors[j-1], info.monitors[j]
            if a.x < b.x || (a.x == b.x && a.y <= b.y) { break }
            info.monitors[j-1], info.monitors[j] = b, a
        }
    }
    primary := -1
    for &monitor, i in info.monitors[:info.count] {
        monitor.id = i+1
        if monitor.primary && primary < 0 { primary = i } else { monitor.primary = false }
    }
    if primary < 0 { info.monitors[0].primary = true }
    info.layout = dw.layout_serial(info.monitors[:info.count])
    x, y, known := backend_pointer_position(&helper.backend)
    if known {
        for monitor in info.monitors[:info.count] {
            if x >= monitor.x && y >= monitor.y && x < monitor.x+monitor.width && y < monitor.y+monitor.height {
                info.pointer_monitor = monitor.id
                info.pointer_x = dw.input_to_pixel(x, monitor.x, monitor.width, monitor.pixel_width)
                info.pointer_y = dw.input_to_pixel(y, monitor.y, monitor.height, monitor.pixel_height)
                break
            }
        }
    }
    return ""
}

capture_image :: proc(helper: ^Helper, capture: dw.Capture, meta: []byte) -> ([]byte, string) {
    if error := refresh_info(helper); error != "" { return nil, error }
    monitor, error := dw.find_monitor(&helper.info, capture.monitor)
    if error != "" { return nil, error }
    pixels := monitor.pixel_width*monitor.pixel_height*3
    resize(&helper.rgb, pixels)
    if error = backend_grab(&helper.backend, monitor, capture.cursor, helper.rgb[:]); error != "" { return nil, error }
    width, height := dw.fit(monitor.pixel_width, monitor.pixel_height, capture.max_dim)
    image, image_error := encode_image(helper, helper.rgb[:], monitor.pixel_width, monitor.pixel_height,
                                       width, height, capture)
    if image_error != "" { return nil, image_error }
    dw.encode_meta(meta, {
        layout = helper.info.layout, monitor = monitor.id, format = capture.format, max_dim = capture.max_dim,
        pixel_width = monitor.pixel_width, pixel_height = monitor.pixel_height,
        image_width = width, image_height = height,
        x = monitor.x, y = monitor.y, width = monitor.width, height = monitor.height,
    })
    return image, ""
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

set_button :: proc(helper: ^Helper, button: dw.Button, down: bool) -> string {
    if error := backend_button(&helper.backend, button, down); error != "" { return error }
    if down { helper.held_buttons += {button} } else { helper.held_buttons -= {button} }
    return ""
}

pointer_action :: proc(helper: ^Helper, pointer: dw.Pointer) -> string {
    target: Target
    if pointer.has_point {
        error: string
        if target, error = pointer_target(helper, pointer); error != "" { return error }
        if error = backend_move(&helper.backend, target.x, target.y); error != "" { return error }
    } else if pointer.layout != 0 {
        if error := refresh_info(helper); error != "" { return error }
        if pointer.layout != helper.info.layout { return dw.LAYOUT_CHANGED }
    }
    defer backend_flush(&helper.backend)
    if error := set_mods(helper, pointer.mods, true); error != "" { return error }
    error: string
    #partial switch pointer.action {
    case .Mouse_Down: error = set_button(helper, pointer.button, true)
    case .Mouse_Up: error = set_button(helper, pointer.button, false)
    case .Click:
        for _ in 0..<pointer.count {
            if error = set_button(helper, pointer.button, true); error != "" { break }
            if error = set_button(helper, pointer.button, false); error != "" { break }
        }
    case .Drag:
        if error = set_button(helper, pointer.button, true); error != "" { break }
        for step in 1..=dw.DESKTOP_DRAG_STEPS {
            backend_flush(&helper.backend)
            time.sleep(150*time.Millisecond/dw.DESKTOP_DRAG_STEPS)
            x := target.x + (target.x2-target.x)*step/dw.DESKTOP_DRAG_STEPS
            y := target.y + (target.y2-target.y)*step/dw.DESKTOP_DRAG_STEPS
            if error = backend_move(&helper.backend, x, y); error != "" { break }
        }
        if release := set_button(helper, pointer.button, false); error == "" { error = release }
    case .Scroll:
        error = backend_scroll(&helper.backend, pointer.x2, pointer.y2)
    }
    if release := set_mods(helper, pointer.mods, false); error == "" { error = release }
    return error
}

press_keys :: proc(helper: ^Helper, keys: []dw.Key) -> string {
    resolved: [dw.DESKTOP_KEYS_MAX]Resolved_Key
    for key, i in keys {
        error: string
        if resolved[i], error = backend_resolve_key(&helper.backend, key); error != "" { return error }
    }
    defer backend_flush(&helper.backend)
    for key, i in keys {
        if error := set_mods(helper, key.mods, true); error != "" { return error }
        error := backend_tap(&helper.backend, resolved[i])
        if release := set_mods(helper, key.mods, false); error == "" { error = release }
        if error != "" { return error }
    }
    return ""
}

release_held :: proc(helper: ^Helper) {
    for button in helper.held_buttons { _ = backend_button(&helper.backend, button, false) }
    _ = set_mods(helper, helper.held_mods, false)
    helper.held_buttons, helper.held_mods = {}, 0
    backend_flush(&helper.backend)
}
