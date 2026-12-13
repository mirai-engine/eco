package eco

import "core:math/rand"
import "core:strings"
import "core:testing"

vt_screen_text :: proc(vt: ^Vt) -> string {
    out: [dynamic]byte
    _ = vt_text(vt, &out)
    return string(out[:])
}

expect_screen :: proc(t: ^testing.T, vt: ^Vt, expected: string, loc := #caller_location) {
    text := vt_screen_text(vt)
    defer delete(text)
    testing.expect_value(t, text, expected, loc)
}

expect_cursor :: proc(t: ^testing.T, vt: ^Vt, row, col: int, loc := #caller_location) {
    testing.expect_value(t, [2]int{vt.row, vt.col}, [2]int{row, col}, loc)
}

feed :: proc(vt: ^Vt, text: string) {
    vt_feed(vt, transmute([]byte)text)
}

@(test)
vt_controls_and_cursor :: proc(t: ^testing.T) {
    vt: Vt
    testing.expect(t, vt_init(&vt, 4, 10))
    defer vt_destroy(&vt)
    feed(&vt, "ab\tc\r\nxy\bZ\n1")
    expect_screen(t, &vt, "ab      c\nxZ\n  1\n\n")
    expect_cursor(t, &vt, 2, 3)
    feed(&vt, "\x1b[H\x1b[2;3H*\x1b[A\x1b[2C+\x1b[10B\x1b[99D-")
    expect_screen(t, &vt, "ab   +  c\nxZ*\n  1\n-\n")
    expect_cursor(t, &vt, 3, 1)
    feed(&vt, "\x1b[3G!\x1b[1d?\x1b[E>\x1b[F<")
    expect_screen(t, &vt, "<b ? +  c\n>Z*\n  1\n- !\n")
    expect_cursor(t, &vt, 0, 1)
    // A full line leaves the cursor pending on the last column until the next character.
    feed(&vt, "\x1b[4;1H0123456789")
    expect_cursor(t, &vt, 3, 9)
    feed(&vt, "W")
    expect_cursor(t, &vt, 3, 1)
    expect_screen(t, &vt, ">Z*\n  1\n0123456789\nW\n")
    feed(&vt, "\x1b7\x1b[1;1Hq\x1b8r\x1b[s\x1b[2;2H\x1b[uX")
    expect_screen(t, &vt, "qZ*\n  1\n0123456789\nWrX\n")
}

@(test)
vt_erase_insert_delete :: proc(t: ^testing.T) {
    vt: Vt
    testing.expect(t, vt_init(&vt, 3, 8))
    defer vt_destroy(&vt)
    feed(&vt, "abcdefgh\r\nijklmnop\r\nqrstuvwx")
    feed(&vt, "\x1b[2;4H\x1b[K")
    expect_screen(t, &vt, "abcdefgh\nijk\nqrstuvwx\n")
    feed(&vt, "\x1b[1;3H\x1b[1K")
    expect_screen(t, &vt, "   defgh\nijk\nqrstuvwx\n")
    feed(&vt, "\x1b[3;3H\x1b[2@\x1b[1;5H\x1b[2P")
    expect_screen(t, &vt, "   dgh\nijk\nqr  stuv\n")
    feed(&vt, "\x1b[3;1H\x1b[3X")
    expect_screen(t, &vt, "   dgh\nijk\n    stuv\n")
    feed(&vt, "\x1b[2;2H\x1b[0J")
    expect_screen(t, &vt, "   dgh\ni\n\n")
    feed(&vt, "\x1b[1;7H\x1b[1J")
    expect_screen(t, &vt, "\ni\n\n")
    feed(&vt, "x\x1b[2J")
    expect_screen(t, &vt, "\n\n\n")
    expect_cursor(t, &vt, 0, 7)
    feed(&vt, "\x1b[H1\r\n2\r\n3\x1b[1;1H\x1b[L")
    expect_screen(t, &vt, "\n1\n2\n")
    feed(&vt, "\x1b[2M")
    expect_screen(t, &vt, "2\n\n\n")
    feed(&vt, "\x1b[3;1Hz\x1b[2;1H\x1b[2K")
    expect_screen(t, &vt, "2\n\nz\n")
}

@(test)
vt_scrolling_and_regions :: proc(t: ^testing.T) {
    vt: Vt
    testing.expect(t, vt_init(&vt, 3, 4))
    defer vt_destroy(&vt)
    feed(&vt, "1\r\n2\r\n3\r\n4")
    expect_screen(t, &vt, "2\n3\n4\n")
    feed(&vt, "\x1b[S")
    expect_screen(t, &vt, "3\n4\n\n")
    feed(&vt, "\x1b[2T")
    expect_screen(t, &vt, "\n\n3\n")
    feed(&vt, "\x1b[Ha\r\nb\r\nc")
    feed(&vt, "\x1b[2;3r")
    expect_cursor(t, &vt, 0, 0)
    feed(&vt, "\x1b[3;1H\nd")
    expect_screen(t, &vt, "a\nc\nd\n")
    feed(&vt, "\x1b[2;1H\x1bMe")
    expect_screen(t, &vt, "a\ne\nc\n")
    feed(&vt, "\x1b[r\x1b[3;1H\n")
    expect_screen(t, &vt, "e\nc\n\n")
    // Origin mode addresses rows inside the region.
    feed(&vt, "\x1b[2;3r\x1b[?6h\x1b[1;1Ho\x1b[9;1Hp\x1b[?6l")
    expect_screen(t, &vt, "e\no\np\n")
    feed(&vt, "\x1b[!p\x1b[3;1H\n")
    expect_screen(t, &vt, "o\np\n\n")
}

@(test)
vt_alternate_screen :: proc(t: ^testing.T) {
    vt: Vt
    testing.expect(t, vt_init(&vt, 2, 6))
    defer vt_destroy(&vt)
    feed(&vt, "shell\r\n$ ")
    feed(&vt, "\x1b[?1049h\x1b[?25l")
    testing.expect(t, vt.alternate && vt.cursor_hidden)
    expect_screen(t, &vt, "\n\n")
    feed(&vt, "\x1b[Hvim\x1b[2;1H~")
    expect_screen(t, &vt, "vim\n~\n")
    feed(&vt, "\x1b[?1049l\x1b[?25h")
    testing.expect(t, !vt.alternate && !vt.cursor_hidden)
    expect_screen(t, &vt, "shell\n$\n")
    expect_cursor(t, &vt, 1, 2)
    feed(&vt, "\x1b[?47hA\x1b[?47l")
    expect_screen(t, &vt, "shell\n$\n")
    feed(&vt, "\x1b[?47h")
    expect_screen(t, &vt, "vim\n~ A\n")
    feed(&vt, "\x1b[?1047l\x1b[?1047h")
    expect_screen(t, &vt, "\n\n")
    feed(&vt, "\x1b[?1047l\x1bc")
    expect_screen(t, &vt, "\n\n")
    expect_cursor(t, &vt, 0, 0)
}

@(test)
vt_resize_keeps_cursor_content :: proc(t: ^testing.T) {
    vt: Vt
    testing.expect(t, vt_init(&vt, 4, 6))
    defer vt_destroy(&vt)
    feed(&vt, "one\r\ntwo\r\nthree\r\nfour56")
    testing.expect(t, vt_resize(&vt, 2, 4))
    expect_screen(t, &vt, "thre\nfour\n")
    expect_cursor(t, &vt, 1, 3)
    testing.expect(t, vt_resize(&vt, 3, 8))
    expect_screen(t, &vt, "thre\nfour\n\n")
    testing.expect(t, !vt_resize(&vt, 0, 8))
    testing.expect(t, !vt_resize(&vt, 3, VT_MAX_COLS+1))
    testing.expect_value(t, [2]int{vt.rows, vt.cols}, [2]int{3, 8})
    feed(&vt, "\x1b[?1049h\x1b[3;8Hz")
    testing.expect(t, vt_resize(&vt, 2, 2))
    expect_cursor(t, &vt, 1, 1)
    feed(&vt, "\x1b[?1049l")
    expect_cursor(t, &vt, 1, 1)
    expect_screen(t, &vt, "th\nfo\n")
}

@(test)
vt_utf8_and_wide :: proc(t: ^testing.T) {
    vt: Vt
    testing.expect(t, vt_init(&vt, 2, 5))
    defer vt_destroy(&vt)
    feed(&vt, "é漢x")
    expect_screen(t, &vt, "é漢x\n\n")
    expect_cursor(t, &vt, 0, 4)
    // Split sequence across feeds, then a wide character that does not fit on the line.
    vt_feed(&vt, {0xE2})
    vt_feed(&vt, {0x82, 0xAC})
    feed(&vt, "字")
    expect_screen(t, &vt, "é漢x€\n字\n")
    // Overwriting half of a wide character blanks the other half.
    feed(&vt, "\x1b[1;3Ha")
    expect_screen(t, &vt, "é ax€\n字\n")
    // Invalid, overlong, surrogate and truncated sequences each become U+FFFD.
    feed(&vt, "\x1b[2J\x1b[H")
    vt_feed(&vt, {0xFF, 0xC0, 0xAF, 0xED, 0xA0, 0x80, 0xE2, 0x82, '!'})
    text := vt_screen_text(&vt)
    defer delete(text)
    testing.expect(t, strings.has_suffix(strings.split_lines(text, context.temp_allocator)[1], "!"))
    testing.expect(t, strings.count(text, "\uFFFD") >= 4)
    // Combining marks are dropped and C1 code points never reach the grid.
    feed(&vt, "\x1b[2J\x1b[He\u0301\u0085z")
    expect_screen(t, &vt, "ez\n\n")
}

@(test)
vt_strips_sequences :: proc(t: ^testing.T) {
    vt: Vt
    testing.expect(t, vt_init(&vt, 2, 20))
    defer vt_destroy(&vt)
    feed(&vt, "\x1b[1;31mred\x1b[0m \x1b[38;2;1;2;3mrgb\x1b[38:5:9m!\x1b]0;title\x07")
    feed(&vt, "\x1b]8;;http://x\x1b\\link\x1b]8;;\x1b\\\x1bP1$r\x1b\\\x1b(B\x1b=\x1b[>c\x1b[6n\x1b[?2004h")
    expect_screen(t, &vt, "red rgb!link\n\n")
    feed(&vt, "\r\nab\x1b[3bc")
    expect_screen(t, &vt, "red rgb!link\nabbbbc\n")
}

VT_NOISE := "\x1b[;?0123456789ABCDHJKLMPSTXr@hlbm\x07\x08\n\r\xe6\xbc\xa2\x9c"

@(test)
vt_hostile_input :: proc(t: ^testing.T) {
    vt: Vt
    testing.expect(t, vt_init(&vt, 3, 7))
    defer vt_destroy(&vt)
    // Huge, numerous and malformed parameters, truncated and nested sequences.
    feed(&vt, "\x1b[99999999999999999999;99999999999999999H@")
    expect_cursor(t, &vt, 2, 6)
    feed(&vt, "\x1b[")
    feed(&vt, strings.repeat("1;", 400, context.temp_allocator))
    feed(&vt, "m")
    feed(&vt, "\x1b[999999L\x1b[999999M\x1b[999999@\x1b[999999P\x1b[999999X\x1b[999999S\x1b[999999T")
    feed(&vt, "\x1b[5;2r\x1b[0;0r\x1b[999999b\x1b[?99999;-1h\x1b[1;2;3\x1b[=5;?3h\x1b[1 2 3m")
    feed(&vt, "\x1b]")
    feed(&vt, strings.repeat("x", 100_000, context.temp_allocator))
    feed(&vt, "\x07ok\x1bP")
    feed(&vt, strings.repeat("\x1b", 50, context.temp_allocator))
    feed(&vt, "\\after\x18")
    feed(&vt, "\x1b[12\x18A\x1b#8\x1b[H\x1b[0J\x1b[\x80Z\x1b\x80Y\x1b(\x90y")
    testing.expect(t, vt.row >= 0 && vt.row < vt.rows && vt.col >= 0 && vt.col < vt.cols)
    testing.expect(t, vt.top <= vt.bottom && vt.bottom < vt.rows)

    // Random bytes and resizes must never break the grid or the bounds of the cursor.
    for round in 0..<300 {
        noise: [512]byte
        for &b in noise {
            choice := rand.int_max(10)
            b = VT_NOISE[rand.int_max(len(VT_NOISE))] if choice < 7 else byte(rand.int_max(256))
        }
        vt_feed(&vt, noise[:])
        if round % 37 == 0 { _ = vt_resize(&vt, 1+rand.int_max(40), 1+rand.int_max(90)) }
        testing.expect(t, vt.row >= 0 && vt.row < vt.rows && vt.col >= 0 && vt.col < vt.cols)
        testing.expect(t, vt.top <= vt.bottom && vt.bottom < vt.rows)
    }
    text := vt_screen_text(&vt)
    defer delete(text)
    testing.expect(t, strings.index_byte(text, 0x1B) < 0)
    for r in text { testing.expect(t, r == '\n' || (r >= 0x20 && !(r >= 0x7F && r < 0xA0))) }
    repaint: [dynamic]byte
    defer delete(repaint)
    testing.expect(t, vt_repaint(&vt, &repaint))
}

@(test)
vt_repaint_and_info :: proc(t: ^testing.T) {
    vt: Vt
    testing.expect(t, vt_init(&vt, 3, 5))
    defer vt_destroy(&vt)
    feed(&vt, "\x1b[2;2Hhi\x1b[?25l")
    out: [dynamic]byte
    defer delete(out)
    testing.expect(t, vt_repaint(&vt, &out))
    testing.expect_value(t, string(out[:]), "\x1b[0m\x1b[?25l\x1b[H\x1b[2J\x1b[2;1H hi\x1b[2;4H")
    copy_vt: Vt
    testing.expect(t, vt_init(&copy_vt, 3, 5))
    defer vt_destroy(&copy_vt)
    vt_feed(&copy_vt, out[:])
    expect_screen(t, &copy_vt, "\n hi\n\n")
    info := vt_info(&vt, true, 7)
    testing.expect_value(t, info, [VT_INFO_SIZE]byte{3, 0, 5, 0, 1, 0, 3, 0, VT_INFO_EXITED, 7, 0, 0, 0})
}
