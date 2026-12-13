package main

import "core:c"
import "core:fmt"
import dw "../desktop_wire"

// Rows of 32-bit pixels stored B, G, R, X in memory (X11 ZPixmap with red_mask 0xff0000 on a
// little-endian client, Windows 32-bit DIB) to tightly packed RGB.
bgrx_to_rgb :: proc(source: []byte, stride, width, height: int, target: []byte) {
    for y in 0..<height {
        row := source[y*stride:]
        out := target[y*width*3:]
        for x in 0..<width {
            out[3*x], out[3*x+1], out[3*x+2] = row[4*x+2], row[4*x+1], row[4*x]
        }
    }
}

// Draws a premultiplied ARGB cursor image with its top-left corner at (left, top), clipped.
blend_cursor :: proc(rgb: []byte, width, height: int, cursor: []u32, cursor_width, cursor_height, left, top: int) {
    for cy in max(0, -top)..<min(cursor_height, height-top) {
        for cx in max(0, -left)..<min(cursor_width, width-left) {
            pixel := cursor[cy*cursor_width+cx]
            alpha := int(pixel >> 24)
            if alpha == 0 { continue }
            out := rgb[((top+cy)*width+left+cx)*3:]
            for channel in 0..<3 {
                value := int(pixel >> u32(16-8*channel)) & 0xff
                out[channel] = byte(min(255, value + int(out[channel])*(255-alpha)/255))
            }
        }
    }
}

// Box-filter downscale of packed RGB; fit never upscales, so each image pixel covers at least
// one source pixel and averages all of them.
downscale :: proc(source: []byte, source_width, source_height: int, target: []byte, width, height: int) {
    sums := make([]u32, width*3, context.temp_allocator)
    for y in 0..<height {
        y0, y1 := y*source_height/height, (y+1)*source_height/height
        for sy in y0..<y1 {
            row := source[sy*source_width*3:]
            for x in 0..<width {
                for sx in x*source_width/width..<(x+1)*source_width/width {
                    sums[3*x] += u32(row[3*sx])
                    sums[3*x+1] += u32(row[3*sx+1])
                    sums[3*x+2] += u32(row[3*sx+2])
                }
            }
        }
        out := target[y*width*3:]
        for x in 0..<width {
            count := u32((y1-y0)*((x+1)*source_width/width - x*source_width/width))
            for channel in 0..<3 {
                out[3*x+channel] = byte((sums[3*x+channel] + count/2)/count)
                sums[3*x+channel] = 0
            }
        }
    }
}

// Scales native RGB to the request's image size and encodes it within max_bytes; JPEG steps its
// quality down to 60% and then 30% before giving up.
encode_image :: proc(helper: ^Helper, rgb: []byte, pixel_width, pixel_height, width, height: int,
                     capture: dw.Capture) -> ([]byte, string) {
    source := rgb
    if width != pixel_width || height != pixel_height {
        resize(&helper.scaled, width*height*3)
        downscale(rgb, pixel_width, pixel_height, helper.scaled[:], width, height)
        source = helper.scaled[:]
    }
    resize(&helper.encoded, capture.max_bytes)
    qualities := [3]int{capture.quality, max(1, capture.quality*6/10), max(1, capture.quality*3/10)}
    attempts := 3 if capture.format == .Jpeg else 1
    for quality in qualities[:attempts] {
        size := eco_image_encode(raw_data(source), c.int(width), c.int(height), c.int(capture.format),
                                 c.int(quality), raw_data(helper.encoded), c.int(capture.max_bytes))
        if size < 0 { return nil, "cannot encode the desktop image" }
        if int(size) <= capture.max_bytes { return helper.encoded[:size], "" }
    }
    return nil, fmt.tprintf("image exceeds %d bytes; lower --max-dim or --quality", capture.max_bytes)
}
