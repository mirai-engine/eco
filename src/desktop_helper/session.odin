package main

import "core:c"
import dw "../desktop_wire"

when ODIN_OS == .Windows {
    foreign import desktop "../../.eco-deps/eco_desktop.lib"
} else {
    foreign import desktop "../../.eco-deps/libeco_desktop.a"
}

@(default_calling_convention="c")
foreign desktop {
    eco_encoder_close :: proc(encoder: rawptr) ---
    eco_encode_video :: proc(encoder: ^rawptr, rgb: [^]byte, sw, sh, w, h, codec, fps, kbps, force: c.int,
                             out: [^]byte, capacity: c.int) -> c.int ---
}

video_request :: proc(helper: ^Helper, conn: ^Connection, request: []byte, out: ^[dynamic]byte) -> string {
    v, error := dw.decode_video(request)
    if error != "" || v.codec == .Mjpeg || conn.control { return "invalid video request" }
    if error = refresh_info(helper); error != "" { return error }
    m, lookup := dw.find_monitor(&helper.info, v.capture.monitor)
    if lookup != "" { return lookup }
    sw, sh := m.pixel_width, m.pixel_height
    w, h := dw.fit(sw, sh, v.capture.max_dim)
    w, h = w &~ 1, h &~ 1
    if w < 16 || h < 16 { return "video needs at least 16 pixels on each axis" }
    resize(&helper.rgb, sw*sh*3)
    when ODIN_OS == .Windows { helper.backend.streaming = true }
    defer { when ODIN_OS == .Windows { helper.backend.streaming = false } }
    if error = backend_grab(&helper.backend, m, v.capture.cursor, helper.rgb[:]); error != "" { return error }
    resize(&helper.encoded, dw.VIDEO_MAX+2)
    size := eco_encode_video(&conn.encoder, raw_data(helper.rgb), c.int(sw), c.int(sh), c.int(w), c.int(h),
                             c.int(v.codec), c.int(v.fps), c.int(v.bitrate), c.int(v.force),
                             raw_data(helper.encoded), c.int(len(helper.encoded)))
    if size <= 2 { return "no low-latency encoder for this size and codec; try --codec mjpeg" }
    respond(out, true, helper.encoded[:size])
    return ""
}

Held_Key :: struct { key: dw.Key, resolved: Resolved_Key }

release_control :: proc(helper: ^Helper, conn: ^Connection) {
    for &entry in conn.held {
        if entry.key != {} { _ = backend_key_state(&helper.backend, entry.resolved, false); entry = {} }
    }
    for button in conn.buttons { _ = set_button(helper, button, false) }
    conn.buttons = {}
    backend_flush(&helper.backend)
}

end_session :: proc(helper: ^Helper, conn: ^Connection) {
    if conn.control { release_control(helper, conn) }
    if conn.encoder != nil { eco_encoder_close(conn.encoder) }
    when ODIN_OS == .Windows {
        if conn.encoder != nil || (len(conn.request) >= 2 && dw.Action(conn.request[1]) == .Video) {
            eco_dxgi_close(helper.backend.duplication)
            helper.backend.duplication = nil
        }
    }
}

control_event :: proc(helper: ^Helper, conn: ^Connection, request: []byte) -> string {
    if error := dw.validate_control(request); error != "" { return error }
    action := dw.Action(request[1])
    #partial switch action {
    case .Release: release_control(helper, conn)
    case .Clipboard_Set: return backend_clipboard_set(&helper.backend, request[2:])
    case .Key_Down, .Key_Up:
        keys: [1]dw.Key
        _, _ = dw.decode_keys(request, keys[:])
        free_slot: ^Held_Key
        defer backend_flush(&helper.backend)
        for &entry in conn.held {
            if entry.key == {} { free_slot = &entry }
            if entry.key != keys[0] { continue }
            if action == .Key_Up {
                if error := backend_key_state(&helper.backend, entry.resolved, false); error != "" { return error }
                entry = {}
            }
            return ""
        }
        if action == .Key_Up { return "" }
        if free_slot == nil { return "too many held keys" }
        resolved, error := backend_resolve_key(&helper.backend, keys[0])
        if error != "" { return error }
        if error = backend_key_state(&helper.backend, resolved, true); error != "" { return error }
        free_slot^ = {keys[0], resolved}
    case:
        p, _ := dw.decode_pointer(request)
        if error := pointer_action(helper, p); error != "" { return error }
        if action == .Mouse_Down { conn.buttons += {p.button} }
        if action == .Mouse_Up { conn.buttons -= {p.button} }
    }
    return ""
}
