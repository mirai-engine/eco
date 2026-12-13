package eco

import "core:mem"
import "core:unicode/utf8"

// A screen model for PTY jobs: enough of xterm to answer "what is on the screen now" in plain text
// and to repaint an attaching terminal. Colors and attributes are parsed and discarded.
VT_MAX_ROWS :: 500
VT_MAX_COLS :: 1000
VT_MAX_PARAMS :: 16
VT_PARAM_MAX :: 99_999
// Right half of a double-width character.
VT_WIDE_TAIL :: rune(-1)
VT_INFO_SIZE :: 13
VT_INFO_VISIBLE :: 1
VT_INFO_ALTERNATE :: 2
VT_INFO_EXITED :: 4

Vt_State :: enum u8 { Ground, Escape, Escape_Intermediate, Csi, Osc, Osc_Escape, String, String_Escape }

Vt_Cursor :: struct {
    row, col: int,
    origin: bool,
}

Vt :: struct {
    rows, cols: int,
    // Both screens in one allocation: primary first, then alternate.
    cells: []rune,
    alternate: bool,
    row, col: int,
    wrap_pending, cursor_hidden, no_autowrap, origin: bool,
    // DECSC/DECRC and the cursor saved by mode 1049, kept apart so a program using both is not confused.
    saved, alternate_saved: Vt_Cursor,
    top, bottom: int,
    last: rune,
    state: Vt_State,
    params: [VT_MAX_PARAMS]int,
    param_count: int,
    private, intermediate: byte,
    invalid: bool,
    // Pending UTF-8 sequence: code point so far, continuation bytes still needed and the minimum value.
    code: rune,
    need: int,
    least: rune,
    allocator: mem.Allocator,
}

vt_init :: proc(vt: ^Vt, rows, cols: int, allocator := context.allocator) -> bool {
    vt^ = {allocator = allocator}
    return vt_resize(vt, rows, cols)
}

vt_destroy :: proc(vt: ^Vt) {
    if vt.cells != nil { delete(vt.cells, vt.allocator) }
    vt.cells = nil
    vt.rows, vt.cols = 0, 0
}

vt_grid :: proc(vt: ^Vt) -> []rune {
    size := vt.rows*vt.cols
    return vt.cells[size:] if vt.alternate else vt.cells[:size]
}

vt_line :: proc(vt: ^Vt, row: int) -> []rune {
    grid := vt_grid(vt)
    return grid[row*vt.cols:(row+1)*vt.cols]
}

vt_blank :: proc(cells: []rune) {
    for &cell in cells { cell = ' ' }
}

// Keeps the content around the cursor visible, as terminals do when a window shrinks.
vt_resize :: proc(vt: ^Vt, rows, cols: int) -> bool {
    if rows < 1 || cols < 1 || rows > VT_MAX_ROWS || cols > VT_MAX_COLS { return false }
    if rows == vt.rows && cols == vt.cols && vt.cells != nil { return true }
    size := rows*cols
    cells, err := make([]rune, 2*size, vt.allocator)
    if err != nil { return false }
    vt_blank(cells)
    old_size := vt.rows*vt.cols
    shifts: [2]int
    for screen in 0..<2 {
        if vt.cells == nil { break }
        active := (screen == 1) == vt.alternate
        cursor := vt.row if active else (vt.alternate_saved.row if vt.alternate else 0)
        shift := max(0, cursor-(rows-1))
        shifts[screen] = shift
        source := vt.cells[screen*old_size:(screen+1)*old_size]
        target := cells[screen*size:(screen+1)*size]
        width := min(cols, vt.cols)
        for row in 0..<min(vt.rows-shift, rows) {
            from := (row+shift)*vt.cols
            copy(target[row*cols:row*cols+width], source[from:from+width])
        }
    }
    if vt.cells != nil { delete(vt.cells, vt.allocator) }
    active_shift := shifts[1] if vt.alternate else shifts[0]
    vt.cells, vt.rows, vt.cols = cells, rows, cols
    vt.row = clamp(vt.row-active_shift, 0, rows-1)
    vt.col = clamp(vt.col, 0, cols-1)
    vt.wrap_pending = false
    vt.top, vt.bottom = 0, rows-1
    for cursor in ([]^Vt_Cursor{&vt.saved, &vt.alternate_saved}) {
        cursor.row = clamp(cursor.row, 0, rows-1)
        cursor.col = clamp(cursor.col, 0, cols-1)
    }
    if vt.alternate { vt.alternate_saved.row = clamp(vt.alternate_saved.row-shifts[0], 0, rows-1) }
    return true
}

vt_feed :: proc(vt: ^Vt, data: []byte) {
    if vt.cells == nil { return }
    for b in data { vt_byte(vt, b) }
}

vt_byte :: proc(vt: ^Vt, b: byte) {
    // A sequence interrupted by anything other than a continuation byte is one invalid character.
    if vt.need > 0 && (b < 0x80 || b >= 0xC0) {
        vt.need = 0
        vt_print(vt, utf8.RUNE_ERROR)
    }
    if b == 0x18 || b == 0x1A {
        vt.state = .Ground
        return
    }
    if b == 0x1B && vt.state != .Osc && vt.state != .String {
        vt_escape(vt)
        return
    }
    switch vt.state {
    case .Ground:
        vt_ground(vt, b)
    case .Escape:
        vt_escape_byte(vt, b)
    case .Escape_Intermediate:
        if b < 0x20 {
            vt_control(vt, b)
        } else if b < 0x30 {
            vt.intermediate = b
        } else if b < 0x7F {
            if vt.intermediate == '#' && b == '8' { vt_align(vt) }
            vt.state = .Ground
        } else if b >= 0x80 {
            vt.state = .Ground
        }
    case .Csi:
        vt_csi_byte(vt, b)
    case .Osc, .String:
        if b == 0x1B {
            vt.state = .Osc_Escape if vt.state == .Osc else .String_Escape
        } else if b == 0x07 && vt.state == .Osc {
            vt.state = .Ground
        }
    case .Osc_Escape, .String_Escape:
        // ESC \ ends the string; any other ESC begins a new sequence.
        if b == '\\' {
            vt.state = .Ground
        } else {
            vt_escape(vt)
            vt_escape_byte(vt, b)
        }
    }
}

vt_escape :: proc(vt: ^Vt) {
    vt.state = .Escape
    vt.intermediate = 0
}

vt_ground :: proc(vt: ^Vt, b: byte) {
    switch {
    case b < 0x20:
        vt_control(vt, b)
    case b < 0x7F:
        vt_print(vt, rune(b))
    case b == 0x7F:
    case b < 0xC0:
        if vt.need == 0 {
            vt_print(vt, utf8.RUNE_ERROR)
            return
        }
        vt.code = vt.code << 6 | rune(b & 0x3F)
        vt.need -= 1
        if vt.need == 0 {
            invalid := vt.code < vt.least || vt.code > utf8.MAX_RUNE ||
                       (vt.code >= 0xD800 && vt.code <= 0xDFFF)
            vt_print(vt, utf8.RUNE_ERROR if invalid else vt.code)
        }
    case b >= 0xC2 && b <= 0xDF:
        vt.code, vt.need, vt.least = rune(b & 0x1F), 1, 0x80
    case b >= 0xE0 && b <= 0xEF:
        vt.code, vt.need, vt.least = rune(b & 0x0F), 2, 0x800
    case b >= 0xF0 && b <= 0xF4:
        vt.code, vt.need, vt.least = rune(b & 0x07), 3, 0x10000
    case:
        vt_print(vt, utf8.RUNE_ERROR)
    }
}

vt_escape_byte :: proc(vt: ^Vt, b: byte) {
    if b < 0x20 {
        vt_control(vt, b)
        return
    }
    if b < 0x30 {
        vt.intermediate = b
        vt.state = .Escape_Intermediate
        return
    }
    vt.state = .Ground
    switch b {
    case '[':
        vt.state = .Csi
        vt.params = {}
        vt.param_count = 0
        vt.private, vt.intermediate = 0, 0
        vt.invalid = false
    case ']':
        vt.state = .Osc
    case 'P', 'X', '^', '_':
        vt.state = .String
    case '7':
        vt.saved = {vt.row, vt.col, vt.origin}
    case '8':
        vt_restore(vt, vt.saved)
    case 'D':
        vt_index(vt)
    case 'E':
        vt.col = 0
        vt_index(vt)
    case 'M':
        vt_reverse_index(vt)
    case 'c':
        vt_reset(vt)
    }
}

vt_csi_byte :: proc(vt: ^Vt, b: byte) {
    switch {
    case b < 0x20:
        vt_control(vt, b)
    case b >= '0' && b <= '9':
        if vt.intermediate != 0 { vt.invalid = true }
        if vt.param_count == 0 { vt.param_count = 1 }
        value := &vt.params[vt.param_count-1]
        value^ = min(value^*10+int(b-'0'), VT_PARAM_MAX)
    case b == ';' || b == ':':
        if vt.intermediate != 0 { vt.invalid = true }
        if vt.param_count == 0 { vt.param_count = 1 }
        // Extra parameters are dropped; the ones kept are still honored.
        if vt.param_count < VT_MAX_PARAMS {
            vt.param_count += 1
            vt.params[vt.param_count-1] = 0
        }
    case b >= 0x3C && b <= 0x3F:
        if vt.param_count == 0 && vt.private == 0 && vt.intermediate == 0 {
            vt.private = b
        } else {
            vt.invalid = true
        }
    case b < 0x30:
        vt.intermediate = b
    case b < 0x40:
        vt.invalid = true
    case b < 0x7F:
        vt.state = .Ground
        if !vt.invalid { vt_dispatch(vt, b) }
    case b == 0x7F:
    case:
        vt.state = .Ground
    }
}

vt_param :: proc(vt: ^Vt, index, fallback: int) -> int {
    if index >= vt.param_count || vt.params[index] == 0 { return fallback }
    return vt.params[index]
}

vt_dispatch :: proc(vt: ^Vt, final: byte) {
    if vt.intermediate != 0 {
        if vt.intermediate == '!' && final == 'p' && vt.private == 0 { vt_soft_reset(vt) }
        return
    }
    if vt.private == '?' {
        if final == 'h' || final == 'l' {
            for i in 0..<max(vt.param_count, 1) { vt_mode(vt, vt.params[i], final == 'h') }
        }
        return
    }
    if vt.private != 0 { return }
    n := vt_param(vt, 0, 1)
    vt.wrap_pending = false
    switch final {
    case 'A':
        vt.row = max(vt.row-n, vt.top if vt.row >= vt.top else 0)
    case 'B', 'e':
        vt.row = min(vt.row+n, vt.bottom if vt.row <= vt.bottom else vt.rows-1)
    case 'C', 'a':
        vt.col = min(vt.col+n, vt.cols-1)
    case 'D':
        vt.col = max(vt.col-n, 0)
    case 'E':
        vt.row = min(vt.row+n, vt.bottom if vt.row <= vt.bottom else vt.rows-1)
        vt.col = 0
    case 'F':
        vt.row = max(vt.row-n, vt.top if vt.row >= vt.top else 0)
        vt.col = 0
    case 'G', '`':
        vt.col = clamp(n-1, 0, vt.cols-1)
    case 'd':
        vt_move(vt, n-1, vt.col)
    case 'H', 'f':
        vt_move(vt, n-1, vt_param(vt, 1, 1)-1)
    case 'J':
        vt_erase_display(vt, vt_param(vt, 0, 0))
    case 'K':
        vt_erase_line(vt, vt_param(vt, 0, 0))
    case 'L':
        if vt.row >= vt.top && vt.row <= vt.bottom {
            vt_scroll_down(vt, vt.row, vt.bottom, n)
            vt.col = 0
        }
    case 'M':
        if vt.row >= vt.top && vt.row <= vt.bottom {
            vt_scroll_up(vt, vt.row, vt.bottom, n)
            vt.col = 0
        }
    case '@':
        line := vt_line(vt, vt.row)
        n := min(n, vt.cols-vt.col)
        for col := vt.cols-1; col >= vt.col+n; col -= 1 { line[col] = line[col-n] }
        vt_blank(line[vt.col:vt.col+n])
    case 'P':
        line := vt_line(vt, vt.row)
        n := min(n, vt.cols-vt.col)
        copy(line[vt.col:], line[vt.col+n:])
        vt_blank(line[vt.cols-n:])
    case 'X':
        line := vt_line(vt, vt.row)
        vt_blank(line[vt.col:min(vt.col+n, vt.cols)])
    case 'S':
        vt_scroll_up(vt, vt.top, vt.bottom, n)
    case 'T':
        vt_scroll_down(vt, vt.top, vt.bottom, n)
    case 'b':
        if vt.last != 0 {
            for _ in 0..<min(n, vt.rows*vt.cols) { vt_print(vt, vt.last) }
        }
    case 'r':
        top := vt_param(vt, 0, 1)-1
        bottom := min(vt_param(vt, 1, vt.rows), vt.rows)-1
        if top < bottom {
            vt.top, vt.bottom = top, bottom
            vt_move(vt, 0, 0)
        }
    case 's':
        if vt.param_count == 0 { vt.saved = {vt.row, vt.col, vt.origin} }
    case 'u':
        if vt.param_count == 0 { vt_restore(vt, vt.saved) }
    }
}

vt_mode :: proc(vt: ^Vt, mode: int, on: bool) {
    switch mode {
    case 6:
        vt.origin = on
        vt_move(vt, 0, 0)
    case 7:
        vt.no_autowrap = !on
        if !on { vt.wrap_pending = false }
    case 25:
        vt.cursor_hidden = !on
    case 47, 1047:
        if !on && mode == 1047 && vt.alternate { vt_blank(vt_grid(vt)) }
        vt_switch(vt, on)
    case 1048:
        if on { vt.saved = {vt.row, vt.col, vt.origin} } else { vt_restore(vt, vt.saved) }
    case 1049:
        if on == vt.alternate { return }
        if on {
            vt.alternate_saved = {vt.row, vt.col, vt.origin}
            vt_switch(vt, true)
            vt_blank(vt_grid(vt))
        } else {
            vt_switch(vt, false)
            vt_restore(vt, vt.alternate_saved)
        }
    }
}

vt_switch :: proc(vt: ^Vt, alternate: bool) {
    vt.alternate = alternate
    vt.wrap_pending = false
}

vt_restore :: proc(vt: ^Vt, cursor: Vt_Cursor) {
    vt.origin = cursor.origin
    vt.row = clamp(cursor.row, 0, vt.rows-1)
    vt.col = clamp(cursor.col, 0, vt.cols-1)
    vt.wrap_pending = false
}

// Rows are relative to the scroll region in origin mode.
vt_move :: proc(vt: ^Vt, row, col: int) {
    if vt.origin {
        vt.row = clamp(vt.top+row, vt.top, vt.bottom)
    } else {
        vt.row = clamp(row, 0, vt.rows-1)
    }
    vt.col = clamp(col, 0, vt.cols-1)
    vt.wrap_pending = false
}

vt_soft_reset :: proc(vt: ^Vt) {
    vt.cursor_hidden, vt.no_autowrap, vt.origin, vt.wrap_pending = false, false, false, false
    vt.top, vt.bottom = 0, vt.rows-1
    vt.saved = {}
}

vt_reset :: proc(vt: ^Vt) {
    vt_blank(vt.cells)
    vt.alternate = false
    vt.row, vt.col, vt.last = 0, 0, 0
    vt.alternate_saved = {}
    vt_soft_reset(vt)
}

vt_align :: proc(vt: ^Vt) {
    for &cell in vt_grid(vt) { cell = 'E' }
    vt.top, vt.bottom = 0, vt.rows-1
    vt_move(vt, 0, 0)
}

vt_control :: proc(vt: ^Vt, b: byte) {
    switch b {
    case 0x08:
        vt.wrap_pending = false
        if vt.col > 0 { vt.col -= 1 }
    case 0x09:
        vt.wrap_pending = false
        vt.col = min((vt.col/8+1)*8, vt.cols-1)
    case 0x0A, 0x0B, 0x0C:
        vt_index(vt)
    case 0x0D:
        vt.col = 0
        vt.wrap_pending = false
    }
}

vt_index :: proc(vt: ^Vt) {
    vt.wrap_pending = false
    if vt.row == vt.bottom {
        vt_scroll_up(vt, vt.top, vt.bottom, 1)
    } else if vt.row < vt.rows-1 {
        vt.row += 1
    }
}

vt_reverse_index :: proc(vt: ^Vt) {
    vt.wrap_pending = false
    if vt.row == vt.top {
        vt_scroll_down(vt, vt.top, vt.bottom, 1)
    } else if vt.row > 0 {
        vt.row -= 1
    }
}

vt_scroll_up :: proc(vt: ^Vt, top, bottom, count: int) {
    n := min(count, bottom-top+1)
    for row in top..=bottom-n { copy(vt_line(vt, row), vt_line(vt, row+n)) }
    for row in bottom-n+1..=bottom { vt_blank(vt_line(vt, row)) }
}

vt_scroll_down :: proc(vt: ^Vt, top, bottom, count: int) {
    n := min(count, bottom-top+1)
    for row := bottom; row >= top+n; row -= 1 { copy(vt_line(vt, row), vt_line(vt, row-n)) }
    for row in top..<top+n { vt_blank(vt_line(vt, row)) }
}

vt_erase_display :: proc(vt: ^Vt, mode: int) {
    switch mode {
    case 0:
        vt_erase_line(vt, 0)
        for row in vt.row+1..<vt.rows { vt_blank(vt_line(vt, row)) }
    case 1:
        for row in 0..<vt.row { vt_blank(vt_line(vt, row)) }
        vt_erase_line(vt, 1)
    case 2:
        vt_blank(vt_grid(vt))
    }
}

vt_erase_line :: proc(vt: ^Vt, mode: int) {
    line := vt_line(vt, vt.row)
    switch mode {
    case 0: vt_blank(line[vt.col:])
    case 1: vt_blank(line[:vt.col+1])
    case 2: vt_blank(line)
    }
}

vt_print :: proc(vt: ^Vt, r: rune) {
    if r < 0x20 || (r >= 0x7F && r < 0xA0) { return }
    width := vt_rune_width(r)
    if width == 0 { return }
    r := r
    if width == 2 && vt.cols < 2 { r, width = utf8.RUNE_ERROR, 1 }
    if vt.wrap_pending {
        vt.col = 0
        vt_index(vt)
    }
    if width == 2 && vt.col == vt.cols-1 {
        if vt.no_autowrap {
            vt.col -= 1
        } else {
            vt_put(vt, vt.col, ' ')
            vt.col = 0
            vt_index(vt)
        }
    }
    vt_put(vt, vt.col, r)
    if width == 2 { vt_put(vt, vt.col+1, VT_WIDE_TAIL) }
    vt.last = r
    if vt.col+width >= vt.cols {
        vt.col = vt.cols-1
        vt.wrap_pending = !vt.no_autowrap
    } else {
        vt.col += width
    }
}

// Overwriting either half of a double-width character blanks the other half.
vt_put :: proc(vt: ^Vt, col: int, r: rune) {
    line := vt_line(vt, vt.row)
    if r != VT_WIDE_TAIL && line[col] == VT_WIDE_TAIL && col > 0 { line[col-1] = ' ' }
    if col+1 < vt.cols && line[col+1] == VT_WIDE_TAIL { line[col+1] = ' ' }
    line[col] = r
}

VT_ZERO_WIDTH := [?][2]rune{
    {0x0300, 0x036F}, {0x0483, 0x0489}, {0x0591, 0x05BD}, {0x0610, 0x061A}, {0x064B, 0x065F},
    {0x1AB0, 0x1AFF}, {0x1DC0, 0x1DFF}, {0x200B, 0x200F}, {0x2028, 0x202E}, {0x2060, 0x2064},
    {0x20D0, 0x20FF}, {0xFE00, 0xFE0F}, {0xFE20, 0xFE2F}, {0xFEFF, 0xFEFF}, {0xE0000, 0xE01EF},
}

VT_DOUBLE_WIDTH := [?][2]rune{
    {0x1100, 0x115F}, {0x231A, 0x231B}, {0x2329, 0x232A}, {0x23E9, 0x23EC}, {0x23F0, 0x23F0},
    {0x23F3, 0x23F3}, {0x25FD, 0x25FE}, {0x2614, 0x2615}, {0x2648, 0x2653}, {0x267F, 0x267F},
    {0x2693, 0x2693}, {0x26A1, 0x26A1}, {0x26AA, 0x26AB}, {0x26BD, 0x26BE}, {0x26C4, 0x26C5},
    {0x26CE, 0x26CE}, {0x26D4, 0x26D4}, {0x26EA, 0x26EA}, {0x26F2, 0x26F3}, {0x26F5, 0x26F5},
    {0x26FA, 0x26FA}, {0x26FD, 0x26FD}, {0x2705, 0x2705}, {0x270A, 0x270B}, {0x2728, 0x2728},
    {0x274C, 0x274C}, {0x274E, 0x274E}, {0x2753, 0x2755}, {0x2757, 0x2757}, {0x2795, 0x2797},
    {0x27B0, 0x27B0}, {0x27BF, 0x27BF}, {0x2B1B, 0x2B1C}, {0x2B50, 0x2B50}, {0x2B55, 0x2B55},
    {0x2E80, 0x303E}, {0x3041, 0x33FF}, {0x3400, 0x4DBF}, {0x4E00, 0x9FFF}, {0xA000, 0xA4CF},
    {0xA960, 0xA97F}, {0xAC00, 0xD7A3}, {0xF900, 0xFAFF}, {0xFE10, 0xFE19}, {0xFE30, 0xFE6F},
    {0xFF00, 0xFF60}, {0xFFE0, 0xFFE6}, {0x16FE0, 0x18CFF}, {0x1B000, 0x1B2FF}, {0x1F004, 0x1F004},
    {0x1F0CF, 0x1F0CF}, {0x1F18E, 0x1F18E}, {0x1F191, 0x1F19A}, {0x1F200, 0x1F2FF},
    {0x1F300, 0x1F64F}, {0x1F680, 0x1F6FF}, {0x1F7E0, 0x1F7EB}, {0x1F90C, 0x1F9FF},
    {0x1FA70, 0x1FAFF}, {0x20000, 0x3FFFD},
}

vt_rune_width :: proc(r: rune) -> int {
    if r < 0x0300 { return 1 }
    for span in VT_ZERO_WIDTH { if r >= span[0] && r <= span[1] { return 0 } }
    for span in VT_DOUBLE_WIDTH { if r >= span[0] && r <= span[1] { return 2 } }
    return 1
}

// One row as UTF-8 without trailing blanks.
vt_append_row :: proc(vt: ^Vt, row: int, out: ^[dynamic]byte) -> bool {
    line := vt_line(vt, row)
    end := len(line)
    for end > 0 && (line[end-1] == ' ' || line[end-1] == VT_WIDE_TAIL) { end -= 1 }
    for r in line[:end] {
        if r == VT_WIDE_TAIL { continue }
        bytes, size := utf8.encode_rune(r)
        if _, err := append(out, ..bytes[:size]); err != nil { return false }
    }
    return true
}

vt_text :: proc(vt: ^Vt, out: ^[dynamic]byte) -> bool {
    for row in 0..<vt.rows {
        if !vt_append_row(vt, row, out) { return false }
        if _, err := append(out, '\n'); err != nil { return false }
    }
    return true
}

vt_info :: proc(vt: ^Vt, exited: bool, code: u32) -> (info: [VT_INFO_SIZE]byte) {
    encode_size(info[0:4], u16(vt.rows), u16(vt.cols))
    encode_size(info[4:8], u16(vt.row), u16(vt.col))
    if !vt.cursor_hidden { info[8] |= VT_INFO_VISIBLE }
    if vt.alternate { info[8] |= VT_INFO_ALTERNATE }
    if exited { info[8] |= VT_INFO_EXITED }
    put_u32(info[9:], code)
    return
}

// Plain text plus cursor placement, for a terminal of the same size that attaches mid-session.
vt_repaint :: proc(vt: ^Vt, out: ^[dynamic]byte) -> bool {
    buffer: [32]byte
    if _, err := append(out, "\x1b[0m\x1b[?25l\x1b[H\x1b[2J"); err != nil { return false }
    for row in 0..<vt.rows {
        mark := len(out)
        if _, err := append(out, vt_cup(buffer[:], row, 0)); err != nil { return false }
        before := len(out)
        if !vt_append_row(vt, row, out) { return false }
        if len(out) == before { resize(out, mark) }
    }
    if _, err := append(out, vt_cup(buffer[:], vt.row, vt.col)); err != nil { return false }
    if !vt.cursor_hidden {
        if _, err := append(out, "\x1b[?25h"); err != nil { return false }
    }
    return true
}

vt_cup :: proc(buffer: []byte, row, col: int) -> string {
    n := copy(buffer, "\x1b[")
    n += vt_decimal(buffer[n:], row+1)
    buffer[n] = ';'
    n += 1
    n += vt_decimal(buffer[n:], col+1)
    buffer[n] = 'H'
    return string(buffer[:n+1])
}

vt_decimal :: proc(buffer: []byte, value: int) -> int {
    digits: [20]byte
    n := 0
    for v := value; n == 0 || v > 0; v /= 10 {
        digits[n] = byte('0'+v%10)
        n += 1
    }
    for i in 0..<n { buffer[i] = digits[n-1-i] }
    return n
}
