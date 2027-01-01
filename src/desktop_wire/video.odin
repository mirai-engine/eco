package desktop_wire

// What a frame holds: a JPEG, an Annex B access unit, a temporal unit of AV1 in the low-overhead format, or Tiles.
Codec :: enum u8 { Mjpeg = 1, H264, Hevc, Av1, Tiles }
VIDEO_MAX :: 4*1024*1024
VIDEO_SIZE :: 14
VIDEO_FPS_MAX :: 60
VIDEO_KEY :: 1
// Flags of a video request: send a keyframe, and send another codec when this one cannot be encoded.
VIDEO_FORCE :: 1
VIDEO_ADAPT :: 2

Video :: struct {
    codec: Codec,
    fps, bitrate: int,
    capture: Capture,
    force, adapt: bool,
}

// The fps prefix remains outside the helper request for plain JPEG streams.
decode_video :: proc(b: []byte) -> (v: Video, error: string) {
    if len(b) != VIDEO_SIZE || b[0] != DESKTOP_VERSION || Action(b[1]) != .Video ||
       b[4] < byte(Codec.Mjpeg) || b[4] > byte(max(Codec)) || b[5] < 1 || b[5] > VIDEO_FPS_MAX ||
       b[6] > DESKTOP_MONITORS_MAX || b[7] > 1 || get_u16(b[2:]) > DESKTOP_DIM_MAX ||
       get_u32(b[8:]) < 100 || get_u32(b[8:]) > 200_000 || b[12] > VIDEO_FORCE|VIDEO_ADAPT || b[13] < 1 || b[13] > 100 ||
       Codec(b[4]) == .Tiles && get_u16(b[2:]) != 0 {
        return {}, "invalid video parameters"
    }
    v = {codec = Codec(b[4]), fps = int(b[5]), bitrate = int(get_u32(b[8:])), force = b[12] & VIDEO_FORCE != 0, adapt = b[12] & VIDEO_ADAPT != 0,
         capture = {max_dim = int(get_u16(b[2:])), monitor = int(b[6]), cursor = b[7] != 0,
                    format = .Jpeg, quality = int(b[13]), max_bytes = VIDEO_MAX}}
    return
}

// Tiles is the screen in squares of 64 by 64 pixels, without loss and never scaled, and a frame brings the ones that
// changed. The owner's pointer is apart, for the viewer to draw. Little endian:
//
//   0  u8   TILES_KEY: nothing of the picture before this frame counts. TILES_POINTER: the pointer is on the screen
//   1  u8   its shape, a Tile_Pointer
//   2  u16  width and u16 height of the screen
//   6  u16  x and u16 y of the pointer. Shape and place are zero without one
//   10 u16  how many tiles follow, from left to right and from top to bottom, and maybe none
//
// and each tile is u8 column, u8 row, u16 size and that many bytes of QOI chunks, without the header and the end
// marker of a file. They always fill the tile, which is smaller at the right and bottom edges. The pixels are opaque,
// so there is no QOI_OP_RGBA. What does not fit in VIDEO_MAX goes in the next frame.
TILE :: 64
TILES_HEADER :: 12
TILES_KEY :: VIDEO_KEY
TILES_POINTER :: 2
Tile_Pointer :: enum u8 { Arrow, Horizontal, Vertical, Falling, Rising }

// Everything but the chunks, which only who decodes them can check.
valid_tiles :: proc(b: []byte) -> bool {
    if len(b) < TILES_HEADER || b[0] > TILES_KEY|TILES_POINTER { return false }
    width, height, x, y := int(get_u16(b[2:])), int(get_u16(b[4:])), int(get_u16(b[6:])), int(get_u16(b[8:]))
    if width < 1 || height < 1 || width > DESKTOP_DIM_MAX || height > DESKTOP_DIM_MAX { return false }
    if b[0] & TILES_POINTER == 0 { if b[1] != 0 || x != 0 || y != 0 { return false } }
    else if b[1] > byte(max(Tile_Pointer)) || x >= width || y >= height { return false }
    left, last := b[TILES_HEADER:], -1
    for _ in 0..<get_u16(b[10:]) {
        if len(left) < 4 { return false }
        column, row, size := int(left[0]), int(left[1]), int(get_u16(left[2:]))
        place := row<<8 | column
        if place <= last || column*TILE >= width || row*TILE >= height || size == 0 || size > len(left)-4 { return false }
        left, last = left[4+size:], place
    }
    return len(left) == 0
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
