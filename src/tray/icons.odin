package tray

import "core:math"
import s "vendor:sdl3"

Glyph :: enum {
    None,
    Chevron_Right,
    Chevron_Down,
    Arrow_Left,
    Arrow_Right,
    Monitor,
    Eye,
    Folder,
    Folder_Open,
    Devices,
    Spark,
    Sliders,
    Gear,
    Power,
    Terminal,
    Plus,
    Warn,
    Clock,
}

@(private = "file")
rgba :: proc(color: u32, alpha: f32 = 1.0) -> s.FColor {
    return {
        f32((color >> 16) & 0xff) / 255.0,
        f32((color >> 8) & 0xff) / 255.0,
        f32(color & 0xff) / 255.0,
        alpha,
    }
}

@(private = "file")
draw_quad :: proc(a: ^App, p0, p1, p2, p3: s.FPoint, color: u32) {
    col := rgba(color)
    verts := [4]s.Vertex{
        {position = p0, color = col},
        {position = p1, color = col},
        {position = p2, color = col},
        {position = p3, color = col},
    }
    idx := [6]i32{0, 1, 2, 0, 2, 3}
    _ = s.RenderGeometry(a.renderer, nil, raw_data(verts[:]), 4, raw_data(idx[:]), 6)
}

@(private = "file")
draw_tri :: proc(a: ^App, p0, p1, p2: s.FPoint, color: u32) {
    col := rgba(color)
    verts := [3]s.Vertex{
        {position = p0, color = col},
        {position = p1, color = col},
        {position = p2, color = col},
    }
    idx := [3]i32{0, 1, 2}
    _ = s.RenderGeometry(a.renderer, nil, raw_data(verts[:]), 3, raw_data(idx[:]), 3)
}

@(private = "file")
stroke_seg :: proc(a: ^App, ox, oy, sc, x1, y1, x2, y2, w: f32, color: u32) {
    ax, ay := ox + x1*sc, oy + y1*sc
    bx, by := ox + x2*sc, oy + y2*sc
    dx, dy := bx - ax, by - ay
    length := math.sqrt(dx*dx + dy*dy)
    if length < 0.001 { return }
    half := max(1.0, w*sc*0.5)
    nx, ny := -dy/length*half, dx/length*half
    ex, ey := dx/length*(half*0.35), dy/length*(half*0.35)
    draw_quad(a,
        {ax - ex + nx, ay - ey + ny},
        {bx + ex + nx, by + ey + ny},
        {bx + ex - nx, by + ey - ny},
        {ax - ex - nx, ay - ey - ny},
        color)
}

@(private = "file")
fill_box_f :: proc(a: ^App, ox, oy, sc, x, y, w, h: f32, color: u32) {
    _ = s.SetRenderDrawColor(a.renderer, u8(color>>16), u8(color>>8), u8(color), 255)
    rect := s.FRect{ox + x*sc, oy + y*sc, w*sc, h*sc}
    _ = s.RenderFillRect(a.renderer, &rect)
}

@(private = "file")
fill_circle_f :: proc(a: ^App, ox, oy, sc, cx, cy, r: f32, color: u32) {
    col := rgba(color)
    SEG :: 16
    verts: [SEG+1]s.Vertex
    idx: [SEG*3]i32
    center := s.FPoint{ox + cx*sc, oy + cy*sc}
    verts[0] = {position = center, color = col}
    rad := r * sc
    for i in 0..<SEG {
        ang := f32(i) * (2.0 * math.PI / f32(SEG))
        verts[i+1] = {position = {center.x + math.cos(ang)*rad, center.y + math.sin(ang)*rad}, color = col}
        idx[i*3+0] = 0
        idx[i*3+1] = i32(i + 1)
        idx[i*3+2] = i32((i+1)%SEG + 1)
    }
    _ = s.RenderGeometry(a.renderer, nil, raw_data(verts[:]), SEG+1, raw_data(idx[:]), SEG*3)
}

// Crisp geometric icon drawn in a logical size x size square (16x16 design grid).
draw_glyph :: proc(a: ^App, kind: Glyph, x, y, size: int, color: u32) {
    if kind == .None || y+size < 0 || y > a.height { return }
    ox, oy := px(a, x), px(a, y)
    sc := px(a, size) / 16.0
    switch kind {
    case .None:
    case .Chevron_Right:
        stroke_seg(a, ox, oy, sc, 6.0, 3.2, 10.8, 8.0, 1.75, color)
        stroke_seg(a, ox, oy, sc, 10.8, 8.0, 6.0, 12.8, 1.75, color)
    case .Chevron_Down:
        stroke_seg(a, ox, oy, sc, 3.2, 5.8, 8.0, 10.6, 1.75, color)
        stroke_seg(a, ox, oy, sc, 8.0, 10.6, 12.8, 5.8, 1.75, color)
    case .Arrow_Left:
        stroke_seg(a, ox, oy, sc, 13.2, 8.0, 3.2, 8.0, 1.55, color)
        stroke_seg(a, ox, oy, sc, 7.2, 3.8, 3.0, 8.0, 1.55, color)
        stroke_seg(a, ox, oy, sc, 3.0, 8.0, 7.2, 12.2, 1.55, color)
    case .Arrow_Right:
        stroke_seg(a, ox, oy, sc, 2.8, 8.0, 12.8, 8.0, 1.55, color)
        stroke_seg(a, ox, oy, sc, 8.8, 3.8, 13.0, 8.0, 1.55, color)
        stroke_seg(a, ox, oy, sc, 13.0, 8.0, 8.8, 12.2, 1.55, color)
    case .Monitor:
        stroke_seg(a, ox, oy, sc, 2.0, 2.5, 14.0, 2.5, 1.5, color)
        stroke_seg(a, ox, oy, sc, 14.0, 2.5, 14.0, 10.5, 1.5, color)
        stroke_seg(a, ox, oy, sc, 14.0, 10.5, 2.0, 10.5, 1.5, color)
        stroke_seg(a, ox, oy, sc, 2.0, 10.5, 2.0, 2.5, 1.5, color)
        stroke_seg(a, ox, oy, sc, 8.0, 10.5, 8.0, 13.5, 1.5, color)
        stroke_seg(a, ox, oy, sc, 5.0, 13.5, 11.0, 13.5, 1.5, color)
    case .Eye:
        pts_top := [5][2]f32{{1.4, 8.0}, {4.4, 4.4}, {8.0, 3.6}, {11.6, 4.4}, {14.6, 8.0}}
        pts_bot := [5][2]f32{{1.4, 8.0}, {4.4, 11.6}, {8.0, 12.4}, {11.6, 11.6}, {14.6, 8.0}}
        for i in 0..<4 {
            stroke_seg(a, ox, oy, sc, pts_top[i][0], pts_top[i][1], pts_top[i+1][0], pts_top[i+1][1], 1.45, color)
            stroke_seg(a, ox, oy, sc, pts_bot[i][0], pts_bot[i][1], pts_bot[i+1][0], pts_bot[i+1][1], 1.45, color)
        }
        fill_circle_f(a, ox, oy, sc, 8.0, 8.0, 2.3, color)
    case .Folder:
        stroke_seg(a, ox, oy, sc, 1.6, 3.2, 6.2, 3.2, 1.45, color)
        stroke_seg(a, ox, oy, sc, 6.2, 3.2, 7.6, 5.0, 1.45, color)
        stroke_seg(a, ox, oy, sc, 7.6, 5.0, 14.4, 5.0, 1.45, color)
        stroke_seg(a, ox, oy, sc, 14.4, 5.0, 14.4, 13.0, 1.45, color)
        stroke_seg(a, ox, oy, sc, 14.4, 13.0, 1.6, 13.0, 1.45, color)
        stroke_seg(a, ox, oy, sc, 1.6, 13.0, 1.6, 3.2, 1.45, color)
    case .Folder_Open:
        // Solid tab + body for assigned/active folder distinction.
        fill_box_f(a, ox, oy, sc, 1.5, 3.0, 5.0, 2.2, color)
        draw_tri(a, {ox + 6.5*sc, oy + 3.0*sc}, {ox + 8.0*sc, oy + 5.2*sc}, {ox + 6.5*sc, oy + 5.2*sc}, color)
        fill_box_f(a, ox, oy, sc, 1.5, 5.0, 13.0, 8.2, color)
    case .Devices:
        stroke_seg(a, ox, oy, sc, 1.6, 3.2, 10.6, 3.2, 1.4, color)
        stroke_seg(a, ox, oy, sc, 10.6, 3.2, 10.6, 10.2, 1.4, color)
        stroke_seg(a, ox, oy, sc, 10.6, 10.2, 1.6, 10.2, 1.4, color)
        stroke_seg(a, ox, oy, sc, 1.6, 10.2, 1.6, 3.2, 1.4, color)
        stroke_seg(a, ox, oy, sc, 0.8, 12.2, 9.6, 12.2, 1.4, color)
        // Secondary device card on right.
        stroke_seg(a, ox, oy, sc, 11.4, 6.4, 14.8, 6.4, 1.35, color)
        stroke_seg(a, ox, oy, sc, 14.8, 6.4, 14.8, 13.2, 1.35, color)
        stroke_seg(a, ox, oy, sc, 14.8, 13.2, 11.4, 13.2, 1.35, color)
        stroke_seg(a, ox, oy, sc, 11.4, 13.2, 11.4, 6.4, 1.35, color)
    case .Spark:
        // Crisp 4-point star for AI agents.
        c := s.FPoint{ox + 8.0*sc, oy + 8.0*sc}
        t := s.FPoint{ox + 8.0*sc, oy + 1.5*sc}
        r := s.FPoint{ox + 14.5*sc, oy + 8.0*sc}
        b := s.FPoint{ox + 8.0*sc, oy + 14.5*sc}
        l := s.FPoint{ox + 1.5*sc, oy + 8.0*sc}
        tr := s.FPoint{ox + 9.9*sc, oy + 6.1*sc}
        br := s.FPoint{ox + 9.9*sc, oy + 9.9*sc}
        bl := s.FPoint{ox + 6.1*sc, oy + 9.9*sc}
        tl := s.FPoint{ox + 6.1*sc, oy + 6.1*sc}
        draw_quad(a, t, tr, c, tl, color)
        draw_quad(a, r, br, c, tr, color)
        draw_quad(a, b, bl, c, br, color)
        draw_quad(a, l, tl, c, bl, color)
    case .Sliders:
        stroke_seg(a, ox, oy, sc, 2.0, 5.2, 14.0, 5.2, 1.45, color)
        stroke_seg(a, ox, oy, sc, 2.0, 10.8, 14.0, 10.8, 1.45, color)
        fill_circle_f(a, ox, oy, sc, 5.5, 5.2, 2.2, color)
        fill_circle_f(a, ox, oy, sc, 10.5, 10.8, 2.2, color)
    case .Gear:
        RING :: 16
        for i in 0..<RING {
            a0 := f32(i) * (2.0*math.PI / f32(RING))
            a1 := f32(i+1) * (2.0*math.PI / f32(RING))
            stroke_seg(a, ox, oy, sc,
                8.0 + math.cos(a0)*4.2, 8.0 + math.sin(a0)*4.2,
                8.0 + math.cos(a1)*4.2, 8.0 + math.sin(a1)*4.2,
                1.75, color)
        }
        for i in 0..<8 {
            ang := f32(i) * (math.PI / 4.0)
            ca, sa := math.cos(ang), math.sin(ang)
            stroke_seg(a, ox, oy, sc,
                8.0 + ca*4.5, 8.0 + sa*4.5,
                8.0 + ca*6.6, 8.0 + sa*6.6,
                2.05, color)
        }
    case .Power:
        stroke_seg(a, ox, oy, sc, 8.0, 1.8, 8.0, 7.6, 1.65, color)
        STEPS :: 12
        start_a :: -0.82
        end_a   :: math.PI + 0.82
        // Arc from top-right around the bottom to top-left.
        for i in 0..<STEPS {
            a0 := -math.PI/2.0 + 0.68 + f32(i) * ((2.0*math.PI - 1.36) / f32(STEPS))
            a1 := -math.PI/2.0 + 0.68 + f32(i+1) * ((2.0*math.PI - 1.36) / f32(STEPS))
            _ = start_a; _ = end_a
            stroke_seg(a, ox, oy, sc,
                8.0 + math.cos(a0)*5.2, 8.6 + math.sin(a0)*5.2,
                8.0 + math.cos(a1)*5.2, 8.6 + math.sin(a1)*5.2,
                1.55, color)
        }
    case .Terminal:
        stroke_seg(a, ox, oy, sc, 2.4, 4.2, 6.8, 8.0, 1.65, color)
        stroke_seg(a, ox, oy, sc, 6.8, 8.0, 2.4, 11.8, 1.65, color)
        stroke_seg(a, ox, oy, sc, 8.2, 11.8, 13.8, 11.8, 1.65, color)
    case .Plus:
        stroke_seg(a, ox, oy, sc, 8.0, 3.0, 8.0, 13.0, 1.75, color)
        stroke_seg(a, ox, oy, sc, 3.0, 8.0, 13.0, 8.0, 1.75, color)
    case .Warn:
        stroke_seg(a, ox, oy, sc, 8.0, 2.0, 14.4, 13.4, 1.45, color)
        stroke_seg(a, ox, oy, sc, 14.4, 13.4, 1.6, 13.4, 1.45, color)
        stroke_seg(a, ox, oy, sc, 1.6, 13.4, 8.0, 2.0, 1.45, color)
        stroke_seg(a, ox, oy, sc, 8.0, 5.8, 8.0, 9.4, 1.5, color)
        fill_circle_f(a, ox, oy, sc, 8.0, 11.4, 0.95, color)
    case .Clock:
        STEPS :: 14
        for i in 0..<STEPS {
            a0 := f32(i) * (2.0*math.PI / f32(STEPS))
            a1 := f32(i+1) * (2.0*math.PI / f32(STEPS))
            stroke_seg(a, ox, oy, sc,
                8.0 + math.cos(a0)*5.8, 8.0 + math.sin(a0)*5.8,
                8.0 + math.cos(a1)*5.8, 8.0 + math.sin(a1)*5.8,
                1.4, color)
        }
        stroke_seg(a, ox, oy, sc, 8.0, 4.6, 8.0, 8.0, 1.45, color)
        stroke_seg(a, ox, oy, sc, 8.0, 8.0, 10.8, 9.6, 1.45, color)
    }
}

draw_dot :: proc(a: ^App, cx, cy, r: int, color: u32) {
    if cy+r < 0 || cy-r > a.height { return }
    fill_circle_f(a, px(a, cx), px(a, cy), a.scale, 0, 0, f32(r), color)
}
