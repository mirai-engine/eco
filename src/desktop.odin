package eco

import "core:c"
import "core:time"
import dw "desktop_wire"
import tp "transport"

DESKTOP_STREAM_MAX :: dw.DESKTOP_STREAM_MAX
DESKTOP_TIMEOUT :: 8*time.Second
HELPER_WAIT :: 10*time.Second // it starts when the owner first allows the screen
FIRST_TIMEOUT :: 20*time.Second // opening the capture and trying the encoders takes a while
SCREEN_AGAIN :: "this device opened the screen again"
HELPER_ABSENT :: "desktop helper not running"

#assert(int(Op.Desktop_Capture) == int(dw.Call.Capture) && int(Op.Desktop_Stream) == int(dw.Call.Stream) &&
        int(Op.Desktop_Input) == int(dw.Call.Input) && int(Op.Desktop_Query) == int(dw.Call.Query) &&
        int(Op.Desktop_Control) == int(dw.Call.Control))
#assert(dw.DESKTOP_CLIPBOARD_SET_MAX == COMMAND_SPEC_MAX)

Desktop_Phase :: enum { Waiting, Write_Request, Read_Header, Read_Response, Send_Frame, Connecting }
Desktop_Call :: struct {
    phase: Desktop_Phase,
    // Length-prefixed request and response, independent of the remote stream framing.
    request: []byte,
    capture: dw.Capture,
    response_header: [4]byte,
    response: []byte,
    // Largest OK payload, and where the image or query payload starts in the response.
    limit, start: int,
    info_sent: bool,
    response_len, offset: int,
    deadline, next_capture: time.Tick,
    interval: time.Duration,
    sent, shown: int, // frames
    video: dw.Video, // zero for plain JPEG
    codec: dw.Codec, // of the frame at hand
    socket: cstring,
    force, control: bool,
    arrived: bool, // a frame did
    needs: u8,
    fragments: [dynamic]byte,
    // A video call owns the server's single streaming slot until disposal.
    video_slot: ^^Stream,
}

get_u16 :: proc(data: []byte) -> u16 {
    return u16(data[0]) | u16(data[1]) << 8
}

put_u16 :: proc(data: []byte, value: u16) {
    data[0], data[1] = byte(value), byte(value >> 8)
}

desktop_op :: proc(op: Op) -> bool {
    return (op >= .Desktop_Capture && op <= .Desktop_Input) || op == .Desktop_Query || op == .Desktop_Control
}

full_pc :: proc(link: ^Link) -> bool {
    required :: CAP_ALL | SCREEN_ALL // a signed grant has no GPU of its own
    return !link.confined && link.rights & required == required
}

request_info :: proc(body: []byte) -> bool { return len(body) == 2 && body[1] == byte(dw.Action.Info) }

// What an operation takes. Reading the clipboard is control too.
desktop_needs :: proc(op: Op, body: []byte) -> u8 {
    #partial switch op {
    case .Desktop_Capture, .Desktop_Stream: return CAP_VIEW
    case .Desktop_Query: if request_info(body) { return CAP_VIEW }
    }
    return CAP_CONTROL
}

// Eco Control says every second that it can show who uses the screen.
MARKER_LIFE :: 3*time.Second
MARKER_GONE :: "Eco is not open on that computer"

// Asked before every use of the screen and while it lasts. Empty when it is allowed.
desktop_refusal :: proc(server: ^Server, link: ^Link, needs: u8) -> string {
    if server.access != .Run || link.confined || link.rights & CAP_VIEW == 0 {
        return "desktop requires Run mode and permission to watch the screen"
    }
    if link.rights & needs == 0 { return "mouse, keyboard and clipboard require permission to control the screen" }
    if !full_pc(link) && (server.marker == {} || time.tick_since(server.marker) >= MARKER_LIFE) { return MARKER_GONE }
    return "" if server.desktop_socket != nil else "desktop helper not configured"
}

allow_desktop :: proc(server: ^Server, stream: ^Stream, call: ^Server_Call, body: []byte = nil) -> bool {
    error := desktop_refusal(server, stream.link, desktop_needs(call.op, body))
    if error != "" { fail_call(stream, call, error) }
    return error == ""
}

// Whether the other end has a frame: it said so, or it received all that was sent.
frame_arrived :: proc(stream: ^Stream, desktop: ^Desktop_Call) -> bool {
    if desktop.shown > 0 || desktop.sent == 0 { return desktop.shown > 0 }
    return len(stream.pending) == 0 && stream.link.net != nil &&
           tp.stream_unacknowledged(&stream.link.net.endpoint, stream.id) == 0
}

// How long a single picture, click or key counts as somebody on the screen.
SCREEN_LINGER :: 3*time.Second

// A link with a live screen: "watch" or "control", once the helper has answered.
screen_session :: proc(link: ^Link) -> (kind: Screen) {
    if link.screen_at != {} && time.tick_since(link.screen_at) < SCREEN_LINGER && link.rights & CAP_VIEW != 0 {
        kind = link.screen_used if link.rights & CAP_CONTROL != 0 else .Watch
    }
    for stream in link.streams {
        call := cast(^Server_Call)stream.application if stream != nil else nil
        if call == nil || call.done || call.desktop == nil || call.desktop.response_len == 0 { continue }
        #partial switch call.op {
        case .Desktop_Stream: kind = max(kind, Screen.Watch)
        case .Desktop_Control: kind = .Control
        }
    }
    return
}

client_label :: proc(server: ^Server, key: [32]byte) -> string {
    entries, _ := trust_load(server.clients)
    for &entry in entries {
        if entry.key == key { return trust_label(&entry) }
    }
    return ""
}

open_desktop :: proc(server: ^Server, stream: ^Stream, call: ^Server_Call, body: []byte) {
    if !allow_desktop(server, stream, call, body) { return }
    if error := dw.validate(dw.Call(call.op), body); error != "" {
        fail_call(stream, call, error)
        return
    }
    video := call.op == .Desktop_Stream
    if old := server.desktop_stream; video && old != nil {
        if old.link.client_key != stream.link.client_key {
            fail_call(stream, call, "desktop is already streaming")
            return
        }
        // A device that comes again, also after losing its connection, takes its own place.
        previous := cast(^Server_Call)old.application
        screen_left(previous.desktop, old.link)
        previous.desktop.video_slot = nil
        fail_call(old, previous, SCREEN_AGAIN)
        // Its mouse and keyboard too. A lost connection would hold them until it times out.
        for link in server.links {
            if link == nil || link.client_key != stream.link.client_key { continue }
            for other in link.streams {
                control := cast(^Server_Call)other.application if other != nil else nil
                if control != nil && !control.done && control.op == .Desktop_Control { fail_call(other, control, SCREEN_AGAIN) }
            }
        }
    }
    if !video && call.op != .Desktop_Control && !(call.op == .Desktop_Query && request_info(body)) {
        stream.link.screen_used = .Control if desktop_needs(call.op, body) == CAP_CONTROL else .Watch
        stream.link.screen_at = time.tick_now()
    }
    desktop := new(Desktop_Call)
    desktop.phase, desktop.socket = .Connecting, server.desktop_socket
    desktop.deadline = time.tick_add(time.tick_now(), HELPER_WAIT)
    desktop.needs = desktop_needs(call.op, body)
    call.desktop = desktop
    request := body[1:] if video else body
    desktop.request = make([]byte, 4+len(request))
    put_u32(desktop.request, u32(len(request)))
    copy(desktop.request[4:], request)
    desktop.start = 1
    #partial switch call.op {
    case .Desktop_Control:
        desktop.control = true
        // The helper shows the owner's name for this device, never one that the device sends.
        label := client_label(server, stream.link.client_key)
        delete(desktop.request)
        desktop.request = make([]byte, 4+2+len(label))
        put_u32(desktop.request, u32(2+len(label)))
        desktop.request[4], desktop.request[5] = dw.DESKTOP_VERSION, byte(dw.Action.Control)
        copy(desktop.request[6:], label)
    case .Desktop_Capture, .Desktop_Stream:
        if video {
            desktop.codec, desktop.force = .Mjpeg, true
            if len(request) == dw.VIDEO_SIZE {
                desktop.video, _ = dw.decode_video(request)
                desktop.limit, desktop.start = dw.VIDEO_MAX, 3
                break
            }
        }
        desktop.limit = DESKTOP_STREAM_MAX if video else dw.DESKTOP_CAPTURE_MAX
        dw.put_u32(desktop.request[4+8:], u32(desktop.limit))
        desktop.capture, _ = dw.decode_capture(desktop.request[4:])
        desktop.start += dw.DESKTOP_META_SIZE
    case .Desktop_Query:
        desktop.limit = dw.DESKTOP_CLIPBOARD_GET_MAX
    }
    if video {
        server.desktop_stream = stream
        desktop.video_slot = &server.desktop_stream
        fps := time.Duration(body[0])
        desktop.interval = (time.Second + fps - 1) / fps
    }
}

connect_helper :: proc(stream: ^Stream, call: ^Server_Call) -> bool {
    desktop := call.desktop
    call.file = eco_try_connect_local(desktop.socket)
    if call.file < 0 {
        if time.tick_since(desktop.deadline) >= 0 { fail_call(stream, call, HELPER_ABSENT) }
        return false
    }
    begin_desktop_request(desktop)
    desktop.deadline = time.tick_add(time.tick_now(), FIRST_TIMEOUT)
    when ODIN_OS == .Linux {
        // The first request may need interactive approval from the Wayland portal.
        if env("WAYLAND_DISPLAY") != "" { desktop.deadline = time.tick_add(time.tick_now(),90*time.Second) }
    }
    return true
}

// A screen allowed once that was seen is not any more. end_screen_once does the rest.
screen_left :: proc(desktop: ^Desktop_Call, link: ^Link) {
    b := &link.binding
    if b.once != 0 && b.once & CAP_ALL == 0 && (desktop.arrived || b.left != {}) { b.left = time.tick_now() }
}

dispose_desktop :: proc(desktop: ^Desktop_Call) {
    if desktop.video_slot != nil {
        screen_left(desktop, desktop.video_slot^.link)
        desktop.video_slot^ = nil
    }
    delete(desktop.request)
    delete(desktop.fragments)
    delete(desktop.response)
    free(desktop)
}

begin_desktop_request :: proc(desktop: ^Desktop_Call) {
    now := time.tick_now()
    desktop.phase = .Write_Request
    desktop.offset = 0
    desktop.deadline = time.tick_add(now, DESKTOP_TIMEOUT)
    if desktop.video_slot != nil {
        if desktop.video != {} {
            desktop.request[4+12] = dw.VIDEO_FORCE*byte(desktop.force) | dw.VIDEO_ADAPT*byte(desktop.video.adapt)
            desktop.force = false
        }
        if desktop.next_capture == {} ||
           time.tick_since(desktop.next_capture) >= desktop.interval {
            desktop.next_capture = now
        }
        desktop.next_capture = time.tick_add(desktop.next_capture, desktop.interval)
    }
}

desktop_poll_mask :: proc(desktop: ^Desktop_Call) -> c.int {
    #partial switch desktop.phase {
    case .Write_Request: return POLL_WRITE
    case .Read_Header, .Read_Response: return POLL_READ
    }
    return 0
}

pump_desktop :: proc(stream: ^Stream, call: ^Server_Call) -> bool {
    desktop := call.desktop
    if desktop.phase == .Connecting { return connect_helper(stream, call) }
    if desktop.phase == .Waiting {
        if desktop.control || time.tick_since(desktop.next_capture) < 0 || !video_has_room(stream, desktop) { return false }
        begin_desktop_request(desktop)
    }
    if desktop.phase == .Send_Frame {
        if call.op != .Desktop_Query && !desktop.info_sent {
            size: [5]byte
            put_u32(size[:], u32(desktop.response_len-desktop.start))
            size[4] = byte(desktop.codec)
            reply(stream, .Info, size[:] if call.op == .Desktop_Stream else desktop.response[1:desktop.start])
            desktop.info_sent = true
            return true
        }
        payload := desktop.response[desktop.start:desktop.response_len]
        end := min(desktop.offset+MESSAGE_MAX-1, len(payload))
        if end > desktop.offset { reply(stream, .Stdout, payload[desktop.offset:end]) }
        desktop.offset = end
        if end < len(payload) { return true }
        if call.op == .Desktop_Stream { desktop.phase, desktop.sent = .Waiting, desktop.sent+1 }
        else { finish_call(stream, call, 0) }
        return true
    }
    if time.tick_since(desktop.deadline) >= 0 {
        fail_call(stream, call, "desktop helper timed out")
        return false
    }
    data: []byte
    #partial switch desktop.phase {
    case .Write_Request: data = desktop.request
    case .Read_Header: data = desktop.response_header[:]
    case .Read_Response: data = desktop.response[:desktop.response_len]
    }
    left := data[desktop.offset:]
    count := eco_write(call.file, raw_data(left), c.int(len(left))) if desktop.phase == .Write_Request else
             eco_read(call.file, raw_data(left), c.int(len(left)))
    if count == -2 { return false }
    if count <= 0 { fail_call(stream, call, "desktop helper disconnected"); return false }
    desktop.offset += int(count)
    if desktop.offset < len(data) { return true }
    desktop.offset = 0

    #partial switch desktop.phase {
    case .Write_Request:
        desktop.phase = .Read_Header
    case .Read_Header:
        size := int(get_u32(desktop.response_header[:]))
        if size == 0 || size > max(desktop.start+desktop.limit, 1+dw.DESKTOP_ERROR_MAX) {
            fail_call(stream, call, "invalid desktop response length")
            return false
        }
        desktop.response_len = size
        if size > len(desktop.response) {
            delete(desktop.response)
            // Video reuses this buffer even when later JPEGs vary in size.
            capacity := desktop.start+desktop.limit if call.op == .Desktop_Stream else size
            desktop.response = make([]byte, capacity)
        }
        desktop.phase = .Read_Response
    case .Read_Response:
        response := desktop.response[:desktop.response_len]
        if response[0] != 0 {
            if response[0] != 1 || len(response) <= 1 || len(response) > 1+dw.DESKTOP_ERROR_MAX {
                fail_call(stream, call, "desktop helper failed")
            } else if desktop.control && dw.Action(desktop.request[5]) != .Control {
                // One key or click that did not work ends nothing.
                reply(stream, .Info, response[1:])
                desktop.phase = .Waiting
                return true
            } else {
                fail_call(stream, call, string(response[1:]))
            }
            return false
        }
        error: string
        #partial switch call.op {
        case .Desktop_Control:
            if len(response) != 1 { error = "invalid desktop control acknowledgement" } else {
                if dw.Action(desktop.request[5]) == .Control { reply(stream, .Ready) }
                desktop.phase = .Waiting
                return true
            }
        case .Desktop_Stream:
            if desktop.video == {} {
                error = dw.check_capture(desktop.capture, response[1:])
            } else if len(response) == 1 && desktop.sent != 0 && desktop.request[4+12] & dw.VIDEO_FORCE == 0 {
                // Nothing changed.
                desktop.phase = .Waiting
                return true
            } else if !valid_video_response(desktop.video, response) {
                error = "invalid video helper reply"
            } else { desktop.codec = dw.Codec(response[1]) }
        case .Desktop_Input:
            if len(response) == 1 {
                finish_call(stream, call, 0)
                return false
            }
            error = "invalid desktop helper reply"
        case .Desktop_Query:
            if len(response)-1 > desktop.limit { error = "desktop helper reply is too large" }
            if dw.Action(desktop.request[5]) == .Info {
                if _, ok := dw.parse_info(response[1:]); !ok { error = "invalid desktop info from helper" }
            }
        case:
            error = dw.check_capture(desktop.capture, response[1:])
        }
        if error != "" {
            fail_call(stream, call, error)
            return false
        }
        desktop.phase = .Send_Frame
        desktop.info_sent = false
    }
    return true
}

// One outstanding helper request per controller. The stream provides bounded backpressure.
receive_control :: proc(stream: ^Stream, call: ^Server_Call, op: Op, body: []byte) {
    d := call.desktop
    if (op != .Input && op != .Arguments) || len(body) == 0 ||
       len(d.fragments)+len(body) > dw.DESKTOP_REQUEST_MAX {
        fail_call(stream, call, "invalid desktop control message")
        return
    }
    append(&d.fragments, ..body)
    if op == .Arguments { return }
    if error := dw.validate_control(d.fragments[:]); error != "" {
        fail_call(stream, call, error)
        return
    }
    n := 4+len(d.fragments)
    if len(d.request) != n { delete(d.request); d.request = make([]byte, n) }
    put_u32(d.request, u32(n-4))
    copy(d.request[4:], d.fragments[:])
    clear(&d.fragments)
    begin_desktop_request(d)
}
