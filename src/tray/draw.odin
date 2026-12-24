package tray

import "core:c"
import "core:fmt"
import "core:math"
import "core:strings"
import s "vendor:sdl3"
import t "vendor:sdl3/ttf"
import eco ".."

Box :: struct {x, y, w, h: int}
Hit :: struct {rect: Box, intent: Intent}
Point :: [2]f32

bg         :: 0x0b1415
card       :: 0x122022
line       :: 0x1e3235
control_bg :: 0x1b2e30
hover_bg   :: 0x294344
menu_bg    :: 0x1f3537
chosen_bg  :: 0x28524a
ink        :: 0xe3efec
muted      :: 0x93a9a8
accent     :: 0x7cebc6
chosen     :: 0x8af0ce
warn       :: 0xe8b873
danger     :: 0xff9c9c
switch_off :: 0x506667

Size :: enum {Small, Body, Title}
font_sizes :: [Size]f32{.Small = 12, .Body = 13, .Title = 17}

// The measures of every page, in points.
HEADER :: 48
ROW :: 40
SUB :: 34    // a row that belongs to the one before
H :: 26      // what is pressed
R :: 7       // its corners
CARD_R :: 10
M :: 16      // around the cards
PAD :: 3     // over the first row of a card and under the last
GAP :: 12    // between cards, and before a word that is not in a button
ICON :: 15
X :: M+12    // where what is in a card starts
L :: X+ICON+9 // and the words after an icon

// A window and what draws in it. Measures are points of the design, not pixels.
Pane :: struct {
    window: ^s.Window,
    renderer: ^s.Renderer,
    engine: ^t.TextEngine,
    fonts: [Size]^t.Font,
    width, height, mx, my: int,
    clip, cover: Box,         // where the page shows, and what an open menu hides of it
    scale, window_scale: f32, // pixels and window units in a point
    base: u32,                // what is under the dimmed parts
    dim, on_top: bool,        // now drawing what takes no clicks, or the menu
    shown: bool,
    hits: [dynamic]Hit,
}

open_pane :: proc(p: ^Pane) -> bool {
    p.engine = t.CreateRendererTextEngine(p.renderer)
    path, sizes := eco.ui_font(), font_sizes
    for &font, size in p.fonts {
        font = t.OpenFont(z(path), sizes[size])
        if font == nil { return false }
        t.SetFontHinting(font, .LIGHT)
    }
    p.mx, p.my, p.base = -1, -1, card
    return p.engine != nil && s.SetRenderDrawBlendMode(p.renderer, {.BLEND})
}

close_pane :: proc(p: ^Pane) {
    for font in p.fonts { if font != nil { t.CloseFont(font) } }
    if p.engine != nil { t.DestroyRendererTextEngine(p.engine) }
    if p.renderer != nil { s.DestroyRenderer(p.renderer) }
    if p.window != nil { s.DestroyWindow(p.window) }
    p^ = {}
}

// SDL window coordinates already include pixel density on macOS and Wayland.
measure :: proc(p: ^Pane) -> bool {
    w, h, pw, ph: i32
    p.window_scale = max(1, s.GetWindowDisplayScale(p.window)/max(1, s.GetWindowPixelDensity(p.window)))
    _ = s.GetWindowSize(p.window, &w, &h)
    _ = s.GetRenderOutputSize(p.renderer, &pw, &ph)
    if w <= 0 || pw <= 0 || h <= 0 || ph <= 0 { return false }
    p.width, p.height = int(math.round(f32(w)/p.window_scale)), int(math.round(f32(h)/p.window_scale))
    if scale := f32(pw)/f32(p.width); scale != p.scale {
        p.scale = scale
        for size, i in font_sizes { _ = t.SetFontSize(p.fonts[i], size*scale) }
    }
    p.hits = make([dynamic]Hit, context.temp_allocator)
    set_clip(p, {0, 0, p.width, p.height})
    return true
}

set_clip :: proc(p: ^Pane, r: Box) {
    p.clip = r
    rect := s.Rect{i32(px(p, r.x)), i32(px(p, r.y)), i32(px(p, r.w)), i32(px(p, r.h))}
    _ = s.SetRenderClipRect(p.renderer, &rect)
}

inside :: proc(r: Box, x, y: int) -> bool { return x >= r.x && x < r.x+r.w && y >= r.y && y < r.y+r.h }
px :: proc(p: ^Pane, n: int) -> f32 { return f32(n)*p.scale }

mix :: proc(a, b: u32, share: f32) -> (color: u32) {
    for shift in ([3]uint{16, 8, 0}) {
        x, y := f32(a>>shift & 255), f32(b>>shift & 255)
        color |= u32(x*share+y*(1-share)+0.5) << shift
    }
    return
}

tone :: proc(p: ^Pane, color: u32) -> u32 { return mix(color, p.base, 0.45) if p.dim else color }

// A convex shape in pixels, with an edge that fades over one of them.
shape :: proc(p: ^Pane, points: []Point, color: u32) {
    n := len(points)
    if n < 3 { return }
    color := tone(p, color)
    fg := s.FColor{f32(color>>16 & 255)/255, f32(color>>8 & 255)/255, f32(color & 255)/255, 1}
    area: f32
    for a, i in points { b := points[(i+1)%n]; area += a.x*b.y-b.x*a.y }
    side: f32 = 0.5 if area > 0 else -0.5
    vertices := make([]s.Vertex, 2*n, context.temp_allocator)
    indices := make([dynamic]i32, 0, 9*n, context.temp_allocator)
    normal :: proc(a, b: Point) -> Point {
        d := b-a
        size := math.sqrt(d.x*d.x+d.y*d.y)
        return {d.y, -d.x}/size if size > 1e-4 else {}
    }
    for q, i in points {
        a, b := normal(points[(i+n-1)%n], q), normal(q, points[(i+1)%n])
        out := (a+b)/max(0.5, 1+a.x*b.x+a.y*b.y)*side
        in_, edge := q-out, q+out
        vertices[2*i] = {position = {in_.x, in_.y}, color = fg}
        vertices[2*i+1] = {position = {edge.x, edge.y}, color = {fg.r, fg.g, fg.b, 0}}
        j, k := i32(2*i), i32(2*((i+1)%n))
        if i >= 2 { append(&indices, 0, i32(2*(i-1)), j) }
        append(&indices, j, j+1, k, k, j+1, k+1)
    }
    _ = s.RenderGeometry(p.renderer, nil, raw_data(vertices), i32(2*n), raw_data(indices), i32(len(indices)))
}

fill :: proc(p: ^Pane, r: Box, color: u32, radius := 0) {
    if r.y+r.h < 0 || r.y > p.height || r.w <= 0 || r.h <= 0 { return }
    x, y, w, h := px(p, r.x), px(p, r.y), px(p, r.w), px(p, r.h)
    if radius == 0 {
        c := tone(p, color)
        _ = s.SetRenderDrawColor(p.renderer, u8(c>>16), u8(c>>8), u8(c), 255)
        rect := s.FRect{x, y, w, h}
        _ = s.RenderFillRect(p.renderer, &rect)
        return
    }
    STEPS :: 10
    points: [4*(STEPS+1)]Point
    rad := min(px(p, radius), w/2, h/2)
    centers := [4]Point{{x+w-rad, y+h-rad}, {x+rad, y+h-rad}, {x+rad, y+rad}, {x+w-rad, y+rad}}
    for center, corner in centers {
        for i in 0..=STEPS {
            angle := (f32(corner)+f32(i)/STEPS)*math.PI/2
            points[corner*(STEPS+1)+i] = center+rad*Point{math.cos(angle), math.sin(angle)}
        }
    }
    shape(p, points[:], color)
}

dot :: proc(p: ^Pane, x, y, r: int, color: u32) { fill(p, {x-r, y-r, 2*r+1, 2*r+1}, color, r+1) }

text_width :: proc(p: ^Pane, label: string, size := Size.Body) -> int {
    if label == "" || p.fonts[size] == nil { return 0 }
    w, h: c.int
    if !t.GetStringSize(p.fonts[size], raw_data(label), c.size_t(len(label)), &w, &h) { return len(label)*8 }
    return int(math.ceil(f32(w)/max(p.scale, 0.1)))
}

// One line, centered in the height of the box and cut to its width.
text :: proc(p: ^Pane, r: Box, label: string, color: u32 = ink, size := Size.Body, center := false) {
    if label == "" || r.w <= 0 || r.y+r.h < 0 || r.y > p.height { return }
    font, value, limit := p.fonts[size], label, i32(math.ceil(px(p, r.w)))
    n: c.size_t
    if t.MeasureString(font, raw_data(value), uint(len(value)), limit, nil, &n) && int(n) < len(value) {
        if !t.MeasureString(font, raw_data(value), uint(len(value)), max(1, limit-i32(px(p, 13))), nil, &n) { return }
        value = fmt.tprintf("%s…", strings.trim_right_space(value[:n]))
    }
    txt := t.CreateText(p.engine, font, raw_data(value), uint(len(value)))
    if txt == nil { return }
    defer t.DestroyText(txt)
    c := tone(p, color)
    _ = t.SetTextColor(txt, u8(c>>16), u8(c>>8), u8(c), 255)
    w, h: i32
    _ = t.GetTextSize(txt, &w, &h)
    x := px(p, r.x)
    if center { x += f32((limit-w)/2) }
    // By the font and not by the letters, so that a line has one baseline.
    _ = t.DrawRendererText(txt, x, px(p, r.y)+f32((i32(px(p, r.h))-t.GetFontHeight(font))/2))
}

// Wrapped text. Returns its height, also without drawing it.
paragraph :: proc(p: ^Pane, x, y, w: int, label: string, color: u32 = muted, size := Size.Body, draw := true) -> int {
    if label == "" || w <= 0 { return 0 }
    font := p.fonts[size]
    // Looser lines only here. The setting would move single-line labels off center.
    skip := t.GetFontLineSkip(font)
    t.SetFontLineSkip(font, skip*6/5)
    defer t.SetFontLineSkip(font, skip)
    txt := t.CreateText(p.engine, font, raw_data(label), uint(len(label)))
    if txt == nil { return 0 }
    defer t.DestroyText(txt)
    _ = t.SetTextWrapWidth(txt, i32(px(p, w)))
    c := tone(p, color)
    _ = t.SetTextColor(txt, u8(c>>16), u8(c>>8), u8(c), 255)
    tw, th: i32
    _ = t.GetTextSize(txt, &tw, &th)
    if draw { _ = t.DrawRendererText(txt, px(p, x), px(p, y)) }
    return int(math.ceil(f32(th)/max(p.scale, 0.1)))
}

// The same, in the middle of a row that is as high as it needs.
wrapped :: proc(p: ^Pane, x, y, w: int, label: string, color: u32) -> int {
    if text_width(p, label) <= w { text(p, {x, y, w, H}, label, color); return H }
    lines := paragraph(p, x, y, w, label, draw = false)
    row := max(H, lines)
    _ = paragraph(p, x, y+(row-lines)/2, w, label, color)
    return row
}

// Takes clicks on the part of the box that shows. True while the mouse is on it.
hit_area :: proc(p: ^Pane, r: Box, intent: Intent) -> bool {
    if p.dim || intent.kind == .None { return false }
    y := max(r.y, p.clip.y)
    part := Box{r.x, y, r.w, min(r.y+r.h, p.clip.y+p.clip.h)-y}
    if part.h <= 0 { return false }
    append(&p.hits, Hit{part, intent})
    return inside(part, p.mx, p.my) && (p.on_top || !inside(p.cover, p.mx, p.my))
}

// What is on top takes the click.
hit_at :: proc(p: ^Pane, x, y: int) -> (Hit, bool) {
    #reverse for hit in p.hits { if inside(hit.rect, x, y) { return hit, true } }
    return {}, false
}

Style :: enum {Normal, Primary, Danger, Quiet}

// What is small to see is easier to hit.
grow :: proc(r: Box) -> Box { return {r.x, r.y-3, r.w, r.h+6} }

button :: proc(p: ^Pane, r: Box, label: string, intent: Intent, style := Style.Normal, glyph := Glyph.None) {
    hover := hit_area(p, grow(r), intent)
    fg: u32 = ink
    switch style {
    case .Normal:
        under: u32 = hover_bg if hover else control_bg
        if p.base == POPUP_BG { under = mix(ink, POPUP_BG, 0.2 if hover else 0.11) } // the popup is lighter than a card
        fill(p, r, under, R)
    case .Primary: fill(p, r, 0x90ffdf if hover else accent, R); fg = bg
    case .Danger: fg = 0xffc4c4 if hover else danger
    case .Quiet: fg = ink if hover else muted
    }
    x := r.x+(r.w-text_width(p, label)-(ICON+5 if glyph != .None else 0))/2
    if glyph != .None { icon(p, glyph, x, r.y+r.h/2, fg); x += ICON+5 }
    text(p, {x, r.y, r.x+r.w-x, r.h}, label, fg)
}

button_width :: proc(p: ^Pane, label: string, style := Style.Normal, glyph := Glyph.None) -> int {
    return text_width(p, label)+(ICON+5 if glyph != .None else 0)+(20 if style < .Danger else 12)
}

// Buttons of a row go from its right edge to the left. y is the middle of the row.
button_left :: proc(p: ^Pane, right: ^int, y: int, label: string, intent: Intent, style := Style.Normal, glyph := Glyph.None) {
    w := button_width(p, label, style, glyph)
    right^ -= w
    button(p, {right^, y-H/2, w, H}, label, intent, style, glyph)
    right^ -= 8
}

note_left :: proc(p: ^Pane, right: ^int, y: int, label: string, color: u32 = warn) {
    if label == "" { return }
    w := text_width(p, label, .Small)
    text(p, {right^-w-2, y-10, w+2, 20}, label, color, .Small)
    right^ -= w+GAP
}

// A question in the place of the button that opened it. Cancel is where that click was, at least as wide.
// The answer that destroys goes to its left, and neither takes clicks at once.
ask_left :: proc(a: ^App, right: ^int, y, first: int, yes: string, intent: Intent, other := "", other_intent := Intent{}) {
    a.dim = a.confirm_since != 0
    w := max(first, button_width(a, "Cancel"))
    right^ -= w
    button(a, {right^, y-H/2, w, H}, "Cancel", {kind = .Cancel})
    right^ -= 8
    if other != "" { button_left(a, right, y, other, other_intent) }
    button_left(a, right, y, yes, intent, .Danger)
    a.dim = false
}

// Puts something on the clipboard. For a moment a tick says so in place of the words.
copy_left :: proc(a: ^App, right: ^int, y: int, label, value: string, intent: Intent) {
    if a.copied != value { button_left(a, right, y, label, intent); return }
    w := button_width(a, label)
    right^ -= w
    r := Box{right^, y-H/2, w, H}
    _ = hit_area(a, grow(r), intent)
    fill(a, r, control_bg, R)
    icon(a, .Tick, right^+(w-ICON)/2, y, accent)
    right^ -= 8
}

cross_left :: proc(p: ^Pane, right: ^int, y: int, intent: Intent) {
    // The icon ends where everything else does.
    hover := hit_area(p, {right^-ICON-6, y-15, ICON+12, 30}, intent)
    icon(p, .Cross, right^-ICON+3, y, danger if hover else muted)
    right^ -= ICON+GAP
}

SEG_PAD :: 9
segment_width :: proc(p: ^Pane, labels: []string) -> (w: int) {
    for label in labels { w += text_width(p, label, .Small)+2*SEG_PAD }
    return w+6
}

// `zero` is the first choice when it means nothing at all.
segment_left :: proc(p: ^Pane, right: ^int, y: int, labels: []string, selected: int, intent: Intent, zero := false) {
    right^ -= segment_width(p, labels)
    fill(p, {right^, y-H/2, segment_width(p, labels), H}, control_bg, R)
    x := right^+3
    for label, i in labels {
        part, intent := Box{x, y-H/2+3, text_width(p, label, .Small)+2*SEG_PAD, H-6}, intent
        intent.index = i
        hover := hit_area(p, {part.x, y-H/2-2, part.w, H+4}, intent)
        neutral := zero && i == 0
        if i == selected { fill(p, part, hover_bg if neutral else chosen_bg, R-2) }
        fg: u32 = 0xa1b7b6
        if i == selected { fg = ink if neutral else chosen } else if hover { fg = ink }
        text(p, part, label, fg, .Small, true)
        x += part.w
    }
    right^ -= GAP
}

// Levels that include the ones before fill from the left. One that is held without those before it stands alone.
LEVEL_W :: 58
LEVEL_TIME :: 160 // ms
Slide :: struct {from, to: f32, since: u64}

level_left :: proc(a: ^App, right: ^int, y: int, id: string, mask: u8, intent: Intent) {
    right^ -= 3*LEVEL_W
    x := right^
    fill(a, {x, y-H/2, 3*LEVEL_W, H}, control_bg, R)
    held := [3]bool{mask & eco.CAP_READ != 0, mask & eco.CAP_WRITE != 0, mask & eco.CAP_RUN != 0}
    n := 0
    for n < 3 && held[n] { n += 1 }
    if id not_in a.slides { a.slides[strings.clone(id)] = {to = f32(n)} }
    slide, now := &a.slides[id], s.GetTicks()
    at :: proc(v: Slide, now: u64) -> f32 {
        left := 1-min(1, f32(now-v.since)/LEVEL_TIME)
        return v.to+(v.from-v.to)*left*left
    }
    if slide.to != f32(n) { slide^ = {at(slide^, now), f32(n), now} }
    full := at(slide^, now)
    if now-slide.since < LEVEL_TIME { a.dirty = true }
    fill(a, {x, y-H/2, int(full*LEVEL_W+0.5), H}, chosen_bg, R)
    labels := folder_labels
    for label, i in labels {
        part, intent, on := Box{x+i*LEVEL_W, y-H/2, LEVEL_W, H}, intent, clamp(full-f32(i), 0, 1)
        intent.index = i
        hover := hit_area(a, {part.x, part.y-2, part.w, part.h+4}, intent)
        if i >= n && held[i] { fill(a, part, chosen_bg, R); on = 1 }
        text(a, part, label, mix(chosen, ink if hover else 0xa1b7b6, on), .Small, true)
    }
    right^ -= GAP
}

toggle_left :: proc(p: ^Pane, right: ^int, y: int, on: bool) {
    fill(p, {right^-30, y-9, 30, 18}, accent if on else switch_off, 9)
    fill(p, {right^-(15 if on else 27), y-6, 12, 12}, bg if on else ink, 6)
    right^ -= 30+GAP
}

field :: proc(a: ^App, r: Box, target: ^string, hint: string, enter := Intent{}) {
    _ = hit_area(a, grow(r), {kind = .Edit, field = target})
    focused := a.focus == target
    if focused { a.enter = enter }
    fill(a, r, accent if focused else hover_bg, R)
    fill(a, {r.x+1, r.y+1, r.w-2, r.h-2}, 0x24423f if focused && a.selected else bg, R-1)
    value := target^
    inner := Box{r.x+9, r.y, r.w-18, r.h}
    if focused && !a.selected {
        // The end is what is being written.
        for text_width(a, value) > inner.w-4 { value = value[1:]; for value != "" && value[0]&0xc0 == 0x80 { value = value[1:] } }
        fill(a, {inner.x+text_width(a, value)+1, r.y+6, 1, r.h-12}, accent)
    }
    if value == "" { inner.x += 3 }
    text(a, inner, value if value != "" else hint, ink if value != "" else 0x6d8382)
}

rule :: proc(p: ^Pane, y: int) { fill(p, {X, y, p.width-2*X, 1}, line) }

// A row of a card. The caller adds what goes on the right.
row :: proc(p: ^Pane, y, h: int, glyph: Glyph, label: string, on := true, right := 0, first := false) {
    if !first { rule(p, y) }
    icon(p, glyph, X, y+h/2, accent if on else muted)
    text(p, {L, y, (right if right != 0 else p.width-X)-L, h}, label, ink if on else muted)
}

switch_row :: proc(p: ^Pane, y: int, glyph: Glyph, label: string, on: bool, intent: Intent, note := "", first := false) {
    _ = hit_area(p, {M, y, p.width-2*M, ROW}, intent)
    right := p.width-X
    toggle_left(p, &right, y+ROW/2, on)
    note_left(p, &right, y+ROW/2, note)
    row(p, y, ROW, glyph, label, on, right, first)
}
