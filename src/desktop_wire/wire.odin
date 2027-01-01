// Desktop protocol v2 shared by eco and the Linux/Windows helper: requests, replies, the
// image/pixel/input coordinate math and the `eco desktop` command line. No OS calls.
package desktop_wire

import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

// desktop_ipc.h mirrors every DESKTOP_* constant as a literal; desktop_test.py checks parity.
DESKTOP_VERSION :: 2
DESKTOP_DEFAULT_DIM :: 1280
DESKTOP_DIM_MAX :: 16384
DESKTOP_DEFAULT_QUALITY :: 70
DESKTOP_DEFAULT_FPS :: 4
DESKTOP_FPS_MAX :: 10
DESKTOP_CAPTURE_MAX :: 16*1024*1024
DESKTOP_STREAM_MAX :: 256*1024
DESKTOP_TYPE_MAX :: 4096
DESKTOP_CLIPBOARD_SET_MAX :: 131072
DESKTOP_CLIPBOARD_GET_MAX :: 1024*1024
DESKTOP_KEYS_MAX :: 16
DESKTOP_SCROLL_MAX :: 100
DESKTOP_MONITORS_MAX :: 16
DESKTOP_NAME_MAX :: 63
DESKTOP_ERROR_MAX :: 512
DESKTOP_CAPTURE_SIZE :: 12
DESKTOP_POINTER_SIZE :: 24
DESKTOP_KEY_SIZE :: 6
DESKTOP_META_SIZE :: 28
DESKTOP_INFO_HEADER :: 12
DESKTOP_MONITOR_HEADER :: 19
DESKTOP_LABEL_MAX :: 64
DESKTOP_REQUEST_MAX :: 2+131072
DESKTOP_RESPONSE_MAX :: 1+28+16*1024*1024
DESKTOP_DRAG_STEPS :: 12

VERSION_MISMATCH :: "desktop request version mismatch; update eco and eco-desktop"
HELPER_MISMATCH :: "eco-desktop speaks v2; rebuild it with this eco"
LAYOUT_CHANGED :: "desktop layout changed; capture again"

// Remote operations; eco's Op enum asserts the same numbers.
Call :: enum u8 { Capture = 24, Stream = 25, Input = 26, Query = 30, Control = 31 }

Action :: enum u8 {
    Capture = 1, Info, Move, Mouse_Down, Mouse_Up, Click, Drag, Scroll, Type, Key,
    Clipboard_Get, Clipboard_Set, Video, Control, Key_Down, Key_Up, Release,
}
Format :: enum u8 { Jpeg = 1, Png = 2 }
Backend :: enum u8 { Macos = 1, X11, Windows, Portal }
Button :: enum u8 { Left, Right, Middle }

MOD_SHIFT :: 1
MOD_CTRL :: 2
MOD_ALT :: 4
MOD_META :: 8
MODS_ALL :: 15
CAPTURE_CURSOR :: 1
POINTER_HAS_POINT :: 1
MONITOR_PRIMARY :: 1

Capture :: struct {
    max_dim: int,
    format: Format,
    quality, monitor: int,
    cursor: bool,
    max_bytes: int,
}

Pointer :: struct {
    action: Action,
    layout: u32,
    monitor: int,
    has_point: bool,
    max_dim, x, y: int,
    // Drag end point, or the scroll notches (+dx right, +dy down).
    x2, y2: int,
    button: Button,
    count: int,
    mods: u8,
}

Key :: struct {
    mods, named: u8,
    char: rune,
}

Meta :: struct {
    layout: u32,
    monitor: int,
    format: Format,
    max_dim, pixel_width, pixel_height, image_width, image_height: int,
    x, y, width, height: int,
}

Monitor :: struct {
    id: int,
    primary: bool,
    pixel_width, pixel_height: int,
    x, y, width, height: int,
    name: string,
}

Info :: struct {
    layout: u32,
    backend: Backend,
    pointer_monitor, pointer_x, pointer_y: int,
    monitors: [DESKTOP_MONITORS_MAX]Monitor,
    count: int,
}

get_u16 :: proc(data: []byte) -> u16 { return u16(data[0]) | u16(data[1]) << 8 }
get_u32 :: proc(data: []byte) -> u32 { return u32(get_u16(data)) | u32(get_u16(data[2:])) << 16 }
put_u16 :: proc(data: []byte, value: u16) { data[0], data[1] = byte(value), byte(value >> 8) }
put_u32 :: proc(data: []byte, value: u32) {
    put_u16(data, u16(value))
    put_u16(data[2:], u16(value >> 16))
}

// Integer math shared with the Swift helper: fit never upscales, so image -> pixel -> image
// is exact.
fit :: proc(pixel_width, pixel_height, max_dim: int) -> (width, height: int) {
    longest := max(pixel_width, pixel_height)
    if max_dim == 0 || longest <= max_dim { return pixel_width, pixel_height }
    width = max(1, (pixel_width*max_dim + longest/2)/longest)
    height = max(1, (pixel_height*max_dim + longest/2)/longest)
    return
}

image_to_pixel :: proc(value, image, pixel: int) -> int { return ((2*value+1)*pixel)/(2*image) }
pixel_to_image :: proc(value, pixel, image: int) -> int { return ((2*value+1)*image)/(2*pixel) }
// Center of a pixel in an integer input space spanning `extent` units from `origin`.
pixel_to_input :: proc(value, pixel, origin, extent: int) -> int {
    return origin + ((2*value+1)*extent)/(2*pixel)
}
// Inverse used for the pointer: the pixel that contains an input-space position.
input_to_pixel :: proc(value, origin, extent, pixel: int) -> int {
    return clamp(((value-origin)*pixel)/extent, 0, pixel-1)
}

// FNV-1a over each monitor's id, primary, pixels and bounds. Zero is reserved for "unchecked".
layout_serial :: proc(monitors: []Monitor) -> u32 {
    hash: u32 = 2166136261
    record: [18]byte
    for monitor in monitors {
        record[0] = byte(monitor.id)
        record[1] = 1 if monitor.primary else 0
        put_u16(record[2:], u16(monitor.pixel_width))
        put_u16(record[4:], u16(monitor.pixel_height))
        put_u32(record[6:], u32(i32(monitor.x)))
        put_u32(record[10:], u32(i32(monitor.y)))
        put_u16(record[14:], u16(monitor.width))
        put_u16(record[16:], u16(monitor.height))
        for b in record {
            hash ~= u32(b)
            hash *= 16777619
        }
    }
    return hash if hash != 0 else 1
}

// Monitor 0 is the primary display; ids are 1..count.
find_monitor :: proc(info: ^Info, id: int) -> (^Monitor, string) {
    if id < 0 || id > info.count { return nil, "no such desktop monitor; see desktop info" }
    if id > 0 { return &info.monitors[id-1], "" }
    for &monitor in info.monitors[:info.count] {
        if monitor.primary { return &monitor, "" }
    }
    return &info.monitors[0], ""
}

// Maps an image-space point to the monitor's pixel grid; errors outside the image.
point_to_pixel :: proc(monitor: ^Monitor, max_dim, x, y: int) -> (px, py: int, error: string) {
    width, height := fit(monitor.pixel_width, monitor.pixel_height, max_dim)
    if x < 0 || y < 0 || x >= width || y >= height {
        return 0, 0, fmt.tprintf("point %d,%d is outside the %dx%d image", x, y, width, height)
    }
    return image_to_pixel(x, width, monitor.pixel_width), image_to_pixel(y, height, monitor.pixel_height), ""
}

encode_capture :: proc(out: []byte, capture: Capture) -> []byte {
    out[0], out[1] = DESKTOP_VERSION, byte(Action.Capture)
    put_u16(out[2:], u16(capture.max_dim))
    out[4], out[5], out[6] = byte(capture.format), byte(capture.quality), byte(capture.monitor)
    out[7] = CAPTURE_CURSOR if capture.cursor else 0
    put_u32(out[8:], u32(capture.max_bytes))
    return out[:DESKTOP_CAPTURE_SIZE]
}

decode_capture :: proc(data: []byte) -> (capture: Capture, error: string) {
    if len(data) != DESKTOP_CAPTURE_SIZE { return {}, "invalid desktop capture request" }
    capture = {
        max_dim = int(get_u16(data[2:])), format = Format(data[4]), quality = int(data[5]),
        monitor = int(data[6]), cursor = data[7]&CAPTURE_CURSOR != 0, max_bytes = int(get_u32(data[8:])),
    }
    switch {
    case capture.max_dim > DESKTOP_DIM_MAX: error = "invalid desktop --max-dim"
    case capture.format != .Jpeg && capture.format != .Png: error = "invalid desktop image format"
    case capture.quality < 1 || capture.quality > 100: error = "invalid desktop --quality"
    case capture.monitor > DESKTOP_MONITORS_MAX: error = "invalid desktop --monitor"
    case data[7] &~ CAPTURE_CURSOR != 0: error = "invalid desktop capture flags"
    case capture.max_bytes > DESKTOP_CAPTURE_MAX: error = "invalid desktop capture size"
    }
    return
}

encode_pointer :: proc(out: []byte, pointer: Pointer) -> []byte {
    for &b in out[:DESKTOP_POINTER_SIZE] { b = 0 }
    out[0], out[1] = DESKTOP_VERSION, byte(pointer.action)
    put_u32(out[2:], pointer.layout)
    out[6] = byte(pointer.monitor)
    out[7] = POINTER_HAS_POINT if pointer.has_point else 0
    put_u16(out[8:], u16(pointer.max_dim))
    put_u16(out[10:], u16(pointer.x))
    put_u16(out[12:], u16(pointer.y))
    put_u16(out[14:], u16(i16(pointer.x2)) if pointer.action == .Scroll else u16(pointer.x2))
    put_u16(out[16:], u16(i16(pointer.y2)) if pointer.action == .Scroll else u16(pointer.y2))
    out[18], out[19], out[20] = byte(pointer.button), byte(pointer.count), pointer.mods
    return out[:DESKTOP_POINTER_SIZE]
}

decode_pointer :: proc(data: []byte) -> (pointer: Pointer, error: string) {
    if len(data) != DESKTOP_POINTER_SIZE { return {}, "invalid desktop pointer request" }
    action := Action(data[1])
    scroll := action == .Scroll
    pointer = {
        action = action, layout = get_u32(data[2:]), monitor = int(data[6]),
        has_point = data[7]&POINTER_HAS_POINT != 0, max_dim = int(get_u16(data[8:])),
        x = int(get_u16(data[10:])), y = int(get_u16(data[12:])),
        x2 = int(i16(get_u16(data[14:]))) if scroll else int(get_u16(data[14:])),
        y2 = int(i16(get_u16(data[16:]))) if scroll else int(get_u16(data[16:])),
        button = Button(data[18]), count = int(data[19]), mods = data[20],
    }
    click := action == .Click
    drag := action == .Drag
    switch {
    case data[21] != 0 || data[22] != 0 || data[23] != 0 || data[7] &~ POINTER_HAS_POINT != 0:
        error = "invalid desktop pointer reserved bytes"
    case pointer.monitor > DESKTOP_MONITORS_MAX: error = "invalid desktop --monitor"
    case pointer.max_dim > DESKTOP_DIM_MAX: error = "invalid desktop --max-dim"
    case (action == .Move || drag) && !pointer.has_point: error = "desktop move and drag need a point"
    case !pointer.has_point && (pointer.x != 0 || pointer.y != 0): error = "invalid desktop point"
    case pointer.button > .Middle: error = "invalid desktop mouse button"
    case (action == .Move || scroll) && pointer.button != .Left: error = "invalid desktop mouse button"
    case click && (pointer.count < 1 || pointer.count > 3): error = "desktop click --count must be 1, 2 or 3"
    case !click && pointer.count != 0: error = "invalid desktop click count"
    case pointer.mods > MODS_ALL: error = "invalid desktop modifiers"
    case pointer.mods != 0 && !click && !drag && !scroll: error = "invalid desktop modifiers"
    case scroll && (abs(pointer.x2) > DESKTOP_SCROLL_MAX || abs(pointer.y2) > DESKTOP_SCROLL_MAX):
        error = "desktop scroll is limited to 100 notches per axis"
    case scroll && pointer.x2 == 0 && pointer.y2 == 0: error = "desktop scroll needs a nonzero DX or DY"
    case !scroll && !drag && (pointer.x2 != 0 || pointer.y2 != 0): error = "invalid desktop pointer request"
    }
    return
}

encode_key :: proc(out: []byte, key: Key) {
    out[0], out[1] = key.mods, key.named
    put_u32(out[2:], u32(key.char))
}

valid_key_char :: proc(char: rune) -> bool {
    return char > 0x1f && (char < 0x7f || char > 0x9f) && char <= utf8.MAX_RUNE &&
           (char < 0xd800 || char > 0xdfff)
}

decode_keys :: proc(data: []byte, keys: []Key) -> (count: int, error: string) {
    if len(data) < 3 { return 0, "invalid desktop key request" }
    count = int(data[2])
    if count < 1 || count > DESKTOP_KEYS_MAX || len(data) != 3+count*DESKTOP_KEY_SIZE {
        return 0, "invalid desktop key request"
    }
    for i in 0..<count {
        entry := data[3+i*DESKTOP_KEY_SIZE:]
        key := Key{mods = entry[0], named = entry[1], char = rune(get_u32(entry[2:]))}
        if key.mods > MODS_ALL || (key.named == 0) == (key.char == 0) || int(key.named) > NAMED_KEY_MAX ||
           (key.char != 0 && !valid_key_char(key.char)) {
            return 0, "invalid desktop key"
        }
        if i < len(keys) { keys[i] = key }
    }
    return
}

// Text for `type`: tab, newline and carriage return are the only control characters.
valid_type_text :: proc(text: []byte) -> bool {
    if len(text) == 0 || len(text) > DESKTOP_TYPE_MAX || !utf8.valid_string(string(text)) { return false }
    for char in string(text) {
        if char != '\t' && char != '\n' && char != '\r' && !valid_key_char(char) { return false }
    }
    return true
}

valid_clipboard_text :: proc(text: []byte) -> bool {
    return len(text) <= DESKTOP_CLIPBOARD_SET_MAX && utf8.valid_string(string(text)) &&
           strings.index_byte(string(text), 0) < 0
}

// A helper request: the two-byte prefix, then the fields of its action. Capture needs max_bytes.
validate_request :: proc(data: []byte) -> string {
    if len(data) < 2 || data[0] != DESKTOP_VERSION { return VERSION_MISMATCH }
    #partial switch action := Action(data[1]); action {
    case .Capture:
        capture, error := decode_capture(data)
        if error == "" && capture.max_bytes == 0 { error = "invalid desktop capture size" }
        return error
    case .Info, .Clipboard_Get:
        return "" if len(data) == 2 else "invalid desktop request"
    case .Move ..= .Scroll:
        _, error := decode_pointer(data)
        return error
    case .Type:
        return "" if valid_type_text(data[2:]) else
               "desktop type needs 1..4096 bytes of UTF-8 without control characters other than tab and newline"
    case .Key:
        _, error := decode_keys(data, nil)
        return error
    case .Clipboard_Set:
        return "" if valid_clipboard_text(data[2:]) else
               "desktop clipboard text must be UTF-8 without NUL, at most 131072 bytes"
    }
    return "unknown desktop action"
}

// A client body for one desktop call, checked by the server before it reaches the helper.
validate :: proc(call: Call, body: []byte) -> string {
    switch call {
    case .Capture:
        if len(body) < 2 || body[0] != DESKTOP_VERSION { return VERSION_MISMATCH }
        if Action(body[1]) != .Capture { return "invalid desktop capture request" }
        capture, error := decode_capture(body)
        if error == "" && capture.max_bytes != 0 { error = "invalid desktop capture size" }
        return error
    case .Control:
        if len(body) == 2 && body[0] == DESKTOP_VERSION && Action(body[1]) == .Control { return "" }
        return "invalid desktop control handshake"
    case .Stream:
        if len(body) == 1+VIDEO_SIZE {
            v, error := decode_video(body[1:])
            if error != "" || v.fps != int(body[0]) || v.force { return "invalid desktop video request" }
            return ""
        }
        if len(body) < 3 || body[1] != DESKTOP_VERSION { return VERSION_MISMATCH }
        if body[0] < 1 || body[0] > DESKTOP_FPS_MAX { return "invalid desktop frame rate" }
        if error := validate(.Capture, body[1:]); error != "" { return error }
        return "" if Format(body[5]) == .Jpeg else "desktop stream sends JPEG"
    case .Input, .Query:
        if len(body) < 2 || body[0] != DESKTOP_VERSION { return VERSION_MISMATCH }
        action := Action(body[1])
        query := action == .Info || action == .Clipboard_Get
        if action == .Capture || (call == .Query) != query { return "invalid desktop request" }
        return validate_request(body)
    }
    return "invalid desktop request"
}

// The server opens control at the helper with the owner's name for the device, in printable ASCII.
control_label :: proc(request: []byte) -> (label: string, ok: bool) {
    if len(request) < 2 || len(request) > 2+DESKTOP_LABEL_MAX || request[0] != DESKTOP_VERSION ||
       Action(request[1]) != .Control {
        return
    }
    for b in request[2:] { if b < 0x20 || b > 0x7e { return } }
    return string(request[2:]), true
}

encode_meta :: proc(out: []byte, meta: Meta) -> []byte {
    put_u32(out, meta.layout)
    out[4], out[5] = byte(meta.monitor), byte(meta.format)
    put_u16(out[6:], u16(meta.max_dim))
    put_u16(out[8:], u16(meta.pixel_width))
    put_u16(out[10:], u16(meta.pixel_height))
    put_u16(out[12:], u16(meta.image_width))
    put_u16(out[14:], u16(meta.image_height))
    put_u32(out[16:], u32(i32(meta.x)))
    put_u32(out[20:], u32(i32(meta.y)))
    put_u16(out[24:], u16(meta.width))
    put_u16(out[26:], u16(meta.height))
    return out[:DESKTOP_META_SIZE]
}

parse_meta :: proc(data: []byte) -> (meta: Meta, ok: bool) {
    if len(data) != DESKTOP_META_SIZE { return }
    meta = {
        layout = get_u32(data), monitor = int(data[4]), format = Format(data[5]), max_dim = int(get_u16(data[6:])),
        pixel_width = int(get_u16(data[8:])), pixel_height = int(get_u16(data[10:])),
        image_width = int(get_u16(data[12:])), image_height = int(get_u16(data[14:])),
        x = int(i32(get_u32(data[16:]))), y = int(i32(get_u32(data[20:]))),
        width = int(get_u16(data[24:])), height = int(get_u16(data[26:])),
    }
    width, height := fit(meta.pixel_width, meta.pixel_height, meta.max_dim)
    ok = meta.monitor >= 1 && meta.monitor <= DESKTOP_MONITORS_MAX && (meta.format == .Jpeg || meta.format == .Png) &&
         meta.max_dim <= DESKTOP_DIM_MAX && meta.pixel_width >= 1 && meta.pixel_height >= 1 &&
         meta.pixel_width <= DESKTOP_DIM_MAX && meta.pixel_height <= DESKTOP_DIM_MAX &&
         meta.image_width == width && meta.image_height == height && meta.width >= 1 && meta.height >= 1
    return
}

PNG_SIGNATURE :: [8]byte{0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n'}

// The OK payload of a capture: meta for the request that was sent, then an image of its format.
check_capture :: proc(request: Capture, payload: []byte) -> string {
    if len(payload) < DESKTOP_META_SIZE { return "invalid desktop capture metadata" }
    meta, ok := parse_meta(payload[:DESKTOP_META_SIZE])
    if !ok || meta.format != request.format || meta.max_dim != request.max_dim ||
       (request.monitor != 0 && meta.monitor != request.monitor) {
        return "invalid desktop capture metadata"
    }
    image := payload[DESKTOP_META_SIZE:]
    if len(image) > request.max_bytes { return "desktop image exceeds the requested size" }
    signature := PNG_SIGNATURE
    if meta.format == .Png {
        if len(image) < 8 || string(image[:8]) != string(signature[:]) { return "invalid PNG from desktop helper" }
    } else if len(image) < 4 || image[0] != 0xff || image[1] != 0xd8 ||
              image[len(image)-2] != 0xff || image[len(image)-1] != 0xd9 {
        return "invalid JPEG from desktop helper"
    }
    return ""
}

encode_info :: proc(out: ^[dynamic]byte, info: ^Info) {
    header: [DESKTOP_INFO_HEADER]byte
    put_u32(header[:], info.layout)
    header[4], header[5], header[6] = byte(info.backend), byte(info.count), byte(info.pointer_monitor)
    put_u16(header[8:], u16(info.pointer_x))
    put_u16(header[10:], u16(info.pointer_y))
    append(out, ..header[:])
    for monitor in info.monitors[:info.count] {
        record: [DESKTOP_MONITOR_HEADER]byte
        record[0], record[1] = byte(monitor.id), MONITOR_PRIMARY if monitor.primary else 0
        put_u16(record[2:], u16(monitor.pixel_width))
        put_u16(record[4:], u16(monitor.pixel_height))
        put_u32(record[6:], u32(i32(monitor.x)))
        put_u32(record[10:], u32(i32(monitor.y)))
        put_u16(record[14:], u16(monitor.width))
        put_u16(record[16:], u16(monitor.height))
        name := truncate_name(monitor.name)
        record[18] = byte(len(name))
        append(out, ..record[:])
        append(out, name)
    }
}

// A name cut to DESKTOP_NAME_MAX bytes on a UTF-8 boundary.
truncate_name :: proc(name: string) -> string {
    if len(name) <= DESKTOP_NAME_MAX { return name }
    end := DESKTOP_NAME_MAX
    for end > 0 && name[end] & 0xc0 == 0x80 { end -= 1 }
    return name[:end]
}

// Names point into data.
parse_info :: proc(data: []byte) -> (info: Info, ok: bool) {
    if len(data) < DESKTOP_INFO_HEADER || data[7] != 0 { return }
    info = {
        layout = get_u32(data), backend = Backend(data[4]), count = int(data[5]),
        pointer_monitor = int(data[6]), pointer_x = int(get_u16(data[8:])), pointer_y = int(get_u16(data[10:])),
    }
    if info.backend < .Macos || info.backend > .Portal || info.count < 1 || info.count > DESKTOP_MONITORS_MAX ||
       info.pointer_monitor > info.count {
        return info, false
    }
    offset := DESKTOP_INFO_HEADER
    primaries := 0
    for i in 0..<info.count {
        if len(data)-offset < DESKTOP_MONITOR_HEADER { return info, false }
        record := data[offset:]
        name_len := int(record[18])
        if name_len > DESKTOP_NAME_MAX || len(data)-offset < DESKTOP_MONITOR_HEADER+name_len ||
           record[0] != byte(i+1) || record[1] &~ MONITOR_PRIMARY != 0 {
            return info, false
        }
        monitor := Monitor{
            id = i+1, primary = record[1] != 0,
            pixel_width = int(get_u16(record[2:])), pixel_height = int(get_u16(record[4:])),
            x = int(i32(get_u32(record[6:]))), y = int(i32(get_u32(record[10:]))),
            width = int(get_u16(record[14:])), height = int(get_u16(record[16:])),
            name = string(record[DESKTOP_MONITOR_HEADER:][:name_len]),
        }
        if monitor.pixel_width < 1 || monitor.pixel_height < 1 || monitor.pixel_width > DESKTOP_DIM_MAX ||
           monitor.pixel_height > DESKTOP_DIM_MAX || monitor.width < 1 || monitor.height < 1 ||
           !utf8.valid_string(monitor.name) {
            return info, false
        }
        if monitor.primary { primaries += 1 }
        info.monitors[i] = monitor
        offset += DESKTOP_MONITOR_HEADER+name_len
    }
    if offset != len(data) || primaries > 1 { return info, false }
    if info.pointer_monitor > 0 {
        pointer := &info.monitors[info.pointer_monitor-1]
        if info.pointer_x >= pointer.pixel_width || info.pointer_y >= pointer.pixel_height { return info, false }
    }
    return info, info.layout == layout_serial(info.monitors[:info.count])
}

BACKEND_NAMES := [Backend]string{.Macos = "macos", .X11 = "x11", .Windows = "windows", .Portal = "portal"}

write_json_string :: proc(b: ^strings.Builder, text: string) {
    strings.write_byte(b, '"')
    for char in text {
        switch char {
        case '"': strings.write_string(b, `\"`)
        case '\\': strings.write_string(b, `\\`)
        case 0..<0x20: fmt.sbprintf(b, `\u%04x`, int(char))
        case: strings.write_rune(b, char)
        }
    }
    strings.write_byte(b, '"')
}

format_info :: proc(info: ^Info, max_dim: int, allocator := context.allocator) -> string {
    b := strings.builder_make(allocator)
    pointer_x, pointer_y := 0, 0
    if info.pointer_monitor > 0 {
        monitor := info.monitors[info.pointer_monitor-1]
        width, height := fit(monitor.pixel_width, monitor.pixel_height, max_dim)
        pointer_x = pixel_to_image(info.pointer_x, monitor.pixel_width, width)
        pointer_y = pixel_to_image(info.pointer_y, monitor.pixel_height, height)
    }
    fmt.sbprintf(&b, `{{"version":%d,"backend":"%s","layout":%d,"max_dim":%d,`, DESKTOP_VERSION,
                 BACKEND_NAMES[info.backend], info.layout, max_dim)
    fmt.sbprintf(&b, `"pointer":{{"monitor":%d,"x":%d,"y":%d}},"monitors":[`, info.pointer_monitor, pointer_x, pointer_y)
    for monitor, i in info.monitors[:info.count] {
        if i > 0 { strings.write_byte(&b, ',') }
        width, height := fit(monitor.pixel_width, monitor.pixel_height, max_dim)
        fmt.sbprintf(&b, `{{"id":%d,"name":`, monitor.id)
        write_json_string(&b, monitor.name)
        // Two decimals are enough for every Windows and macOS scale factor.
        scale := 100*monitor.pixel_width/monitor.width
        fmt.sbprintf(&b, `,"primary":%v,"pixels":{{"width":%d,"height":%d}},` +
                     `"bounds":{{"x":%d,"y":%d,"width":%d,"height":%d}},"scale":%d.%02d,` +
                     `"image":{{"width":%d,"height":%d}}}}`,
                     monitor.primary, monitor.pixel_width, monitor.pixel_height, monitor.x, monitor.y,
                     monitor.width, monitor.height, scale/100, scale%100, width, height)
    }
    strings.write_string(&b, "]}")
    return strings.to_string(b)
}

format_meta :: proc(meta: Meta, allocator := context.allocator) -> string {
    return fmt.aprintf(`{{"layout":%d,"monitor":%d,"format":"%s","image":{{"width":%d,"height":%d}},` +
                       `"pixels":{{"width":%d,"height":%d}},"bounds":{{"x":%d,"y":%d,"width":%d,"height":%d}}}}`,
                       meta.layout, meta.monitor, "png" if meta.format == .Png else "jpeg",
                       meta.image_width, meta.image_height, meta.pixel_width, meta.pixel_height,
                       meta.x, meta.y, meta.width, meta.height, allocator = allocator)
}

// One `eco desktop` command line. Payload is allocated; clipboard set without TEXT reads stdin.
Request :: struct {
    call: Call,
    payload: []byte,
    meta, stdin: bool,
    max_dim: int,
    sized: bool, // of a video: --max-dim other than 0, or --bitrate
}

Flag :: enum { Monitor, Max_Dim, Format, Quality, No_Cursor, Meta, Count, Double, Triple, Mods, Layout, Fps, Codec, Bitrate }
Flags :: bit_set[Flag]
FLAG_NAMES := [Flag]string{
    .Fps = "--fps", .Codec = "--codec", .Bitrate = "--bitrate",
    .Monitor = "--monitor", .Max_Dim = "--max-dim", .Format = "--format", .Quality = "--quality",
    .No_Cursor = "--no-cursor", .Meta = "--meta", .Count = "--count", .Double = "--double",
    .Triple = "--triple", .Mods = "--mods", .Layout = "--layout",
}
VALUE_FLAGS :: Flags{.Monitor, .Max_Dim, .Format, .Quality, .Count, .Mods, .Layout, .Fps, .Codec, .Bitrate}
POINTER_FLAGS :: Flags{.Monitor, .Max_Dim, .Layout}

is_number :: proc(text: string) -> bool {
    digits := text[1:] if len(text) > 0 && text[0] == '-' else text
    if len(digits) == 0 { return false }
    for c in transmute([]byte)digits { if c < '0' || c > '9' { return false } }
    return true
}

parse_number :: proc(text, name: string, low, high: int) -> (int, string) {
    value, ok := strconv.parse_int(text, 10)
    if !is_number(text) || !ok || value < low || value > high {
        return 0, fmt.tprintf("%s must be an integer from %d to %d", name, low, high)
    }
    return value, ""
}

parse_button :: proc(text: string) -> (Button, bool) {
    switch text {
    case "left": return .Left, true
    case "right": return .Right, true
    case "middle": return .Middle, true
    }
    return .Left, false
}

parse_cli :: proc(args: []string, allocator := context.allocator) -> (request: Request, error: string) {
    if len(args) == 0 { return {}, "desktop needs a command; see eco help" }
    verb := args[0]
    allowed: Flags
    switch verb {
    case "info": allowed = {.Max_Dim}
    case "capture": allowed = {.Monitor, .Max_Dim, .Format, .Quality, .No_Cursor, .Meta}
    case "stream", "view", "control": allowed = {.Monitor, .Max_Dim, .Quality, .No_Cursor, .Fps, .Codec, .Bitrate}
    case "move", "mouse-down", "mouse-up": allowed = POINTER_FLAGS
    case "click": allowed = POINTER_FLAGS + {.Count, .Double, .Triple, .Mods}
    case "drag", "scroll": allowed = POINTER_FLAGS + {.Mods}
    case "type", "key", "clipboard":
    case: return {}, fmt.tprintf("unknown desktop command '%s'", verb)
    }

    positional := make([dynamic]string, context.temp_allocator)
    seen: Flags
    values: [Flag]string
    flags_done := false
    for i := 1; i < len(args); i += 1 {
        arg := args[i]
        if flags_done || !strings.has_prefix(arg, "--") || is_number(arg) {
            append(&positional, arg)
            continue
        }
        if arg == "--" { flags_done = true; continue }
        flag: Flag
        found := false
        for name, f in FLAG_NAMES {
            if name == arg { flag, found = f, true }
        }
        if !found { return {}, fmt.tprintf("unknown flag %s", arg) }
        if flag not_in allowed { return {}, fmt.tprintf("%s does not apply to desktop %s", arg, verb) }
        if flag in seen { return {}, fmt.tprintf("%s is repeated", arg) }
        seen += {flag}
        if flag in VALUE_FLAGS {
            if i+1 >= len(args) { return {}, fmt.tprintf("%s needs a value", arg) }
            i += 1
            values[flag] = args[i]
        }
    }

    monitor, max_dim, quality, count := 0, DESKTOP_DEFAULT_DIM, DESKTOP_DEFAULT_QUALITY, 1
    format := Format.Jpeg
    layout: u32
    mods: u8
    if .Monitor in seen {
        monitor, error = parse_number(values[.Monitor], "--monitor", 0, DESKTOP_MONITORS_MAX)
        if error != "" { return }
    }
    if .Max_Dim in seen {
        max_dim, error = parse_number(values[.Max_Dim], "--max-dim", 0, DESKTOP_DIM_MAX)
        if error != "" { return }
    }
    if .Quality in seen {
        quality, error = parse_number(values[.Quality], "--quality", 1, 100)
        if error != "" { return }
    }
    if .Format in seen {
        switch values[.Format] {
        case "jpeg", "jpg": format = .Jpeg
        case "png": format = .Png
        case: return {}, "--format must be jpeg or png"
        }
    }
    if card(seen & {.Count, .Double, .Triple}) > 1 { return {}, "use one of --count, --double and --triple" }
    if .Count in seen {
        count, error = parse_number(values[.Count], "--count", 1, 3)
        if error != "" { return }
    }
    if .Double in seen { count = 2 }
    if .Triple in seen { count = 3 }
    if .Layout in seen {
        value: int
        value, error = parse_number(values[.Layout], "--layout", 0, int(max(u32)))
        if error != "" { return }
        layout = u32(value)
    }
    if .Mods in seen {
        mods, error = parse_mods(values[.Mods])
        if error != "" { return }
    }

    out := make([dynamic]byte, allocator)
    defer if error != "" { delete(out) }
    capture := Capture{max_dim = max_dim, format = format, quality = quality, monitor = monitor, cursor = .No_Cursor not_in seen}
    pointer := Pointer{layout = layout, monitor = monitor, max_dim = max_dim, mods = mods}
    buffer: [DESKTOP_POINTER_SIZE]byte
    switch verb {
    case "info":
        if len(positional) != 0 { error = "usage: desktop info [--max-dim N]"; return }
        append(&out, DESKTOP_VERSION, byte(Action.Info))
        request = {call = .Query, max_dim = max_dim}
    case "capture":
        if len(positional) != 0 { error = "desktop capture takes no positional arguments"; return }
        append(&out, ..encode_capture(buffer[:], capture))
        request = {call = .Capture, meta = .Meta in seen}
    case "stream", "view", "control":
        if verb != "stream" || card(seen & {.Fps, .Codec, .Bitrate}) > 0 {
            if len(positional) != 0 { return {}, "use --fps with video options" }
            fps, bitrate := 60, 12000
            codec := Codec.H264
            if .Codec in seen {
                switch values[.Codec] {
                case "h264":
                case "hevc", "h265": codec = .Hevc
                case "mjpeg": codec = .Mjpeg
                case "av1": codec = .Av1
                case "tiles": codec = .Tiles
                case: return {}, "--codec must be h264, hevc, av1, tiles or mjpeg"
                }
            }
            if codec == .Tiles {
                if seen & {.Max_Dim, .Bitrate} != {} { return {}, "tiles are the whole screen without loss; they take no --max-dim or --bitrate" }
                capture.max_dim = 0
            }
            if .Fps in seen {
                fps, error = parse_number(values[.Fps], "--fps", 1, VIDEO_FPS_MAX)
                if error != "" { return }
            }
            if .Bitrate in seen {
                if codec == .Mjpeg { return {}, "MJPEG uses --quality" }
                bitrate, error = parse_number(values[.Bitrate], "--bitrate", 100, 200_000)
                if error != "" { return }
            }
            if .Quality in seen && codec != .Mjpeg { return {}, "only MJPEG uses --quality" }
            b := buffer[:VIDEO_SIZE]
            encode_capture(b, capture)
            b[1], b[4], b[5] = byte(Action.Video), byte(codec), byte(fps)
            // A viewer shows what it gets. A pipe holds the codec it was started for.
            b[12], b[13] = 0 if verb == "stream" else VIDEO_ADAPT, byte(quality)
            put_u32(b[8:], u32(bitrate))
            append(&out, byte(fps))
            append(&out, ..b)
            request = {call = .Stream, sized = .Bitrate in seen || .Max_Dim in seen && max_dim != 0}
            break
        }
        fps := DESKTOP_DEFAULT_FPS
        if len(positional) > 1 { error = "usage: desktop stream [FPS]"; return }
        if len(positional) == 1 {
            fps, error = parse_number(positional[0], "FPS", 1, DESKTOP_FPS_MAX)
            if error != "" { return }
        }
        append(&out, byte(fps))
        append(&out, ..encode_capture(buffer[:], capture))
        request = {call = .Stream}
    case "move", "click", "mouse-down", "mouse-up", "drag", "scroll":
        numbers := 0
        for numbers < len(positional) && is_number(positional[numbers]) { numbers += 1 }
        rest := positional[numbers:]
        has_button := verb != "move" && verb != "scroll"
        if len(rest) > (1 if has_button else 0) {
            error = fmt.tprintf("unexpected argument '%s' for desktop %s", rest[0], verb)
            return
        }
        if len(rest) == 1 {
            ok: bool
            pointer.button, ok = parse_button(rest[0])
            if !ok { error = "the button must be left, right or middle"; return }
        }
        points: [4]int
        expected: []int
        switch verb {
        case "move", "click": expected = {2}
        case "mouse-down", "mouse-up": expected = {0, 2}
        case "drag": expected = {4}
        case "scroll": expected = {2, 4}
        }
        valid := false
        for n in expected { if n == numbers { valid = true } }
        if !valid { error = fmt.tprintf("wrong number of coordinates for desktop %s", verb); return }
        point_count := numbers-2 if verb == "scroll" else numbers
        for i in 0..<point_count {
            points[i], error = parse_number(positional[i], "coordinates", 0, int(max(u16)))
            if error != "" { return }
        }
        pointer.has_point = point_count > 0
        pointer.x, pointer.y = points[0], points[1]
        switch verb {
        case "move": pointer.action = .Move
        case "click": pointer.action, pointer.count = .Click, count
        case "mouse-down": pointer.action = .Mouse_Down
        case "mouse-up": pointer.action = .Mouse_Up
        case "drag": pointer.action, pointer.x2, pointer.y2 = .Drag, points[2], points[3]
        case "scroll":
            pointer.action = .Scroll
            for i in 0..<2 {
                points[2+i], error = parse_number(positional[point_count+i], "scroll notches",
                                                  -DESKTOP_SCROLL_MAX, DESKTOP_SCROLL_MAX)
                if error != "" { return }
            }
            pointer.x2, pointer.y2 = points[2], points[3]
            if pointer.x2 == 0 && pointer.y2 == 0 { error = "desktop scroll needs a nonzero DX or DY"; return }
        }
        append(&out, ..encode_pointer(buffer[:], pointer))
        request = {call = .Input}
    case "type":
        if len(positional) != 1 || !valid_type_text(transmute([]byte)positional[0]) {
            error = "desktop type needs one TEXT of 1..4096 bytes of UTF-8 without control characters other than tab and newline"
            return
        }
        append(&out, DESKTOP_VERSION, byte(Action.Type))
        append(&out, positional[0])
        request = {call = .Input}
    case "key":
        if len(positional) == 0 || len(positional) > DESKTOP_KEYS_MAX {
            error = "desktop key needs 1..16 key specs"
            return
        }
        append(&out, DESKTOP_VERSION, byte(Action.Key), byte(len(positional)))
        for spec in positional {
            key: Key
            key, error = parse_key_spec(spec)
            if error != "" { return }
            entry: [DESKTOP_KEY_SIZE]byte
            encode_key(entry[:], key)
            append(&out, ..entry[:])
        }
        request = {call = .Input}
    case "clipboard":
        if len(positional) == 1 && positional[0] == "get" {
            append(&out, DESKTOP_VERSION, byte(Action.Clipboard_Get))
            request = {call = .Query}
        } else if (len(positional) == 1 || len(positional) == 2) && positional[0] == "set" {
            append(&out, DESKTOP_VERSION, byte(Action.Clipboard_Set))
            if len(positional) == 2 {
                if !valid_clipboard_text(transmute([]byte)positional[1]) {
                    error = "desktop clipboard text must be UTF-8 without NUL, at most 131072 bytes"
                    return
                }
                append(&out, positional[1])
            }
            request = {call = .Input, stdin = len(positional) == 1}
        } else {
            error = "usage: desktop clipboard get | clipboard set [TEXT]"
            return
        }
    }
    request.payload = out[:]
    return
}
