package main

import "core:strings"
import "core:testing"
import "core:time"
import dw "../desktop_wire"

@(test)
bgrx_rows :: proc(t: ^testing.T) {
    // Two pixels per row and a padded stride of 12 bytes.
    source := []byte{1, 2, 3, 0, 4, 5, 6, 0, 99, 99, 99, 99, 7, 8, 9, 0, 10, 11, 12, 0, 99, 99, 99, 99}
    target: [12]byte
    bgrx_to_rgb(source, 12, 2, 2, target[:])
    testing.expect(t, target == [12]byte{3, 2, 1, 6, 5, 4, 9, 8, 7, 12, 11, 10})
}

@(test)
cursor_clipping :: proc(t: ^testing.T) {
    // A 2x2 cursor: opaque red, transparent, half-transparent premultiplied green, opaque blue.
    cursor := []u32{0xffff0000, 0x00000000, 0x80008000, 0xff0000ff}
    Case :: struct{left, top: int, changed: [][2]int}
    cases := []Case{
        {-1, -1, {{0, 0}}},        // only the blue corner lands on the image
        {3, -1, {{3, 0}}},         // the green half lands at the right edge
        {-1, 3, {}},               // only the transparent pixel lands at the bottom-left
        {3, 3, {{3, 3}}},          // red at the bottom-right corner
        {1, 1, {{1, 1}, {1, 2}, {2, 2}}},
        {-2, 0, {}}, {4, 0, {}}, {0, -2, {}}, {0, 4, {}},
    }
    for c in cases {
        rgb: [4*4*3]byte
        for &b in rgb { b = 100 }
        blend_cursor(rgb[:], 4, 4, cursor, 2, 2, c.left, c.top)
        changed := 0
        for y in 0..<4 {
            for x in 0..<4 {
                pixel := rgb[(y*4+x)*3:][:3]
                if pixel[0] == 100 && pixel[1] == 100 && pixel[2] == 100 { continue }
                changed += 1
                found := false
                for p in c.changed { if p == {x, y} { found = true } }
                testing.expectf(t, found, "cursor at %d,%d changed %d,%d", c.left, c.top, x, y)
            }
        }
        testing.expectf(t, changed == len(c.changed), "cursor at %d,%d changed %d pixels", c.left, c.top, changed)
    }
    rgb: [3]byte = {100, 100, 100}
    blend_cursor(rgb[:], 1, 1, cursor[2:3], 1, 1, 0, 0)
    // 0x80 green over 100: 128 + 100*127/255.
    testing.expect(t, rgb == [3]byte{49, 177, 49})
}

@(test)
box_downscale :: proc(t: ^testing.T) {
    source := []byte{
        0, 0, 0, 10, 10, 10, 100, 0, 0, 200, 0, 0, 7, 7, 7,
        20, 20, 20, 30, 30, 30, 100, 0, 0, 0, 0, 0, 9, 9, 9,
    }
    target: [6]byte
    downscale(source, 5, 2, target[:], 2, 1)
    // Columns 0..1 and 2..4 (5*1/2 = 2), both rows.
    testing.expect(t, target == [6]byte{15, 15, 15, 69, 3, 3})
}

noise_image :: proc(width, height: int) -> []byte {
    rgb := make([]byte, width*height*3, context.temp_allocator)
    state: u32 = 12345
    for &b in rgb {
        state = state*1103515245 + 12345
        b = byte(state >> 16)
    }
    return rgb
}

@(test)
encode_within_limit :: proc(t: ^testing.T) {
    helper := new(Helper, context.temp_allocator)
    defer { delete(helper.scaled); delete(helper.encoded) }
    rgb := noise_image(96, 64)
    capture := dw.Capture{format = .Jpeg, quality = 100, max_bytes = dw.DESKTOP_CAPTURE_MAX}
    full, error := encode_image(helper, rgb, 96, 64, 96, 64, capture)
    testing.expect(t, error == "" && full[0] == 0xff && full[1] == 0xd8 && full[len(full)-1] == 0xd9)
    full_size := len(full)
    // A limit between the 30% and 100% sizes forces a step down that still fits.
    capture.max_bytes = full_size*3/4
    smaller: []byte
    smaller, error = encode_image(helper, rgb, 96, 64, 96, 64, capture)
    testing.expectf(t, error == "" && len(smaller) <= capture.max_bytes, "%d of %d: %s", len(smaller), capture.max_bytes, error)
    capture.max_bytes = 200
    _, error = encode_image(helper, rgb, 96, 64, 96, 64, capture)
    testing.expect(t, strings.has_prefix(error, "image exceeds 200 bytes"))
    png: []byte
    png, error = encode_image(helper, rgb, 96, 64, 48, 32, {format = .Png, quality = 70, max_bytes = 1 << 20})
    signature := dw.PNG_SIGNATURE
    testing.expect(t, error == "" && string(png[:8]) == string(signature[:]))
    _, error = encode_image(helper, rgb, 96, 64, 96, 64, {format = .Png, quality = 70, max_bytes = 100})
    testing.expect(t, error != "")
}

@(test)
named_keys_complete :: proc(t: ^testing.T) {
    for key in dw.Named_Key {
        if key == .None { continue }
        testing.expectf(t, X11_KEYSYMS[key] != 0, "%v has no X11 keysym", key)
        testing.expectf(t, WINDOWS_KEYS[key].vk != 0, "%v has no Windows virtual key", key)
    }
    testing.expect(t, int(max(dw.Named_Key)) == dw.NAMED_KEY_MAX && dw.NAMED_KEY_MAX == 66)
    for key in dw.Named_Key.F21 ..= dw.Named_Key.F24 {
        testing.expect(t, X11_KEYSYMS[key] == X11_KEYSYMS[.F1] + uint(int(key)-int(dw.Named_Key.F1)))
        testing.expect(t, WINDOWS_KEYS[key].vk == 0x70 + u16(int(key)-int(dw.Named_Key.F1)))
    }
    testing.expect(t, char_keysym('a') == 'a' && char_keysym('é') == 0xe9 && char_keysym('€') == 0x010020ac)
}

@(test)
idle_video :: proc(t: ^testing.T) {
    rgb: [32*16*3]byte
    v := dw.Video{codec = .H264, fps = 60, bitrate = 4000}
    now := time.tick_now()
    first, force, skip := video_plan({}, v, rgb[:], 32, 16, now)
    testing.expect(t, force && !skip)
    history := Video_History{previous = first, last_key = now}
    _, force, skip = video_plan(history, v, rgb[:], 32, 16, now)
    testing.expect(t, !force && !skip, "send a trailing delta to expose loss")
    history.repeated = true
    before := time.tick_add(now, 1999*time.Millisecond)
    _, force, skip = video_plan(history, v, rgb[:], 32, 16, before)
    testing.expect(t, !force && skip)
    _, force, skip = video_plan(history, v, rgb[:], 32, 16, time.tick_add(now, 2*time.Second))
    testing.expect(t, force && !skip, "idle refresh")
    v.force = true
    forced, requested, omitted := video_plan(history, v, rgb[:], 32, 16, now)
    testing.expect(t, requested && !omitted && forced == first, "forced IDR")
    v.force = false
    _, _, skip = video_plan(history, v, rgb[:], 16, 32, now)
    testing.expect(t, !skip, "new dimensions with identical pixels")
    v.codec = .Hevc
    _, _, skip = video_plan(history, v, rgb[:], 32, 16, now)
    testing.expect(t, !skip, "codec changed")
    v.codec = .H264
    blend_cursor(rgb[:], 32, 16, []u32{0xff0000ff}, 1, 1, 31, 15)
    _, force, skip = video_plan(history, v, rgb[:], 32, 16, now)
    testing.expect(t, !force && !skip, "cursor change in the last byte")
}
