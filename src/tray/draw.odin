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
warn_bg    :: 0x2c281f
danger     :: 0xff9c9c
switch_off :: 0x506667

Size :: enum {Small, Body, Large, Title}
font_sizes :: [Size]f32{.Small = 13, .Body = 15, .Large = 17, .Title = 23}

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

button :: proc(p: ^Pane, r: Box, label: string, intent: Intent, style := Style.Normal, glyph := Glyph.None) {
    hover := hit_area(p, r, intent)
    fg: u32 = ink
    switch style {
    case .Normal: fill(p, r, hover_bg if hover else control_bg, 9)
    case .Primary: fill(p, r, 0x90ffdf if hover else accent, 9); fg = bg
    case .Danger: fg = 0xffc4c4 if hover else danger
    case .Quiet: fg = ink if hover else muted
    }
    x := r.x+(r.w-text_width(p, label)-(24 if glyph != .None else 0))/2
    if glyph != .None { icon(p, glyph, x, r.y+r.h/2, fg); x += 24 }
    text(p, {x, r.y, r.x+r.w-x, r.h}, label, fg)
}

button_width :: proc(p: ^Pane, label: string, style := Style.Normal, glyph := Glyph.None) -> int {
    return text_width(p, label)+(24 if glyph != .None else 0)+(30 if style < .Danger else 12)
}

// Buttons of a row go from its right edge to the left. y is the middle of the row.
button_left :: proc(p: ^Pane, right: ^int, y: int, label: string, intent: Intent, style := Style.Normal, glyph := Glyph.None) {
    w := button_width(p, label, style, glyph)
    right^ -= w
    button(p, {right^, y-17, w, 34}, label, intent, style, glyph)
    right^ -= 10
}

note_left :: proc(p: ^Pane, right: ^int, y: int, label: string, color: u32 = warn) {
    if label == "" { return }
    w := text_width(p, label, .Small)
    text(p, {right^-w-2, y-12, w+2, 24}, label, color, .Small)
    right^ -= w+14
}

cross_left :: proc(p: ^Pane, right: ^int, y: int, intent: Intent) {
    r := Box{right^-29, y-15, 30, 30}
    hover := hit_area(p, r, intent)
    icon(p, .Cross, r.x+7, y, danger if hover else muted)
    right^ -= 41
}

SEG_PAD :: 11
segment_width :: proc(p: ^Pane, labels: []string) -> (w: int) {
    for label in labels { w += text_width(p, label, .Small)+2*SEG_PAD }
    return w+6
}

// `zero` is the first choice when it means nothing at all.
segment_left :: proc(p: ^Pane, right: ^int, y: int, labels: []string, selected: int, intent: Intent, zero := false, radius := 9) {
    right^ -= segment_width(p, labels)
    fill(p, {right^, y-16, segment_width(p, labels), 33}, control_bg, radius)
    x := right^+3
    for label, i in labels {
        part, intent := Box{x, y-13, text_width(p, label, .Small)+2*SEG_PAD, 27}, intent
        intent.index = i
        hover := hit_area(p, part, intent)
        neutral := zero && i == 0
        if i == selected { fill(p, part, hover_bg if neutral else chosen_bg, radius-2) }
        fg: u32 = 0xa1b7b6
        if i == selected { fg = ink if neutral else chosen } else if hover { fg = ink }
        text(p, part, label, fg, .Small, true)
        x += part.w
    }
    right^ -= 12
}

toggle_left :: proc(p: ^Pane, right: ^int, y: int, on: bool) {
    fill(p, {right^-38, y-11, 38, 22}, accent if on else switch_off, 11)
    fill(p, {right^-(19 if on else 35), y-8, 16, 16}, bg if on else ink, 8)
    right^ -= 50
}

field :: proc(a: ^App, r: Box, target: ^string, hint: string, enter := Intent{}) {
    _ = hit_area(a, r, {kind = .Edit, field = target})
    focused := a.focus == target
    if focused { a.enter = enter }
    fill(a, r, accent if focused else hover_bg, 9)
    fill(a, {r.x+1, r.y+1, r.w-2, r.h-2}, 0x24423f if focused && a.selected else bg, 8)
    value := target^
    inner := Box{r.x+12, r.y, r.w-24, r.h}
    if focused && !a.selected {
        // The end is what is being written.
        for text_width(a, value) > inner.w-4 { value = value[1:]; for value != "" && value[0]&0xc0 == 0x80 { value = value[1:] } }
        fill(a, {inner.x+text_width(a, value)+1, r.y+9, 1, r.h-18}, accent)
    }
    if value == "" { inner.x += 3 }
    text(a, inner, value if value != "" else hint, ink if value != "" else 0x6d8382)
}

rule :: proc(p: ^Pane, y: int) { fill(p, {42, y, p.width-84, 1}, line) }

// A row of a card. The caller adds what goes on the right.
row :: proc(p: ^Pane, y, h: int, glyph: Glyph, label: string, on := true, right := 0, first := false) {
    if !first { rule(p, y) }
    icon(p, glyph, 42, y+h/2, accent if on else muted)
    text(p, {71, y, (right if right != 0 else p.width-42)-71, h}, label, ink if on else muted)
}

switch_row :: proc(p: ^Pane, y: int, glyph: Glyph, label: string, on: bool, intent: Intent, note := "", first := false) {
    _ = hit_area(p, {24, y, p.width-48, ROW}, intent)
    right := p.width-42
    toggle_left(p, &right, y+ROW/2, on)
    note_left(p, &right, y+ROW/2, note)
    row(p, y, ROW, glyph, label, on, right, first)
}

ROW :: 56
SUB :: 49
