package tray

import "core:math"

Glyph :: enum {None, Computer, Back, Down, Up, Tick, Pencil, Eye, Pointer, Folder, Spark, Terminal, Plus, Cross, Gear, Power, Warn, Sliders}

// Lines on a grid of 16, as in the reference.
@(rodata, private = "file")
glyph_lines := [Glyph][][]Point{
    .None = {},
    .Computer = {{{3, 2.8}, {13, 2.8}, {14.2, 4}, {14.2, 10}, {13, 11.2}, {3, 11.2}, {1.8, 10}, {1.8, 4}, {3, 2.8}}, {{5.5, 13.6}, {10.5, 13.6}}},
    .Back = {{{10, 3}, {5, 8}, {10, 13}}},
    .Down = {{{3.5, 6}, {8, 10.5}, {12.5, 6}}},
    .Up = {{{3.5, 10}, {8, 5.5}, {12.5, 10}}},
    .Tick = {{{3, 8.5}, {6.5, 12}, {13, 4.5}}},
    .Pencil = {{{2.5, 13.5}, {3.3, 10.3}, {11, 2.6}, {13.4, 5}, {5.7, 12.7}, {2.5, 13.5}}, {{9.2, 4.4}, {11.6, 6.8}}},
    .Eye = {{{1.5, 8}, {2.7, 6.4}, {4.2, 5}, {6, 3.9}, {8, 3.5}, {10, 3.9}, {11.8, 5}, {13.3, 6.4}, {14.5, 8},
             {13.3, 9.6}, {11.8, 11}, {10, 12.1}, {8, 12.5}, {6, 12.1}, {4.2, 11}, {2.7, 9.6}, {1.5, 8}}},
    .Pointer = {{{3, 2.5}, {13, 7}, {8.8, 8.6}, {7.2, 13}, {3, 2.5}}},
    .Folder = {{{1.8, 12.5}, {1.8, 3.5}, {6.2, 3.5}, {7.7, 5.5}, {14.2, 5.5}, {14.2, 12.5}, {1.8, 12.5}}},
    .Spark = {{{8, 1.8}, {9.6, 6.4}, {14.2, 8}, {9.6, 9.6}, {8, 14.2}, {6.4, 9.6}, {1.8, 8}, {6.4, 6.4}, {8, 1.8}}},
    .Terminal = {{{2.5, 4}, {6.5, 8}, {2.5, 12}}, {{8.5, 12.5}, {13.5, 12.5}}},
    .Plus = {{{8, 3}, {8, 13}}, {{3, 8}, {13, 8}}},
    .Cross = {{{4, 4}, {12, 12}}, {{12, 4}, {4, 12}}},
    .Gear = {{{6.9, 1.6}, {9.1, 1.6}, {9.5, 3.4}, {10.8, 4}, {12.4, 3.1}, {13.9, 4.6}, {12.8, 6.2}, {13.2, 7.2}, {14.6, 7.5}, {14.6, 9.1},
              {12.9, 9.6}, {12.4, 10.8}, {13.3, 12.4}, {11.8, 13.7}, {10.3, 12.8}, {9.2, 13.2}, {8.8, 14.6}, {7.1, 14.6}, {6.7, 13.1},
              {5.5, 12.6}, {4, 13.5}, {2.6, 12}, {3.5, 10.6}, {3, 9.4}, {1.4, 9}, {1.4, 7.2}, {3, 6.8}, {3.5, 5.6}, {2.6, 4.2},
              {4, 2.9}, {5.5, 3.8}, {6.5, 3.4}, {6.9, 1.6}}},
    .Power = {{{8, 1.8}, {8, 7.4}}, {{4.6, 4}, {3.1, 5.9}, {2.6, 8.2}, {3.2, 10.6}, {4.7, 12.5}, {6.8, 13.6}, {9.2, 13.6},
              {11.3, 12.5}, {12.8, 10.6}, {13.4, 8.2}, {12.9, 5.9}, {11.4, 4}}},
    .Warn = {{{8, 2}, {14.4, 13.4}, {1.6, 13.4}, {8, 2}}, {{8, 6.4}, {8, 9.4}}, {{8, 11.3}, {8, 11.4}}},
    .Sliders = {{{2, 5.2}, {14, 5.2}}, {{2, 10.8}, {14, 10.8}}, {{5.5, 3.6}, {5.5, 6.8}}, {{10.5, 9.2}, {10.5, 12.4}}},
}

// y is the middle of the icon.
icon :: proc(p: ^Pane, glyph: Glyph, x, y: int, color: u32, size := ICON) {
    if glyph == .None || y+size < 0 || y-size > p.height { return }
    grid := px(p, size)/16
    origin := Point{px(p, x), px(p, y)-8*grid}
    for points in glyph_lines[glyph] {
        for a, i in points[:len(points)-1] { stroke(p, origin+a*grid, origin+points[i+1]*grid, 0.75*grid, color) }
    }
    if glyph == .Eye || glyph == .Gear {
        r: f32 = 2 if glyph == .Eye else 2.2
        STEPS :: 20
        at :: proc(i: int, r: f32) -> Point { angle := f32(i)*2*math.PI/STEPS; return {8+r*math.cos(angle), 8+r*math.sin(angle)} }
        for i in 0..<STEPS { stroke(p, origin+at(i, r)*grid, origin+at(i+1, r)*grid, 0.75*grid, color) }
    }
}

// A line with round ends.
@(private = "file")
stroke :: proc(p: ^Pane, a, b: Point, half: f32, color: u32) {
    CAP :: 6
    points: [2*(CAP+1)]Point
    angle := math.atan2(b.y-a.y, b.x-a.x)-math.PI/2
    for i in 0..<len(points) {
        turn := angle+math.PI*f32(i if i <= CAP else i-1)/CAP
        points[i] = (b if i <= CAP else a)+half*Point{math.cos(turn), math.sin(turn)}
    }
    shape(p, points[:], color)
}
