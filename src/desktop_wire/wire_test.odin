package desktop_wire

import "core:fmt"
import "core:strings"
import "core:testing"

@(test)
key_specs :: proc(t: ^testing.T) {
    cases := []struct{spec: string, key: Key}{
        {"Ctrl+Shift+t", {mods = MOD_CTRL|MOD_SHIFT, char = 't'}},
        {"Alt+Tab", {mods = MOD_ALT, named = u8(Named_Key.Tab)}},
        {"Meta+v", {mods = MOD_META, char = 'v'}},
        {"cmd+V", {mods = MOD_META, char = 'v'}},
        {"Return", {named = u8(Named_Key.Return)}},
        {"enter", {named = u8(Named_Key.Return)}},
        {"Escape", {named = u8(Named_Key.Escape)}},
        {"KP_Enter", {named = u8(Named_Key.KP_Enter)}},
        {"kp_7", {named = u8(Named_Key.KP_7)}},
        {"F1", {named = u8(Named_Key.F1)}},
        {"F24", {named = u8(Named_Key.F24)}},
        {"Page_Down", {named = u8(Named_Key.Page_Down)}},
        {"Next", {named = u8(Named_Key.Page_Down)}},
        {"ctrl++", {mods = MOD_CTRL, char = '+'}},
        {"+", {char = '+'}},
        {"plus", {char = '+'}},
        {"Ctrl+bracketleft", {mods = MOD_CTRL, char = '['}},
        {"Meta", {named = u8(Named_Key.Meta)}},
        {"Ctrl+Shift", {mods = MOD_CTRL, named = u8(Named_Key.Shift)}},
        {"Shift+A", {mods = MOD_SHIFT, char = 'a'}},
        {"é", {char = 'é'}},
        {"Option+€", {mods = MOD_ALT, char = '€'}},
    }
    for c in cases {
        key, error := parse_key_spec(c.spec)
        testing.expectf(t, error == "" && key == c.key, "%s -> %v %s", c.spec, key, error)
    }
    invalid := []byte{0xff}
    bad_specs := []string{"", "Ctrl+", "Hyper+x", "F25", "F0", "Ctrl+Ctrl+", "Ctrl+Ctrl+x", "++", "\x01",
                          "Ctrl+\t", "ab", "Shift+\u0085", string(invalid)}
    for spec in bad_specs {
        _, error := parse_key_spec(spec)
        testing.expectf(t, error != "", "%q was accepted", spec)
    }
    // Every named key resolves from its canonical name.
    for i in 1..=NAMED_KEY_MAX {
        name := key_name(Named_Key(i))
        key, error := parse_key_spec(name)
        testing.expectf(t, error == "" && key.named == u8(i), "%s did not round trip", name)
    }
}

@(test)
fit_sizes :: proc(t: ^testing.T) {
    cases := []struct{w, h, d, iw, ih: int}{
        {3840, 2160, 1280, 1280, 720}, {2560, 1600, 1280, 1280, 800}, {1, 5000, 1280, 1, 1280},
        {800, 600, 1280, 800, 600}, {800, 600, 0, 800, 600}, {1920, 1080, 1920, 1920, 1080},
        {5000, 1, 1280, 1280, 1},
    }
    for c in cases {
        w, h := fit(c.w, c.h, c.d)
        testing.expectf(t, w == c.iw && h == c.ih, "fit(%d,%d,%d) = %d,%d", c.w, c.h, c.d, w, h)
    }
}

@(test)
mapping_round_trip :: proc(t: ^testing.T) {
    sizes := []int{1, 799, 1920, 2560, 3840, 5120}
    dims := []int{0, 1, 400, 640, 1280, 1920, DESKTOP_DIM_MAX}
    for pw in sizes {
        for ph in sizes {
            for d in dims {
                iw, ih := fit(pw, ph, d)
                testing.expect(t, iw <= pw && ih <= ph)
                stride := max(1, iw/97)
                for x := 0; x < iw; x += stride {
                    px := image_to_pixel(x, iw, pw)
                    if px < 0 || px >= pw || pixel_to_image(px, pw, iw) != x {
                        testing.expectf(t, false, "x %d of %d/%d maps to %d", x, iw, pw, px)
                        return
                    }
                }
                last := image_to_pixel(iw-1, iw, pw)
                testing.expect(t, pixel_to_image(last, pw, iw) == iw-1 && last < pw)
                _ = ih
            }
        }
    }
    monitor := Monitor{id = 1, pixel_width = 1600, pixel_height = 900, width = 1600, height = 900}
    _, _, error := point_to_pixel(&monitor, 400, 400, 0)
    testing.expect(t, error != "", "a point at the image width was accepted")
    px, py, ok := point_to_pixel(&monitor, 400, 399, 224)
    testing.expect(t, ok == "" && px == 1598 && py == 898)
    testing.expect(t, pixel_to_input(px, 1600, 800, 1600) == 800+px)
    testing.expect(t, pixel_to_input(0, 3840, -1920, 1920) == -1920)
    testing.expect(t, input_to_pixel(-1, -1920, 1920, 3840) == 3838)
}

pointer_body :: proc(pointer: Pointer) -> []byte {
    buffer := make([]byte, DESKTOP_POINTER_SIZE, context.temp_allocator)
    return encode_pointer(buffer, pointer)
}

@(test)
validate_bodies :: proc(t: ^testing.T) {
    capture: [DESKTOP_CAPTURE_SIZE]byte
    good_capture := Capture{max_dim = 1280, format = .Png, quality = 70, monitor = 2, cursor = true}
    good := encode_capture(capture[:], good_capture)
    testing.expect(t, validate(.Capture, good) == "")
    testing.expect(t, validate_request(good) != "", "helper capture without max_bytes")
    stream := make([]byte, 13, context.temp_allocator)
    stream[0] = 4
    copy(stream[1:], good)
    testing.expect(t, validate(.Stream, stream) != "", "stream must be JPEG")
    stream[5] = byte(Format.Jpeg)
    testing.expect(t, validate(.Stream, stream) == "")
    stream[0] = 11
    testing.expect(t, validate(.Stream, stream) != "")

    Case :: struct{call: Call, body: []byte, ok: bool}
    with_capture :: proc(change: proc(c: ^Capture)) -> []byte {
        c := Capture{max_dim = 1280, format = .Jpeg, quality = 70}
        change(&c)
        buffer := make([]byte, DESKTOP_CAPTURE_SIZE, context.temp_allocator)
        return encode_capture(buffer, c)
    }
    long := make([]byte, 2+DESKTOP_TYPE_MAX+1, context.temp_allocator)
    long[0], long[1] = DESKTOP_VERSION, byte(Action.Type)
    for &b in long[2:] { b = 'a' }
    clip := make([]byte, 2+DESKTOP_CLIPBOARD_SET_MAX+1, context.temp_allocator)
    clip[0], clip[1] = DESKTOP_VERSION, byte(Action.Clipboard_Set)
    for &b in clip[2:] { b = 'x' }
    key :: proc(entries: ..[6]byte) -> []byte {
        out := make([dynamic]byte, context.temp_allocator)
        append(&out, DESKTOP_VERSION, byte(Action.Key), byte(len(entries)))
        for e in entries { e := e; append(&out, ..e[:]) }
        return out[:]
    }
    reserved := pointer_body({action = .Click, count = 1})
    reserved[22] = 1
    truncated := pointer_body({action = .Move, has_point = true})[:23]
    cases := []Case{
        {.Capture, {}, false}, {.Capture, {1, 1}, false}, {.Capture, good[:11], false},
        {.Input, {}, false}, {.Input, {1, 3}, false}, {.Query, {DESKTOP_VERSION}, false},
        {.Query, {DESKTOP_VERSION, 13}, false}, {.Input, {DESKTOP_VERSION, 0}, false},
        {.Capture, with_capture(proc(c: ^Capture) { c.format = Format(3) }), false},
        {.Capture, with_capture(proc(c: ^Capture) { c.quality = 0 }), false},
        {.Capture, with_capture(proc(c: ^Capture) { c.quality = 101 }), false},
        {.Capture, with_capture(proc(c: ^Capture) { c.max_dim = DESKTOP_DIM_MAX+1 }), false},
        {.Capture, with_capture(proc(c: ^Capture) { c.monitor = 17 }), false},
        {.Capture, with_capture(proc(c: ^Capture) { c.max_bytes = 5 }), false},
        {.Capture, with_capture(proc(c: ^Capture) { c.max_dim = 0; c.monitor = 16 }), true},
        {.Query, {DESKTOP_VERSION, byte(Action.Info)}, true},
        {.Query, {DESKTOP_VERSION, byte(Action.Clipboard_Get)}, true},
        {.Query, {DESKTOP_VERSION, byte(Action.Info), 0}, false},
        {.Input, {DESKTOP_VERSION, byte(Action.Info)}, false},
        {.Input, {DESKTOP_VERSION, byte(Action.Clipboard_Get)}, false},
        {.Query, pointer_body({action = .Move, has_point = true}), false},
        {.Input, pointer_body({action = .Move, has_point = true, x = 5, y = 6}), true},
        {.Input, truncated, false},
        {.Input, pointer_body({action = .Move}), false},
        {.Input, pointer_body({action = .Drag}), false},
        {.Input, pointer_body({action = .Drag, has_point = true, x2 = 9, y2 = 9, mods = MOD_CTRL}), true},
        {.Input, pointer_body({action = .Click, count = 1, button = Button(3)}), false},
        {.Input, pointer_body({action = .Click, count = 0}), false},
        {.Input, pointer_body({action = .Click, count = 4}), false},
        {.Input, pointer_body({action = .Click, count = 3, button = .Middle, mods = 15}), true},
        {.Input, pointer_body({action = .Click, count = 1, mods = 16}), false},
        {.Input, pointer_body({action = .Move, has_point = true, count = 1}), false},
        {.Input, pointer_body({action = .Move, has_point = true, mods = 1}), false},
        {.Input, pointer_body({action = .Mouse_Down, button = .Right}), true},
        {.Input, pointer_body({action = .Mouse_Up, x = 1}), false},
        {.Input, pointer_body({action = .Scroll, y2 = 101}), false},
        {.Input, pointer_body({action = .Scroll, x2 = -101, y2 = 1}), false},
        {.Input, pointer_body({action = .Scroll}), false},
        {.Input, pointer_body({action = .Scroll, x2 = -100, y2 = 100}), true},
        {.Input, pointer_body({action = .Move, has_point = true, monitor = 17}), false},
        {.Input, reserved, false},
        {.Input, {DESKTOP_VERSION, byte(Action.Type)}, false},
        {.Input, long, false},
        {.Input, long[:len(long)-1], true},
        {.Input, {DESKTOP_VERSION, byte(Action.Type), 'a', 0}, false},
        {.Input, {DESKTOP_VERSION, byte(Action.Type), 0xc3, 0x28}, false},
        {.Input, {DESKTOP_VERSION, byte(Action.Type), 0x1b}, false},
        {.Input, {DESKTOP_VERSION, byte(Action.Type), 'a', '\n', '\t'}, true},
        {.Input, clip, false},
        {.Input, clip[:len(clip)-1], true},
        {.Input, {DESKTOP_VERSION, byte(Action.Clipboard_Set)}, true},
        {.Input, {DESKTOP_VERSION, byte(Action.Clipboard_Set), 'a', 0}, false},
        {.Input, key({0, 1, 0, 0, 0, 0}), true},
        {.Input, key({0, 1, 't', 0, 0, 0}), false},
        {.Input, key({0, 0, 0, 0, 0, 0}), false},
        {.Input, key({0, 67, 0, 0, 0, 0}), false},
        {.Input, key({16, 0, 't', 0, 0, 0}), false},
        {.Input, key({0, 0, 0x0a, 0, 0, 0}), false},
        {.Input, key({0, 0, 0x00, 0xd8, 0, 0}), false},
        {.Input, key({3, 0, 't', 0, 0, 0}, {0, 1, 0, 0, 0, 0}), true},
        {.Input, key({3, 0, 't', 0, 0, 0})[:8], false},
        {.Input, {DESKTOP_VERSION, byte(Action.Key), 0}, false},
    }
    for c, i in cases {
        error := validate(c.call, c.body)
        testing.expectf(t, (error == "") == c.ok, "case %d (%v %v): %q", i, c.call, c.body[:min(len(c.body), 24)], error)
    }
    seventeen := make([dynamic]byte, context.temp_allocator)
    append(&seventeen, DESKTOP_VERSION, byte(Action.Key), 17)
    for _ in 0..<17 { append(&seventeen, 0, 1, 0, 0, 0, 0) }
    testing.expect(t, validate(.Input, seventeen[:]) != "")
    testing.expect(t, validate(.Capture, {1, 1}) == VERSION_MISMATCH)
    testing.expect(t, validate(.Capture, {}) == VERSION_MISMATCH)
}

sample_info :: proc() -> Info {
    info := Info{backend = .X11, count = 2, pointer_monitor = 2, pointer_x = 1919, pointer_y = 5}
    info.monitors[0] = {id = 1, primary = true, pixel_width = 3840, pixel_height = 2160, x = 0, y = 0,
                        width = 1920, height = 1080, name = "DP-1"}
    info.monitors[1] = {id = 2, pixel_width = 1920, pixel_height = 1080, x = 1920, y = -200,
                        width = 1920, height = 1080, name = "HDMI \"2\""}
    info.layout = layout_serial(info.monitors[:2])
    return info
}

@(test)
info_round_trip :: proc(t: ^testing.T) {
    info := sample_info()
    out := make([dynamic]byte, context.temp_allocator)
    encode_info(&out, &info)
    parsed, ok := parse_info(out[:])
    testing.expect(t, ok)
    testing.expect(t, parsed.count == 2 && parsed.monitors[1].name == info.monitors[1].name &&
                      parsed.monitors[1].y == -200 && parsed.layout == info.layout)
    json := format_info(&parsed, 640, context.temp_allocator)
    expected := fmt.tprintf(`{{"version":2,"backend":"x11","layout":%d,"max_dim":640,` +
        `"pointer":{{"monitor":2,"x":639,"y":1}},"monitors":[` +
        `{{"id":1,"name":"DP-1","primary":true,"pixels":{{"width":3840,"height":2160}},` +
        `"bounds":{{"x":0,"y":0,"width":1920,"height":1080}},"scale":2.00,"image":{{"width":640,"height":360}}}},` +
        `{{"id":2,"name":"HDMI \"2\"","primary":false,"pixels":{{"width":1920,"height":1080}},` +
        `"bounds":{{"x":1920,"y":-200,"width":1920,"height":1080}},"scale":1.00,"image":{{"width":640,"height":360}}}}]}}`,
        info.layout)
    testing.expectf(t, json == expected, "%s", json)

    hostile := []proc(data: []byte){
        proc(data: []byte) { data[5] = 0 },
        proc(data: []byte) { data[5] = 17 },
        proc(data: []byte) { data[DESKTOP_INFO_HEADER+18] = 64 },
        proc(data: []byte) { data[DESKTOP_INFO_HEADER] = 2 },
        proc(data: []byte) { data[4] = 9 },
        proc(data: []byte) { data[6] = 3 },
        proc(data: []byte) { data[0] ~= 1 },
        proc(data: []byte) { data[DESKTOP_INFO_HEADER+2] = 0; data[DESKTOP_INFO_HEADER+3] = 0 },
    }
    for change, i in hostile {
        copy_ := make([]byte, len(out), context.temp_allocator)
        copy(copy_, out[:])
        change(copy_)
        _, accepted := parse_info(copy_)
        testing.expectf(t, !accepted, "hostile info %d accepted", i)
    }
    for n in 0..<len(out) {
        _, accepted := parse_info(out[:n])
        testing.expectf(t, !accepted, "truncated info %d accepted", n)
    }
    long := info
    long.monitors[0].name = strings.repeat("é", 40, context.temp_allocator)
    long.layout = layout_serial(long.monitors[:2])
    clear(&out)
    encode_info(&out, &long)
    parsed, ok = parse_info(out[:])
    testing.expect(t, ok && len(parsed.monitors[0].name) == 62)
}

@(test)
layout_serials :: proc(t: ^testing.T) {
    info := sample_info()
    first := layout_serial(info.monitors[:2])
    testing.expect(t, first == layout_serial(info.monitors[:2]) && first != 0)
    swapped := [2]Monitor{info.monitors[1], info.monitors[0]}
    testing.expect(t, layout_serial(swapped[:]) != first)
    info.monitors[1].x += 1
    testing.expect(t, layout_serial(info.monitors[:2]) != first)
    testing.expect(t, layout_serial(nil) == 2166136261)
}

@(test)
meta_and_capture :: proc(t: ^testing.T) {
    meta := Meta{layout = 7, monitor = 2, format = .Png, max_dim = 400, pixel_width = 800, pixel_height = 900,
                 image_width = 356, image_height = 400, x = 800, y = 0, width = 800, height = 900}
    buffer: [DESKTOP_META_SIZE]byte
    encoded := encode_meta(buffer[:], meta)
    parsed, ok := parse_meta(encoded)
    testing.expect(t, ok && parsed == meta)
    testing.expect(t, format_meta(meta, context.temp_allocator) ==
        `{"layout":7,"monitor":2,"format":"png","image":{"width":356,"height":400},` +
        `"pixels":{"width":800,"height":900},"bounds":{"x":800,"y":0,"width":800,"height":900}}`)
    bad := meta
    bad.image_width = 357
    _, ok = parse_meta(encode_meta(buffer[:], bad))
    testing.expect(t, !ok)

    signature := PNG_SIGNATURE
    payload := make([dynamic]byte, context.temp_allocator)
    append(&payload, ..encode_meta(buffer[:], meta))
    append(&payload, ..signature[:])
    request := Capture{max_dim = 400, format = .Png, quality = 70, monitor = 2, max_bytes = 8}
    testing.expect(t, check_capture(request, payload[:]) == "")
    request.max_bytes = 7
    testing.expect(t, check_capture(request, payload[:]) != "")
    request.max_bytes = 100
    request.format = .Jpeg
    testing.expect(t, check_capture(request, payload[:]) != "")
    request.format = .Png
    payload[DESKTOP_META_SIZE] = 0
    testing.expect(t, check_capture(request, payload[:]) != "")
    jpeg := Meta{layout = 1, monitor = 1, format = .Jpeg, max_dim = 0, pixel_width = 4, pixel_height = 4,
                 image_width = 4, image_height = 4, width = 4, height = 4}
    clear(&payload)
    append(&payload, ..encode_meta(buffer[:], jpeg))
    append(&payload, 0xff, 0xd8, 0xff, 0xd9)
    testing.expect(t, check_capture({max_dim = 0, format = .Jpeg, quality = 1, max_bytes = 4}, payload[:]) == "")
    payload[len(payload)-1] = 0
    testing.expect(t, check_capture({max_dim = 0, format = .Jpeg, quality = 1, max_bytes = 4}, payload[:]) != "")
}

hex :: proc(data: []byte) -> string {
    b := strings.builder_make(context.temp_allocator)
    for x in data { fmt.sbprintf(&b, "%02x", x) }
    return strings.to_string(b)
}

@(test)
cli_forms :: proc(t: ^testing.T) {
    Case :: struct{args: []string, call: Call, hex: string}
    cases := []Case{
        {{"info"}, .Query, "0202"},
        {{"info", "--max-dim", "640"}, .Query, "0202"},
        {{"capture"}, .Capture, "020100050146000100000000"},
        {{"capture", "--format", "png", "--max-dim", "0", "--monitor", "2", "--quality", "90", "--no-cursor", "--meta"},
         .Capture, "0201000002" + "5a020000000000"},
        {{"stream"}, .Stream, "04" + "020100050146000100000000"},
        {{"stream", "10", "--max-dim", "640"}, .Stream, "0a" + "020180020146000100000000"},
        {{"move", "123", "45", "--monitor", "2", "--max-dim", "400"}, .Input,
         "0203" + "00000000" + "0201" + "9001" + "7b00" + "2d00" + "00000000" + "000000" + "000000"},
        {{"click", "1", "2", "middle", "--count", "2", "--mods", "Ctrl+Shift", "--layout", "4294967295"}, .Input,
         "0206" + "ffffffff" + "0001" + "0005" + "0100" + "0200" + "00000000" + "020203" + "000000"},
        {{"click", "--double", "1", "2"}, .Input,
         "0206" + "00000000" + "0001" + "0005" + "0100" + "0200" + "00000000" + "000200" + "000000"},
        {{"mouse-down"}, .Input, "0204" + "00000000" + "0000" + "0005" + "00000000" + "00000000" + "000000" + "000000"},
        {{"mouse-up", "5", "6", "right"}, .Input,
         "0205" + "00000000" + "0001" + "0005" + "0500" + "0600" + "00000000" + "010000" + "000000"},
        {{"drag", "1", "2", "300", "400", "--mods", "alt"}, .Input,
         "0207" + "00000000" + "0001" + "0005" + "0100" + "0200" + "2c019001" + "000004" + "000000"},
        {{"scroll", "0", "-3"}, .Input,
         "0208" + "00000000" + "0000" + "0005" + "00000000" + "0000fdff" + "000000" + "000000"},
        {{"scroll", "10", "20", "1", "-2", "--mods", "Meta"}, .Input,
         "0208" + "00000000" + "0001" + "0005" + "0a001400" + "0100feff" + "000008" + "000000"},
        {{"scroll", "--", "-1", "0"}, .Input,
         "0208" + "00000000" + "0000" + "0005" + "00000000" + "ffff0000" + "000000" + "000000"},
        {{"type", "hé"}, .Input, "0209" + "68c3a9"},
        {{"type", "--", "--meta"}, .Input, "0209" + "2d2d6d657461"},
        {{"key", "Ctrl+Shift+t", "Return"}, .Input, "020a02" + "030074000000" + "000100000000"},
        {{"clipboard", "get"}, .Query, "020b"},
        {{"clipboard", "set", "xy"}, .Input, "020c7879"},
        {{"clipboard", "set", ""}, .Input, "020c"},
        {{"clipboard", "set"}, .Input, "020c"},
    }
    for c in cases {
        request, error := parse_cli(c.args)
        defer delete(request.payload)
        got := hex(request.payload)
        testing.expectf(t, error == "" && request.call == c.call && got == c.hex, "%v -> %v %s %s", c.args,
                        request.call, got, error)
        if error == "" && request.call != .Stream {
            testing.expectf(t, validate(request.call, request.payload) == "", "%v does not validate: %s", c.args,
                            validate(request.call, request.payload))
        } else if error == "" {
            testing.expect(t, validate(.Stream, request.payload) == "")
        }
    }
    request, _ := parse_cli({"capture", "--meta"})
    testing.expect(t, request.meta)
    delete(request.payload)
    request, _ = parse_cli({"info", "--max-dim", "640"})
    testing.expect(t, request.max_dim == 640)
    delete(request.payload)
    request, _ = parse_cli({"clipboard", "set"})
    testing.expect(t, request.stdin)
    delete(request.payload)

    rejects := [][]string{
        {}, {"teleport"}, {"capture", "1"}, {"capture", "--count", "2"}, {"capture", "--format", "gif"},
        {"capture", "--quality", "0"}, {"capture", "--max-dim", "16385"}, {"capture", "--monitor"},
        {"capture", "--meta", "--meta"}, {"stream", "11"}, {"stream", "--format", "png"}, {"move", "1"},
        {"move", "1", "2", "left"}, {"move", "-1", "2"}, {"click", "1", "2", "--count", "4"},
        {"click", "1", "2", "--double", "--triple"}, {"click", "1", "2", "up"}, {"click", "1", "2", "--mods", "Hyper"},
        {"mouse-down", "1"}, {"drag", "1", "2", "3"}, {"scroll", "0", "0"}, {"scroll", "0", "101"},
        {"scroll", "1"}, {"type"}, {"type", ""}, {"type", "a", "b"}, {"type", "\x1b"},
        {"key"}, {"key", "Hyper+x"}, {"clipboard"}, {"clipboard", "get", "x"}, {"clipboard", "put"},
        {"move", "1", "2", "--layout", "-1"}, {"move", "1", "2", "--unknown"}, {"move", "65536", "0"},
    }
    for args in rejects {
        request, error := parse_cli(args)
        testing.expectf(t, error != "" && request.payload == nil, "%v was accepted", args)
    }
    seventeen := make([]string, 18, context.temp_allocator)
    seventeen[0] = "key"
    for &s in seventeen[1:] { s = "a" }
    _, error := parse_cli(seventeen)
    testing.expect(t, error != "")
}

@(test)
video_options :: proc(t: ^testing.T) {
    for entry in ([]struct{args: []string, codec: Codec, fps: int}{
        {{"view"}, .H264, 60},
        {{"control"}, .H264, 60},
        {{"stream", "--fps", "60", "--codec", "hevc", "--bitrate", "9000"}, .Hevc, 60},
        {{"view", "--codec", "mjpeg", "--fps", "24"}, .Mjpeg, 24},
        {{"view", "--codec", "av1"}, .Av1, 60},
        {{"control", "--codec", "tiles"}, .Tiles, 60},
    }) {
        request, error := parse_cli(entry.args, context.temp_allocator)
        if !testing.expect(t, error == "" && validate(.Stream, request.payload) == "") { continue }
        v, err := decode_video(request.payload[1:])
        testing.expect(t, err == "" && v.codec == entry.codec && v.fps == entry.fps)
        if v.codec == .Hevc { testing.expect(t, v.bitrate == 9000) }
        testing.expect(t, v.capture.max_dim == (0 if v.codec == .Tiles else DESKTOP_DEFAULT_DIM))
        request.payload[13] = 1
        testing.expect(t, validate(.Stream, request.payload) != "")
        request.payload[13], request.payload[5] = 0, 255
        testing.expect(t, validate(.Stream, request.payload) != "")
    }
    for args in ([][]string{{"view", "--fps", "61"}, {"stream", "--bitrate", "-1"},
                           {"view", "--codec", "vp9"}, {"stream", "4", "--fps", "60"},
                           {"view", "--codec", "mjpeg", "--bitrate", "5000"}, {"view", "--codec", "tiles", "--max-dim", "0"},
                           {"view", "--codec", "tiles", "--quality", "80"}}) {
        _, err := parse_cli(args, context.temp_allocator)
        testing.expect(t, err != "")
    }
}

@(test)
tile_frames :: proc(t: ^testing.T) {
    // 70 by 65: two columns and two rows, with the pointer on the last pixel.
    good := []byte{TILES_KEY | TILES_POINTER, 4, 70, 0, 65, 0, 69, 0, 64, 0, 2, 0,
                   1, 0, 1, 0, 0xc0, 0, 1, 2, 0, 0xfd, 0xc0}
    testing.expect(t, valid_tiles(good) && valid_tiles([]byte{0, 0, 1, 0, 1, 0, 0, 0, 0, 0, 0, 0}))
    for i in 0..<len(good) { testing.expect(t, !valid_tiles(good[:i])) }
    b: [24]byte
    testing.expect(t, !valid_tiles(b[:copy(b[:], good)+1]), "something after the last tile")
    for bad in ([][2]int{{0, 4}, {0, 1}, {1, 5}, {2, 0}, {3, 0x41}, {4, 0}, {6, 70}, {8, 65}, {10, 1}, {10, 3}, {12, 2}, {13, 1}, {13, 2}, {14, 0}, {14, 2}, {17, 0xff}}) {
        copy(b[:], good)
        b[bad[0]] = byte(bad[1])
        testing.expectf(t, !valid_tiles(b[:len(good)]), "%v was accepted", bad)
    }
}

@(test)
control_validation :: proc(t: ^testing.T) {
    testing.expect(t, validate(.Control, []byte{2, 14}) == "")
    // Only the server names the device, so a client cannot.
    testing.expect(t, validate(.Control, []byte{2, 14, 'x'}) != "")
    label, ok := control_label([]byte{2, 14, 'm', 'a', 'c'})
    testing.expect(t, ok && label == "mac")
    label, ok = control_label([]byte{2, 14})
    testing.expect(t, ok && label == "")
    long: [3+DESKTOP_LABEL_MAX]byte
    for &b in long { b = 'x' }
    long[0], long[1] = 2, 14
    _, ok = control_label(long[:])
    testing.expect(t, !ok)
    for request in ([][]byte{{2}, {1, 14}, {2, 13, 'x'}, {2, 14, 0}, {2, 14, 0xc3, 0xa9}}) {
        _, ok = control_label(request)
        testing.expect(t, !ok)
    }
    for event in ([][]byte{{2, 15, 1, 0, 1, 0, 0, 0, 0}, {2, 16, 1, 0, 0, 'a', 0, 0, 0}, {2, 17}}) {
        testing.expect(t, validate_control(event) == "" && validate(.Input, event) != "")
        for i in 0..<len(event) { testing.expect(t, validate_control(event[:i]) != "") }
    }
    for event in ([][]byte{{2, 15, 1, 1, 1, 0, 0, 0, 0}, {2, 14}, {2, 2}, {2, 12, 0}, {2, 17, 1}}) {
        testing.expect(t, validate_control(event) != "")
    }
}
