package eco

import "core:c"
import "core:dynlib"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import dw "desktop_wire"

View_Input :: struct {
    x, y, a, b: c.int,
    text: [dw.DESKTOP_CLIPBOARD_SET_MAX+1]byte,
}

Viewer :: struct {
    __handle: dynlib.Library,
    open_mode: proc "c"(codec, view_only: c.int) -> rawptr,
    draw: proc "c"(viewer: rawptr, frame: [^]byte, size: c.int) -> c.int,
    poll: proc "c"(viewer: rawptr, input: ^View_Input) -> c.int,
    close: proc "c"(viewer: rawptr),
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

desktop_view :: proc(fd: c.int, payload: []byte, view_only: bool) -> int {
    exe, err := os.get_executable_path(context.temp_allocator)
    if err != nil { return error_exit("cannot locate viewer") }
    path := fmt.tprintf("%s/eco-viewer.%s", filepath.dir(exe), dynlib.LIBRARY_FILE_EXTENSION)
    api: Viewer
    if n, ok := dynlib.initialize_symbols(&api, path, "eco_view_"); !ok || n != 4 {
        return error_exit("cannot load eco-viewer; build it with ./src/build.sh viewer", dynlib.last_error())
    }
    defer dynlib.unload_library(api.__handle)
    v, error := dw.decode_video(payload[1:])
    if error != "" { return error_exit(error) }
    viewer := api.open_mode(c.int(v.codec), c.int(view_only))
    if viewer == nil { return error_exit("cannot start SDL or the video decoder") }
    defer api.close(viewer)
    control := c.int(-1)
    defer close_fd(&control)
    if !view_only {
        control = dial_local()
        if control < 0 || !send_local(control, .Desktop_Control, []byte{dw.DESKTOP_VERSION, byte(dw.Action.Control)}) {
            return error_exit("cannot connect controller")
        }
    }
    if !send_local(fd, .Desktop_Stream, payload) { return error_exit("cannot open desktop session") }
    if eco_fd_setup(fd, 1) < 0 { return error_exit("cannot configure viewer") }
    local := Local_Call{fd = fd}
    frame := make([]byte, dw.VIDEO_MAX)
    defer delete(frame)
    event := new(View_Input)
    defer free(event)
    buf := make([]byte, dw.DESKTOP_REQUEST_MAX)
    defer delete(buf)
    size, used := 0, 0
    for eco_stopping() == 0 {
        for _ in 0..<128 {
            kind := api.poll(viewer, event)
            if kind < 0 { return 0 }
            if kind == 0 { break }
            if view_only { continue }
            body := view_input(event, dw.Action(kind), v.capture, buf)
            if len(body) == 0 { continue }
            for len(body) >= MESSAGE_MAX {
                if !send_local(control, .Arguments, body[:MESSAGE_MAX-1]) { return error_exit("control lost") }
                body = body[MESSAGE_MAX-1:]
            }
            if !send_local(control, .Input, body) { return error_exit("control lost") }
        }
        fds := [2]c.int{fd, control}
        events := [2]c.int{POLL_READ, POLL_READ}
        if eco_poll(&fds[0], &events[0], 1 if view_only else 2, 3) <= 0 { continue }
        if !view_only && events[1] & (POLL_READ | POLL_CLOSED) != 0 {
            packet: [MESSAGE_MAX]byte
            msg := read_local(control, packet[:])
            if len(msg) == 0 { return error_exit("controller disconnected") }
            if Op(msg[0]) == .Failure { return error_exit(string(msg[1:])) }
            if Op(msg[0]) != .Ready { return error_exit("unexpected controller reply") }
        }
        for _ in 0..<128 {
            msg, ok := read_call_input(&local)
            if !ok { return error_exit("video disconnected") }
            if msg == nil { break }
            body := msg[1:]
            #partial switch Op(msg[0]) {
            case .Failure: return error_exit(string(body))
            case .Info:
                if size != 0 || len(body) != 4 { return error_exit("invalid video header") }
                size = int(get_u32(body))
                if size < 1 || size > len(frame) { return error_exit("invalid frame size") }
            case .Stdout:
                if len(body) == 0 || len(body) > size-used { return error_exit("invalid video payload") }
                used += copy(frame[used:], body)
                if used == size {
                    if api.draw(viewer, raw_data(frame), c.int(size)) == 0 {
                        return error_exit("cannot decode or display desktop frame")
                    }
                    size, used = 0, 0
                }
            case: return error_exit("unexpected video response")
            }
        }
    }
    return 130
}
