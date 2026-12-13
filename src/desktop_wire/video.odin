package desktop_wire

Codec :: enum u8 { Mjpeg = 1, H264, Hevc }
VIDEO_MAX :: 4*1024*1024
VIDEO_SIZE :: 14
VIDEO_FPS_MAX :: 60
VIDEO_KEY :: 1

Video :: struct {
    codec: Codec,
    fps, bitrate: int,
    capture: Capture,
    force: bool,
}

// The fps prefix remains outside the helper request for legacy JPEG streams.
decode_video :: proc(b: []byte) -> (v: Video, error: string) {
    if len(b) != VIDEO_SIZE || b[0] != DESKTOP_VERSION || Action(b[1]) != .Video ||
       b[4] < byte(Codec.Mjpeg) || b[4] > byte(Codec.Hevc) || b[5] < 1 || b[5] > VIDEO_FPS_MAX ||
       b[6] > DESKTOP_MONITORS_MAX || b[7] > 1 || get_u16(b[2:]) > DESKTOP_DIM_MAX ||
       get_u32(b[8:]) < 100 || get_u32(b[8:]) > 200_000 || b[12] > 1 || b[13] < 1 || b[13] > 100 {
        return {}, "invalid video parameters"
    }
    v = {codec = Codec(b[4]), fps = int(b[5]), bitrate = int(get_u32(b[8:])), force = b[12] != 0,
         capture = {max_dim = int(get_u16(b[2:])), monitor = int(b[6]), cursor = b[7] != 0,
                    format = .Jpeg, quality = int(b[13]), max_bytes = VIDEO_MAX}}
    return
}

stream_codec :: proc(body: []byte) -> Codec {
    if len(body) == 1+VIDEO_SIZE { return Codec(body[5]) }
    return .Mjpeg
}

validate_control :: proc(body: []byte) -> string {
    if len(body) < 2 || body[0] != DESKTOP_VERSION { return VERSION_MISMATCH }
    #partial switch Action(body[1]) {
    case .Move, .Mouse_Down, .Mouse_Up, .Scroll, .Clipboard_Set:
        return validate_request(body)
    case .Key_Down, .Key_Up:
        if n, error := decode_keys(body, nil); error == "" && n == 1 && body[3] == 0 { return "" }
    case .Release:
        if len(body) == 2 { return "" }
    }
    return "invalid desktop control event"
}
