// The remote pointer on every platform: when to borrow the owner's pointer, and its picture.
#include "desktop_pointer.h"
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// The Odin helper mirrors both structs.
_Static_assert(sizeof(EcoPointer) == 112 && sizeof(EcoPointerStep) == 32, "layout");

enum {
    HOLD_MS = 250,      // a longer press is not a click
    OWNER_MS = 500,     // how long a click waits while the owner holds a button
    BACK_MS = 40,       // programs that open a menu at the pointer read its position after the click
    CLICKS_MS = 500,
    POLL_MS = 15,
    SLOP = 4,
    WAITING_MAX = 3
};

static int far_from(double ax, double ay, double bx, double by) {
    return fabs(ax - bx) > SLOP || fabs(ay - by) > SLOP;
}

static int step(EcoPointerStep *out, int n, int kind, double x, double y, int button, int count) {
    out[n] = (EcoPointerStep){kind, button, count, x, y};
    return n + 1;
}

static int take(EcoPointer *p, EcoPointerStep *out, int n, double x, double y) {
    if (!p->taken) n = step(out, n, ECO_POINTER_TAKE, 0, 0, 0, 0);
    p->taken = 1;
    p->back_at = 0;
    return step(out, n, ECO_POINTER_MOVE, x, y, 0, 0);
}

static void forget(EcoPointer *p) {
    if (p->pressed) p->dropped |= 1 << p->button;
    p->pressed = p->clicks = 0;
}

// Runs what is held back, once the owner's buttons are free and it is known what the press is.
static int settle(EcoPointer *p, int seen, long long now, int force, EcoPointerStep *out) {
    if (!p->pressed && !p->clicks) return 0;
    if (seen & ECO_OWN_WINDOW || (seen & ECO_OWNER_HOLDS && now - p->since >= OWNER_MS)) forget(p);
    if (seen & (ECO_OWN_WINDOW | ECO_OWNER_HOLDS)) return 0;
    int press = p->pressed && (force || now - p->since >= HOLD_MS ||
                               far_from(p->x, p->y, p->press_x, p->press_y));
    if (!p->clicks && !press) return 0;
    int n = take(p, out, 0, p->press_x, p->press_y);
    int count = p->count - p->clicks - p->pressed;
    for (; p->clicks; p->clicks--) {
        count++;
        n = step(out, n, ECO_POINTER_DOWN, p->press_x, p->press_y, p->button, count);
        n = step(out, n, ECO_POINTER_UP, p->press_x, p->press_y, p->button, count);
    }
    if (!press) {
        p->back_at = now + BACK_MS;
        return n;
    }
    n = step(out, n, ECO_POINTER_DOWN, p->press_x, p->press_y, p->button, p->count);
    p->pressed = 0;
    p->held |= 1 << p->button;
    if (p->x != p->press_x || p->y != p->press_y) n = step(out, n, ECO_POINTER_MOVE, p->x, p->y, 0, 0);
    return n;
}

int eco_pointer_move(EcoPointer *p, double x, double y, int seen, long long now, EcoPointerStep *out) {
    p->x = x;
    p->y = y;
    p->placed = 1;
    if (p->direct || p->held) return step(out, 0, ECO_POINTER_MOVE, x, y, 0, 0);
    return settle(p, seen, now, 0, out);
}

int eco_pointer_button(EcoPointer *p, int button, int down, int seen, long long now, EcoPointerStep *out) {
    int bit = 1 << button;
    if (!down) {
        if (p->dropped & bit) {
            p->dropped &= ~bit;
            return 0;
        }
        if (p->held & bit) {
            p->held &= ~bit;
            if (!p->direct && !p->held) p->back_at = now + BACK_MS;
            return step(out, 0, ECO_POINTER_UP, p->x, p->y, button, p->count);
        }
        if (!p->pressed || p->button != button) return 0;
        p->pressed = 0;
        p->clicks++;
        return settle(p, seen, now, 0, out);
    }
    if (p->held & bit || (p->pressed && p->button == button)) return 0;
    p->dropped &= ~bit;
    if (seen & ECO_OWN_WINDOW) {
        p->dropped |= bit;
        return 0;
    }
    int n = p->pressed ? settle(p, seen, now, 1, out) : 0;
    if (p->pressed) {
        p->dropped |= bit;
        return 0;
    }
    int again = p->count && p->last_button == button && now - p->last <= CLICKS_MS &&
                !far_from(p->x, p->y, p->last_x, p->last_y);
    p->count = again ? p->count + 1 : 1;
    p->last_button = button;
    p->last_x = p->x;
    p->last_y = p->y;
    p->last = now;
    if (p->direct || p->held) {
        p->held |= bit;
        return step(out, n, ECO_POINTER_DOWN, p->x, p->y, button, p->count);
    }
    // Clicks still waiting for the owner join a double click, or give way to a new one.
    if (!again || p->clicks >= WAITING_MAX) p->clicks = 0;
    p->pressed = 1;
    p->button = button;
    if (!p->clicks) {
        p->press_x = p->x;
        p->press_y = p->y;
    }
    p->since = now;
    return n;
}

int eco_pointer_scroll(EcoPointer *p, int dx, int dy, int seen, long long now, EcoPointerStep *out) {
    if (seen & ECO_OWN_WINDOW) return 0;
    if (p->direct || p->held) return step(out, 0, ECO_POINTER_SCROLL, dx, dy, 0, 0);
    if (seen & ECO_OWNER_HOLDS) return 0;
    int n = settle(p, seen, now, 1, out);
    if (!p->held) {
        n = take(p, out, n, p->x, p->y);
        p->back_at = now + BACK_MS;
    }
    return step(out, n, ECO_POINTER_SCROLL, dx, dy, 0, 0);
}

int eco_pointer_tick(EcoPointer *p, int seen, long long now, EcoPointerStep *out) {
    int n = settle(p, seen, now, 0, out);
    if (!p->back_at || now < p->back_at || p->pressed || p->clicks) return n;
    p->back_at = p->taken = 0;
    return step(out, n, ECO_POINTER_GIVE_BACK, 0, 0, 0, 0);
}

int eco_pointer_commit(EcoPointer *p, int seen, long long now, EcoPointerStep *out) {
    return settle(p, seen, now, 1, out);
}

void eco_pointer_cancel(EcoPointer *p) { forget(p); }

int eco_pointer_release(EcoPointer *p, EcoPointerStep *out) {
    int n = 0;
    for (int button = 0; button < 3; button++) {
        if (p->held & 1 << button) n = step(out, n, ECO_POINTER_UP, p->x, p->y, button, p->count);
    }
    if (p->taken) n = step(out, n, ECO_POINTER_GIVE_BACK, 0, 0, 0, 0);
    p->held = p->taken = p->dropped = p->pressed = p->clicks = p->count = 0;
    p->back_at = 0;
    return n;
}

int eco_pointer_wait(const EcoPointer *p, long long now) {
    long long left = -1;
    if (p->pressed && !p->clicks) left = p->since + HOLD_MS - now;
    else if (!p->clicks) {
        if (!p->back_at) return -1;
        left = p->back_at - now;
        return left > 0 ? (int)left : 0;
    }
    return left > 0 ? (int)left : POLL_MS;
}

void eco_pointer_target(const EcoPointer *p, double *x, double *y) {
    int waiting = p->pressed || p->clicks;
    *x = waiting ? p->press_x : p->x;
    *y = waiting ? p->press_y : p->y;
}

#define STB_TRUETYPE_IMPLEMENTATION
#define STBTT_STATIC
#if defined(__GNUC__)
#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wunused-function"
#endif
#include <stb_truetype.h>
#if defined(__GNUC__)
#pragma GCC diagnostic pop
#endif

static const unsigned ACCENT = 0x7cebc6, INK = 0x0b1415;

static const stbtt_fontinfo *load_font(void) {
    static stbtt_fontinfo font;
    static int tried, ready;
    if (tried) return ready ? &font : NULL;
    tried = 1;
    char windows[512] = "";
    const char *root = getenv("WINDIR");
    if (root) snprintf(windows, sizeof windows, "%s\\Fonts\\segoeui.ttf", root);
    const char *override = getenv("ECO_TRAY_FONT");
    // The fonts of Eco's own windows.
    const char *paths[] = {
        override ? override : "", windows, "/System/Library/Fonts/Helvetica.ttc",
        "/usr/share/fonts/inter/InterVariable.ttf", "/usr/share/fonts/Adwaita/AdwaitaSans-Regular.ttf",
        "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf", "/usr/share/fonts/TTF/DejaVuSans.ttf",
        "/usr/share/fonts/noto/NotoSans-Regular.ttf", "/usr/share/fonts/noto/NotoSans[wght].ttf",
        "/usr/share/fonts/google-noto/NotoSans-Regular.ttf", "/usr/share/fonts/TTF/Hack-Regular.ttf"
    };
    for (size_t i = 0; i < sizeof paths / sizeof *paths && !ready; i++) {
        FILE *file = *paths[i] ? fopen(paths[i], "rb") : NULL;
        if (!file) continue;
        long size = fseek(file, 0, SEEK_END) ? 0 : ftell(file);
        unsigned char *data = size > 0 && size < 32 << 20 && !fseek(file, 0, SEEK_SET) ? malloc(size) : NULL;
        if (data && fread(data, 1, size, file) == (size_t)size) {
            int offset = stbtt_GetFontOffsetForIndex(data, 0);
            ready = offset >= 0 && stbtt_InitFont(&font, data, offset);
        }
        if (!ready) free(data);
        fclose(file);
    }
    return ready ? &font : NULL;
}

// Lays a color over a premultiplied pixel.
static void paint(unsigned *pixel, unsigned color, double cover) {
    if (cover <= 0) return;
    unsigned a = (unsigned)(fmin(cover, 1)*255 + .5), result = 0;
    for (int shift = 0; shift < 32; shift += 8) {
        unsigned source = shift == 24 ? 255 : color >> shift & 255, under = *pixel >> shift & 255;
        result |= (source*a + under*(255 - a) + 127) / 255 << shift;
    }
    *pixel = result;
}

// Signed distance to the arrow, whose tip is the origin.
static double arrow_distance(double x, double y) {
    static const double shape[][2] = {{0, 0}, {5.2, 15.4}, {8.2, 8.2}, {15.4, 5.2}};
    double nearest = 1e9, sign = 1;
    for (int i = 0, j = 3; i < 4; j = i++) {
        double ax = shape[i][0], ay = shape[i][1], bx = shape[j][0], by = shape[j][1];
        double ex = bx - ax, ey = by - ay, wx = x - ax, wy = y - ay;
        double t = fmax(0, fmin(1, (wx*ex + wy*ey) / (ex*ex + ey*ey)));
        nearest = fmin(nearest, hypot(wx - ex*t, wy - ey*t));
        if ((ay > y) != (by > y) && x < ex*(y - ay)/ey + ax) sign = -sign;
    }
    return nearest * sign;
}

static double box_distance(double x, double y, double left, double top, double w, double h, double radius) {
    double qx = fabs(x - left - w/2) - w/2 + radius, qy = fabs(y - top - h/2) - h/2 + radius;
    return hypot(fmax(qx, 0), fmax(qy, 0)) + fmin(fmax(qx, qy), 0) - radius;
}

int eco_pointer_draw(const char *name, int arrow, double scale, unsigned *out, int capacity,
                     int *width, int *height) {
    enum { GLYPHS = 28 };
    const double left = ECO_POINTER_TIP + 14, top = ECO_POINTER_TIP + 15, tall = 20, pad = 7;
    const stbtt_fontinfo *font = *name ? load_font() : NULL;
    int glyphs[GLYPHS], count = 0, lead, size_x0, size_y0, size_x1, size_y1 = 0;
    double at[GLYPHS + 1], em = 0, text = 0;
    if (font) {
        em = stbtt_ScaleForMappingEmToPixels(font, (float)(12*scale));
        for (; name[count] && count < GLYPHS; count++) glyphs[count] = (unsigned char)name[count];
        if (name[count]) glyphs[count-1] = 0x2026;
        for (int i = 0; i < count; i++) {
            int advance;
            stbtt_GetCodepointHMetrics(font, glyphs[i], &advance, &lead);
            if (i) text += stbtt_GetCodepointKernAdvance(font, glyphs[i-1], glyphs[i])*em;
            at[i] = text;
            text += advance*em;
        }
    }
    if (!arrow && !count) return 0;
    double label = count ? ceil(text/scale + 2*pad) : 0;
    int w = (int)ceil((label ? left + label + 1 : left + 5)*scale);
    int h = (int)ceil((label ? top + tall + 1 : top + 4)*scale);
    if (w <= 0 || h <= 0 || w > capacity / h) return 0;
    *width = w;
    *height = h;
    memset(out, 0, (size_t)w*h*sizeof *out);
    for (int row = 0; row < h; row++) {
        for (int column = 0; column < w; column++) {
            unsigned *pixel = out + (size_t)row*w + column;
            double x = (column + .5)/scale, y = (row + .5)/scale;
            if (label) {
                paint(pixel, ACCENT, .5 - box_distance(x, y, left, top, label, tall, 6)*scale);
            }
            if (arrow) {
                double d = arrow_distance(x - ECO_POINTER_TIP, y - ECO_POINTER_TIP) - .6;
                paint(pixel, INK, .5 - (d - 1.2)*scale);
                paint(pixel, ACCENT, .5 - d*scale);
            }
        }
    }
    if (!count) return 1;
    // Capitals sit in the middle of the label.
    stbtt_GetCodepointBox(font, 'H', &size_x0, &size_y0, &size_x1, &size_y1);
    int baseline = (int)lround((top + tall/2)*scale + size_y1*em/2);
    for (int i = 0; i < count; i++) {
        double x = (left + pad)*scale + at[i];
        int gw, gh, gx, gy;
        unsigned char *glyph = stbtt_GetCodepointBitmapSubpixel(font, (float)em, (float)em, (float)(x - floor(x)), 0,
                                                                glyphs[i], &gw, &gh, &gx, &gy);
        for (int row = 0; glyph && row < gh; row++) {
            for (int column = 0; column < gw; column++) {
                int px = (int)floor(x) + gx + column, py = baseline + gy + row;
                if (px < 0 || py < 0 || px >= w || py >= h) continue;
                paint(out + (size_t)py*w + px, INK, glyph[row*gw + column]/255.0);
            }
        }
        stbtt_FreeBitmap(glyph, NULL);
    }
    return 1;
}
