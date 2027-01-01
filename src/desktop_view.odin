package eco

import "base:runtime"
import "core:c"
import "core:dynlib"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"
import dw "desktop_wire"

View_Input :: struct {
    x, y, a, b: c.int,
    text: [dw.DESKTOP_CLIPBOARD_SET_MAX+1]byte,
}

Viewer :: struct {
    __handle: dynlib.Library,
    open: proc "c"(title, font: cstring) -> rawptr,
    control: proc "c"(viewer: rawptr, on: c.int),
    video: proc "c"() -> c.int,
    status: proc "c"(viewer: rawptr, failed: c.int, heading, detail: cstring),
    notice: proc "c"(viewer: rawptr, text: cstring),
    draw: proc "c"(viewer: rawptr, codec: c.int, frame: [^]byte, size: c.int) -> c.int,
    poll: proc "c"(viewer: rawptr, input: ^View_Input, wait: c.int) -> c.int,
    close: proc "c"(viewer: rawptr),
}
VIEW_CLOSED :: -1
VIEW_RETRY :: -2
VIEW_UNDECODABLE :: "this computer cannot decode the video"
VIEW_BETTER :: "there may be something better than JPEG"

// One window for as long as the person wants it, whatever happens to the session in it.
View :: struct {
    using api: Viewer,
    window: rawptr,
    host: string, // how the person calls the other computer
    request: [1+dw.VIDEO_SIZE]byte,
    better: bool, // JPEG came and nobody asked for it, so tiles or AV1 are worth one try
    view_only, shown: bool, // shown: a picture of this session was on screen
    event: View_Input,
    frame: [dw.VIDEO_MAX]byte,
    input: [dw.DESKTOP_REQUEST_MAX]byte,
    reason: [MESSAGE_MAX]byte,
}

view_input :: proc(event: ^View_Input, action: dw.Action, capture: dw.Capture, buffer: []byte) -> []byte {
    buffer[0], buffer[1] = dw.DESKTOP_VERSION, byte(action)
    #partial switch action {
    case .Release: return buffer[:2]
    case .Key_Down, .Key_Up:
        key, error := dw.parse_key_spec(string(cstring(&event.text[0])))
        if error != "" { return nil }
        buffer[2] = 1
        dw.encode_key(buffer[3:], key)
        return buffer[:3+dw.DESKTOP_KEY_SIZE]
    case .Clipboard_Set:
        text := string(cstring(&event.text[0]))
        if !dw.valid_clipboard_text(transmute([]byte)text) { return nil }
        return buffer[:2+copy(buffer[2:], text)]
    case .Move, .Mouse_Down, .Mouse_Up, .Scroll:
        p := dw.Pointer{action = action, monitor = capture.monitor, max_dim = capture.max_dim}
        if action == .Scroll {
            p.x2, p.y2 = clamp(int(event.a), -100, 100), clamp(int(event.b), -100, 100)
        } else {
            p.has_point, p.x, p.y = true, int(event.x), int(event.y)
            if action != .Move { p.button = dw.Button(event.a) }
        }
        return dw.encode_pointer(buffer, p)
    }
    return nil
}

// The font of Eco's windows.
ui_font :: proc() -> string {
    paths := []string{env("ECO_TRAY_FONT"), "/usr/share/fonts/inter/InterVariable.ttf",
        "/usr/share/fonts/Adwaita/AdwaitaSans-Regular.ttf",
        "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf", "/usr/share/fonts/TTF/DejaVuSans.ttf",
        "/usr/share/fonts/noto/NotoSans-Regular.ttf", "/usr/share/fonts/noto/NotoSans[wght].ttf", "/usr/share/fonts/google-noto/NotoSans-Regular.ttf",
        "/usr/share/fonts/TTF/Hack-Regular.ttf"}
    when ODIN_OS == .Darwin { paths = {paths[0], "/System/Library/Fonts/Helvetica.ttc"} }
    when ODIN_OS == .Windows { paths = {paths[0], fmt.tprintf("%s/Fonts/segoeui.ttf", env("WINDIR"))} }
    for path in paths { if path != "" && os.exists(path) { return path } }
    return ""
}

// What a person reads for the reason a session gave. shown: the screen was visible before.
view_reason :: proc(reason, host: string, shown: bool) -> (heading, detail: string) {
    has :: strings.contains
    name := host if host != "" else "that computer"
    say :: fmt.tprintf
    switch {
    case has(reason, RELAY_SCREEN):
        return say("No direct connection to %s", name), "The coordinator does not carry video.\nAnother network on either side may work."
    case has(reason, "no authenticated direct path"): return say("Cannot reach %s", name), "It may be off or offline, or not running this version of Eco, or it does not allow this computer."
    case has(reason, "no answer from the other computer"): return say("Lost the connection to %s", name), ""
    case has(reason, "ended the session") || shown && (has(reason, "access changed") || has(reason, "to watch the screen")): return say("%s ended the session", name), ""
    case has(reason, "does not allow this device") || has(reason, "to watch the screen"): return say("%s does not allow this computer", name), "Ask for access in Eco."
    case has(reason, "Eco is not open"): return say("Eco is not open on %s", name), ""
    case has(reason, "already streaming"): return say("Someone else is viewing %s", name), ""
    case has(reason, "opened the screen again"): return say("%s is open in another window", name), ""
    case has(reason, HELPER_ABSENT) || has(reason, "helper not configured"):
        return say("Screen sharing is not running on %s", name), "Open Eco there, or restart it."
    case has(reason, "helper disconnected"): return say("Screen sharing stopped on %s", name), ""
    case has(reason, "Screen Recording"):
        return say("%s blocks screen recording", name), "Allow Eco there in System Settings ›\nPrivacy & Security › Screen Recording."
    case has(reason, "no encoder for"): return say("%s cannot encode its screen", name), ""
    case has(reason, "locked or on the secure desktop"): return say("%s is locked", name), ""
    }
    return say("Cannot show the screen of %s", name), sentence(reason)
}

sentence :: proc(text: string) -> string {
    if text == "" { return "" }
    return fmt.tprintf("%s%s%s", strings.to_upper(text[:1], context.temp_allocator), text[1:], "" if strings.has_suffix(text, ".") else ".")
}

// Who has no H.264 or HEVC answers JPEG, which every viewer knows. Nexus OS is one, and it has tiles and AV1. Asking for them
// only then leaves the first request as it always was, for computers that do not know those codecs.
better_request :: proc(request: [1+dw.VIDEO_SIZE]byte, sized: bool) -> [1+dw.VIDEO_SIZE]byte {
    r := request
    if sized { r[5] = byte(dw.Codec.Av1) } else {
        // Without adapting, or a computer with an encoder of its own would send its whole screen in another codec.
        r[5], r[13] = byte(dw.Codec.Tiles), 0
        dw.put_u16(r[3:], 0)
    }
    return r
}

desktop_view :: proc(payload: []byte, view_only, sized: bool) -> int {
    exe, err := os.get_executable_path(context.temp_allocator)
    if err != nil { return view_exit("cannot locate the viewer") }
    path := fmt.tprintf("%s/eco-viewer.%s", filepath.dir(exe), dynlib.LIBRARY_FILE_EXTENSION)
    v := new(View)
    defer free(v)
    if n, ok := dynlib.initialize_symbols(&v.api, path, "eco_view_"); !ok || n != 8 {
        return view_exit(fmt.tprintf("cannot load %s: %s", path, dynlib.last_error()))
    }
    defer dynlib.unload_library(v.__handle)
    v.host, v.view_only = strings.clone(env("ECO_HOST")), view_only
    defer delete(v.host)
    copy(v.request[:], payload)
    v.better = v.request[5] == byte(dw.Codec.H264) || v.request[5] == byte(dw.Codec.Hevc)
    first := v.request // to go back to, if there was nothing better
    trying := false
    if v.video() == 0 { v.better &&= !sized } // AV1 needs FFmpeg too
    if v.video() == 0 && v.request[5] != byte(dw.Codec.Tiles) { v.request[5] = byte(dw.Codec.Mjpeg) }
    text :: proc(value: string) -> cstring { return strings.clone_to_cstring(value, context.temp_allocator) }
    v.window = v.open(text(v.host if v.host != "" else "Eco"), text(ui_font()))
    if v.window == nil { return view_exit("cannot open a window here") }
    defer v.close(v.window)
    for {
        free_all(context.temp_allocator)
        if !trying { v.status(v.window, 0, text(fmt.tprintf("Connecting to %s", v.host) if v.host != "" else "Connecting"), "") }
        v.shown = false
        reason := view_session(v)
        if eco_stopping() != 0 { return 130 }
        if reason == "" { return 0 }
        if reason == VIEW_BETTER {
            v.better, trying, first = false, true, v.request
            v.request = better_request(v.request, sized)
            continue
        }
        if trying && !v.shown {
            trying, v.request = false, first
            continue
        }
        trying = false
        if reason == VIEW_UNDECODABLE && v.request[5] != byte(dw.Codec.Mjpeg) {
            v.request[5] = byte(dw.Codec.Mjpeg)
            continue
        }
        _ = error_exit(reason)
        heading, detail := view_reason(reason, v.host, v.shown)
        v.status(v.window, 1, text(heading), text(detail))
        for kind: c.int = 0; kind != VIEW_RETRY; {
            if eco_stopping() != 0 { return 130 }
            kind = v.poll(v.window, &v.event, 100)
            if kind == VIEW_CLOSED { return 125 }
        }
    }
}

// Runs until the window closes, which gives no reason, or the session ends for one.
view_session :: proc(v: ^View) -> (reason: string) {
    fd := dial_local()
    if fd < 0 { return "the connection to that computer is not set up here" }
    defer close_fd(&fd)
    if !send_local(fd, .Desktop_Stream, v.request[:]) || eco_fd_setup(fd, 1) < 0 { return "the local connection ended" }
    video := new(Local_Call)
    defer free(video)
    video.fd = fd
    settings, _ := dw.decode_video(v.request[1:])
    size, used, codec := 0, 0, c.int(0)
    // Its own stream, once there is something to point at. When the owner takes control away the video goes on,
    // and this asks again now and then in case it comes back.
    control: c.int = -1
    defer close_fd(&control)
    ready := false
    v.control(v.window, 0)
    defer v.control(v.window, 0)
    asked: time.Tick
    for eco_stopping() == 0 {
        _, _ = runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
        for _ in 0..<128 {
            kind := v.poll(v.window, &v.event, 0)
            if kind == VIEW_CLOSED { return "" }
            if kind == 0 { break }
            if !ready { continue }
            body := view_input(&v.event, dw.Action(kind), settings.capture, v.input[:])
            if len(body) > 0 && !send_control(control, body) {
                close_fd(&control)
                ready = false
                v.control(v.window, 0)
            }
        }
        if !v.view_only && v.shown && control < 0 && (asked == {} || time.tick_since(asked) >= 2*time.Second) {
            asked, control = time.tick_now(), dial_local()
            if control >= 0 && !send_local(control, .Desktop_Control, []byte{dw.DESKTOP_VERSION, byte(dw.Action.Control)}) { close_fd(&control) }
        }
        fds := [2]c.int{fd, control}
        events := [2]c.int{POLL_READ, POLL_READ}
        if eco_poll(&fds[0], &events[0], 2 if control >= 0 else 1, 3 if v.shown else 15) <= 0 { continue }
        if control >= 0 && events[1] & (POLL_READ | POLL_CLOSED) != 0 {
            packet: [MESSAGE_MAX]byte
            msg := read_local(control, packet[:])
            switch {
            case len(msg) > 0 && Op(msg[0]) == .Ready: ready = true; v.control(v.window, 1)
            case len(msg) > 0 && Op(msg[0]) == .Info:
                text := sentence(string(msg[1:]))
                if strings.contains(text, "Accessibility") {
                    text = fmt.tprintf("%s blocks control.\nAllow Eco there in System Settings › Privacy & Security › Accessibility.", v.host if v.host != "" else "That computer")
                }
                v.notice(v.window, strings.clone_to_cstring(text, context.temp_allocator))
            case: close_fd(&control); ready = false; v.control(v.window, 0)
            }
        }
        for _ in 0..<128 {
            msg, ok := read_call_input(video)
            if !ok { return "the local connection ended" }
            if msg == nil { break }
            body := msg[1:]
            #partial switch Op(msg[0]) {
            case .Failure: return string(v.reason[:copy(v.reason[:], body)])
            case .Info:
                if size != 0 || len(body) != 5 { return "invalid video header" }
                size, codec = int(get_u32(body)), c.int(body[4])
                if size < 1 || size > len(v.frame) { return "invalid frame size" }
            case .Stdout:
                if len(body) == 0 || len(body) > size-used { return "invalid video payload" }
                used += copy(v.frame[used:], body)
                if used < size { break }
                drawn := v.draw(v.window, codec, raw_data(v.frame[:]), c.int(size))
                if drawn < 0 { return VIEW_UNDECODABLE }
                v.shown ||= drawn > 0
                size, used = 0, 0
                if v.better && v.shown && codec == c.int(dw.Codec.Mjpeg) { return VIEW_BETTER }
            case: return "unexpected video response"
            }
        }
    }
    return ""
}

send_control :: proc(fd: c.int, body: []byte) -> bool {
    left := body
    for len(left) >= MESSAGE_MAX {
        if !send_local(fd, .Arguments, left[:MESSAGE_MAX-1]) { return false }
        left = left[MESSAGE_MAX-1:]
    }
    return send_local(fd, .Input, left)
}

// Without a window to say it in. The tray starts the viewer with no console, where nobody reads stderr.
view_exit :: proc(message: string) -> int {
    when ODIN_OS == .Windows { message_box(fmt.tprintf("The viewer cannot open: %s.", message)) }
    return error_exit(message)
}
