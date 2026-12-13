package eco

import "core:c"
import "core:net"
import "core:time"
import dw "desktop_wire"

DESKTOP_STREAM_MAX :: dw.DESKTOP_STREAM_MAX
DESKTOP_TIMEOUT :: 8*time.Second
RELAY_FPS_MAX :: 30

#assert(int(Op.Desktop_Capture) == int(dw.Call.Capture) && int(Op.Desktop_Stream) == int(dw.Call.Stream) &&
        int(Op.Desktop_Input) == int(dw.Call.Input) && int(Op.Desktop_Query) == int(dw.Call.Query) &&
        int(Op.Desktop_Control) == int(dw.Call.Control))
#assert(dw.DESKTOP_CLIPBOARD_SET_MAX == COMMAND_SPEC_MAX)

Desktop_Phase :: enum { Waiting, Write_Request, Read_Header, Read_Response, Send_Frame }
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
    relay: net.Endpoint,
    requested_fps, requested_kbps: int,
    frame_id, timestamp: u32,
    codec: dw.Codec,
    flags: byte,
    force, control: bool,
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
    required :: CAP_ALL | CAP_VIEW
    return !link.confined && link.rights & required == required
}

allow_desktop :: proc(server: ^Server, stream: ^Stream, call: ^Server_Call, body: []byte = nil) -> bool {
    link := stream.link
    if server.access != .Run || link.confined || link.rights & CAP_VIEW == 0 {
        fail_call(stream, call, "desktop requires Run mode and View only or Full PC access")
        return false
    }
    viewing := call.op == .Desktop_Capture || call.op == .Desktop_Stream ||
               call.op == .Desktop_Query && len(body) == 2 && body[1] == byte(dw.Action.Info)
    if !viewing && !full_pc(link) {
        fail_call(stream, call, "desktop control and clipboard require Full PC access")
        return false
    }
    if server.desktop_socket == nil {
        fail_call(stream, call, "desktop helper not configured")
        return false
    }
    return true
}

open_desktop :: proc(server: ^Server, stream: ^Stream, call: ^Server_Call, body: []byte) {
    if !allow_desktop(server, stream, call, body) { return }
    if error := dw.validate(dw.Call(call.op), body); error != "" {
        fail_call(stream, call, error)
        return
    }
    video := call.op == .Desktop_Stream
    if video && server.desktop_stream != nil {
        fail_call(stream, call, "desktop is already streaming")
        return
    }
    call.file = eco_try_connect_local(server.desktop_socket)
    if call.file < 0 { fail_call(stream, call, "cannot connect to desktop helper"); return }

    desktop := new(Desktop_Call)
    call.desktop = desktop
    request := body[1:] if video else body
    desktop.request = make([]byte, 4+len(request))
    put_u32(desktop.request, u32(len(request)))
    copy(desktop.request[4:], request)
    desktop.start = 1
    #partial switch call.op {
    case .Desktop_Control:
        desktop.control = true
    case .Desktop_Capture, .Desktop_Stream:
        if video {
            desktop.codec = dw.stream_codec(body)
            desktop.force = true
            if len(request) == dw.VIDEO_SIZE {
                desktop.limit = dw.VIDEO_MAX
                if desktop.codec != .Mjpeg {
                    desktop.start += 2
                    break
                }
                v, _ := dw.decode_video(request)
                dw.encode_capture(desktop.request[4:], v.capture)
                desktop.request = desktop.request[:4+dw.DESKTOP_CAPTURE_SIZE]
                put_u32(desktop.request, dw.DESKTOP_CAPTURE_SIZE)
            }
        }
        desktop.limit = dw.DESKTOP_CAPTURE_MAX if call.op == .Desktop_Capture else max(desktop.limit, DESKTOP_STREAM_MAX)
        dw.put_u32(desktop.request[4+8:], u32(desktop.limit))
        desktop.capture, _ = dw.decode_capture(desktop.request[4:])
        desktop.start += dw.DESKTOP_META_SIZE
    case .Desktop_Query:
        desktop.limit = dw.DESKTOP_CLIPBOARD_GET_MAX
    }
    if video {
        server.desktop_stream = stream
        desktop.video_slot = &server.desktop_stream
        desktop.requested_fps = int(body[0])
        desktop.relay = server.relay
        if desktop.codec != .Mjpeg { desktop.requested_kbps = int(dw.get_u32(request[8:])) }
        update_video_rate(desktop)
    }
    if call.op == .Desktop_Capture || call.op == .Desktop_Query { stream.bulk = true }
    begin_desktop_request(desktop)
    when ODIN_OS == .Linux {
        // The first request may need interactive approval from the Wayland portal.
        if env("WAYLAND_DISPLAY") != "" { desktop.deadline = time.tick_add(time.tick_now(),90*time.Second) }
    }
}

dispose_desktop :: proc(desktop: ^Desktop_Call) {
    if desktop.video_slot != nil {
        if stream := desktop.video_slot^; stream != nil && stream.link.binding.once & CAP_VIEW != 0 {
            _ = send_record(stream.link,.Close,[]byte{0},stream.link.remote)
            stream.link.closing = true
        }
        desktop.video_slot^ = nil
    }
    delete(desktop.request)
    delete(desktop.fragments)
    delete(desktop.response)
    free(desktop)
}

// Only adjust the helper request between frames. A stream can migrate without reopening.
update_video_rate :: proc(d: ^Desktop_Call) {
    link := d.video_slot^^.link
    fps := d.requested_fps
    if d.relay.port != 0 && same_endpoint(link.remote, d.relay) {
        fps = min(fps, RELAY_FPS_MAX)
    }
    interval := (time.Second + time.Duration(fps-1)) / time.Duration(fps)
    if interval == d.interval { return }
    if d.next_capture != {} {
        d.next_capture = time.tick_add(d.next_capture, interval-d.interval)
    }
    d.interval = interval
    if d.codec != .Mjpeg {
        // Preserve bits per frame while respecting the encoder's minimum rate.
        kbps := max(100, d.requested_kbps * fps / d.requested_fps)
        d.request[4+5] = byte(fps)
        dw.put_u32(d.request[4+8:], u32(kbps))
        d.force = true
    }
}

begin_desktop_request :: proc(desktop: ^Desktop_Call) {
    now := time.tick_now()
    desktop.phase = .Write_Request
    desktop.offset = 0
    desktop.deadline = time.tick_add(now, DESKTOP_TIMEOUT)
    if desktop.video_slot != nil {
        if desktop.codec != .Mjpeg {
            desktop.request[4+12] = byte(desktop.force)
            desktop.force = false
        }
        desktop.timestamp = tick_ms()
        relayed := desktop.relay.port != 0 &&
                   same_endpoint(desktop.video_slot^^.link.remote, desktop.relay)
        if relayed || desktop.next_capture == {} ||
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
    if desktop.phase == .Waiting {
        if desktop.video_slot != nil { update_video_rate(desktop) }
        if desktop.control || time.tick_since(desktop.next_capture) < 0 { return false }
        begin_desktop_request(desktop)
    }
    if desktop.phase == .Send_Frame {
        if call.op == .Desktop_Stream { return false }
        if call.op == .Desktop_Capture && !desktop.info_sent {
            reply(stream, .Info, desktop.response[1:desktop.start])
            desktop.info_sent = true
            return true
        }
        payload := desktop.response[desktop.start:desktop.response_len]
        end := min(desktop.offset+MESSAGE_MAX-1, len(payload))
        if end > desktop.offset { reply(stream, .Stdout, payload[desktop.offset:end]) }
        desktop.offset = end
        if end == len(payload) { finish_call(stream, call, 0) }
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
            if desktop.codec == .Mjpeg {
                error = dw.check_capture(desktop.capture, response[1:])
                desktop.flags = dw.VIDEO_KEY
            } else if len(response) == 1 && desktop.frame_id != 0 && desktop.request[4+12] == 0 {
                // An idle acknowledgement consumes neither a frame ID nor a new capture interval.
                desktop.phase = .Waiting
                return true
            } else if !valid_video_response(desktop.codec, response) {
                error = "invalid video helper reply"
            } else {
                desktop.flags = response[2]
            }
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
        desktop.frame_id += 1
        desktop.deadline = time.tick_add(time.tick_now(), VIDEO_FRAME_LIFETIME)
    }
    return true
}

// One outstanding helper request per controller. KCP provides bounded backpressure.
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
