package main

import "core:c"
import "core:hash/xxhash"
import "core:time"
import dw "../desktop_wire"

when ODIN_OS == .Windows {
    foreign import desktop "../../.eco-deps/eco_desktop.lib"
} else {
    foreign import desktop "../../.eco-deps/libeco_desktop.a"
}

@(default_calling_convention="c")
foreign desktop {
    eco_encoder_close :: proc(encoder: rawptr) ---
    eco_encode_video :: proc(encoder: ^rawptr, rgb: [^]byte, sw, sh, w, h, codec, adapt, fps, kbps, force: c.int,
                             out: [^]byte, capacity: c.int) -> c.int ---
}

Video_Frame :: struct {
    pixels: u128,
    width, height: int,
    settings: dw.Video,
}

Video_History :: struct {
    previous: Video_Frame,
    last_key: time.Tick,
    repeated: bool,
}

video_plan :: proc(history: Video_History, v: dw.Video, rgb: []byte, width, height: int,
                   now: time.Tick) -> (frame: Video_Frame, force, skip: bool) {
    // A frame-count GOP alone cannot bound recovery time when the desktop is still.
    force = v.force || history.last_key == {} ||
            time.tick_diff(history.last_key, now) >= 2*time.Second
    frame = {xxhash.XXH3_128(rgb), width, height, v}
    frame.settings.force = false
    skip = !force && history.repeated && frame == history.previous
    return
}

video_request :: proc(helper: ^Helper, conn: ^Connection, request: []byte, out: ^[dynamic]byte) -> string {
    v, error := dw.decode_video(request)
    if error != "" || conn.control { return "invalid video request" }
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
    now := time.tick_now()
    frame, force, skip := video_plan(conn.video, v, helper.rgb[:], sw, sh, now)
    if skip {
        respond(out, true)
        return ""
    }
    jpeg := v.codec == .Mjpeg || conn.jpeg
    key := true
    if !jpeg {
        resize(&helper.encoded, dw.VIDEO_MAX+2)
        size := eco_encode_video(&conn.encoder, raw_data(helper.rgb), c.int(sw), c.int(sh), c.int(w), c.int(h),
                                 c.int(v.codec), c.int(v.adapt), c.int(v.fps), c.int(v.bitrate), c.int(force),
                                 raw_data(helper.encoded), c.int(len(helper.encoded)))
        if size > 2 {
            key = helper.encoded[1] == dw.VIDEO_KEY
            respond(out, true, helper.encoded[:size])
        } else if v.adapt {
            conn.jpeg, jpeg = true, true
        } else {
            conn.video = {}
            return "no encoder for this codec and size; try --codec mjpeg"
        }
    }
    if jpeg {
        image, failure := encode_image(helper, helper.rgb[:], sw, sh, w, h, v.capture)
        if failure != "" { return failure }
        respond(out, true, []byte{byte(dw.Codec.Mjpeg), dw.VIDEO_KEY}, image)
    }
    if key { conn.video.last_key = now }
    // One trailing delta lets a receiver detect loss of the last change before idle.
    conn.video.repeated = (jpeg || !key) && frame == conn.video.previous
    conn.video.previous = frame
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
    if conn.control {
        // A click that waits for the owner's button must not land once the session is over.
        eco_pointer_cancel(&helper.pointer)
        release_control(helper, conn)
    }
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
        commit_pointer(helper)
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
        if key_refused(helper) != "" { return "" }
        if free_slot == nil { return "too many held keys" }
        resolved, error := backend_resolve_key(&helper.backend, keys[0])
        if error != "" { return error }
        if error = backend_key_state(&helper.backend, resolved, true); error != "" { return error }
        free_slot^ = {keys[0], resolved}
    case:
        p, _ := dw.decode_pointer(request)
        // Before the action, which can fail with the button already down.
        if action == .Mouse_Down { conn.buttons += {p.button} }
        if error := pointer_action(helper, p, true); error != "" { return error }
        if action == .Mouse_Up { conn.buttons -= {p.button} }
    }
    return ""
}
