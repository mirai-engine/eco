// The viewer window, loaded by `eco desktop view|control`. SDL stays on the calling thread.
#include <SDL3/SDL.h>
#include <SDL3_ttf/SDL_ttf.h>
#include <libavcodec/avcodec.h>
#include <libavutil/hwcontext.h>
#include <libavutil/pixdesc.h>
#include <libswscale/swscale.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "desktop_media.h"

#define STB_IMAGE_IMPLEMENTATION
#define STBI_ONLY_JPEG
#define STBI_NO_STDIO
#define STBI_MAX_DIMENSIONS 16384
#include <stb_image.h>

#ifdef _WIN32
#define EXPORT __declspec(dllexport)
#else
#define EXPORT __attribute__((visibility("default")))
#endif

enum { MJPEG = 1, H264, HEVC, AV1, TILES };
enum { TILE = 64, TILES_HEADER = 12, TILES_KEY = 1, TILES_POINTER = 2 }; // desktop_wire/video.odin has the format
enum { CONNECTING, FAILED, VIDEO };      // what the window shows
enum { CLOSED = -1, RETRY = -2 };        // what poll says besides desktop_wire actions
enum { MOVE = 3, MOUSE_DOWN, MOUSE_UP, SCROLL = 8, CLIPBOARD_SET = 12, KEY_DOWN = 15, KEY_UP, RELEASE };

#define BACKGROUND 0x0b1415
#define INK 0xe3efec
#define MUTED 0xa1b7b6
#define ACCENT 0x7cebc6
#define ACCENT_HOVER 0xa3f3d9
#define BUTTON 0x1b2e30
#define BUTTON_HOVER 0x294344

typedef struct { int x, y, a, b; char text[131073]; } Input;

typedef struct {
    SDL_Window *window;
    SDL_Renderer *renderer;
    SDL_Texture *texture, *pointer;
    TTF_TextEngine *engine;
    TTF_Font *title, *body;
    float scale;
    int screen, control, dirty;
    char heading[256], detail[600], notice[600];
    Uint64 notice_until, drawn;
    SDL_FRect retry, close;

    AVCodecContext *decoder;
    AVFrame *frame, *cpu;
    AVPacket *packet;
    struct SwsContext *sws;
    enum AVPixelFormat hardware;
    int codec, software, failures;
    int width, height;
    int tiled, shape, pointed, pointer_x, pointer_y; // the owner's pointer, when it does not come in the picture
    float wheel_x, wheel_y;
} Viewer;

// Drawing

static void color(Viewer *v, Uint32 rgb, float alpha) {
    SDL_SetRenderDrawColor(v->renderer, (Uint8)(rgb >> 16), (Uint8)(rgb >> 8), (Uint8)rgb, (Uint8)(alpha * 255));
}

static void box(Viewer *v, SDL_FRect r, float radius, Uint32 rgb, float alpha) {
    int n = (int)SDL_ceilf(radius);
    color(v, rgb, alpha);
    SDL_RenderFillRect(v->renderer, &(SDL_FRect){r.x + n, r.y, r.w - 2 * n, r.h});
    SDL_RenderFillRect(v->renderer, &(SDL_FRect){r.x, r.y + n, n, r.h - 2 * n});
    SDL_RenderFillRect(v->renderer, &(SDL_FRect){r.x + r.w - n, r.y + n, n, r.h - 2 * n});
    for (int y = 0; y < n; ++y)
        for (int x = 0; x < n; ++x) {
            float dx = radius - x - 0.5f, dy = radius - y - 0.5f;
            float cover = SDL_clamp(radius - SDL_sqrtf(dx * dx + dy * dy) + 0.5f, 0, 1);
            if (cover <= 0) continue;
            color(v, rgb, alpha * cover);
            float right = r.x + r.w - 1 - x, bottom = r.y + r.h - 1 - y;
            SDL_RenderPoint(v->renderer, r.x + x, r.y + y);
            SDL_RenderPoint(v->renderer, right, r.y + y);
            SDL_RenderPoint(v->renderer, r.x + x, bottom);
            SDL_RenderPoint(v->renderer, right, bottom);
        }
}

// Text centered on x, wrapped at width. Returns its height, and only measures without a color.
static float text(Viewer *v, TTF_Font *font, const char *value, float x, float y, float width, Sint64 rgb, float *used) {
    if (used) *used = 0;
    if (!*value || !font) return 0;
    TTF_Text *t = TTF_CreateText(v->engine, font, value, 0);
    if (!t) return 0;
    int w = 0, h = 0;
    TTF_GetTextSize(t, &w, &h);
    // Wrapped text takes the whole width, whatever is in it.
    if (w > width) { TTF_SetTextWrapWidth(t, (int)width); TTF_GetTextSize(t, &w, &h); }
    h -= TTF_GetFontLineSkip(font) - TTF_GetFontHeight(font); // below the last line
    if (rgb >= 0) {
        TTF_SetTextColor(t, (Uint8)(rgb >> 16), (Uint8)(rgb >> 8), (Uint8)rgb, 255);
        TTF_DrawRendererText(t, SDL_roundf(x - w / 2.0f), SDL_roundf(y));
    }
    TTF_DestroyText(t);
    if (used) *used = (float)w;
    return (float)h;
}

static int over(const SDL_FRect *r, SDL_FPoint p) { return SDL_PointInRectFloat(&p, r); }

static SDL_FPoint mouse(Viewer *v) {
    float x, y;
    SDL_FPoint p = {-1, -1};
    SDL_GetMouseState(&x, &y);
    if (SDL_GetMouseFocus() == v->window) SDL_RenderCoordinatesFromWindow(v->renderer, x, y, &p.x, &p.y);
    return p;
}

static void button(Viewer *v, SDL_FRect r, const char *label, int primary) {
    int hover = over(&r, mouse(v));
    box(v, r, 7 * v->scale, primary ? hover ? ACCENT_HOVER : ACCENT : hover ? BUTTON_HOVER : BUTTON, 1);
    float h = text(v, v->body, label, 0, 0, r.w, -1, NULL);
    text(v, v->body, label, r.x + r.w / 2, r.y + (r.h - h) / 2, r.w, primary ? BACKGROUND : INK, NULL);
}

static void draw_status(Viewer *v, float w, float h) {
    float s = v->scale, width = SDL_min(w - 32 * s, 360 * s), center = SDL_floorf(w / 2);
    float heading = text(v, v->title, v->heading, 0, 0, width, -1, NULL);
    float detail = text(v, v->body, v->detail, 0, 0, width, -1, NULL);
    float total = heading + (detail ? 6 * s + detail : 0) + (v->screen == FAILED ? 16 * s + 26 * s : 16 * s + 6 * s);
    float y = SDL_floorf(SDL_max(16 * s, (h - total) / 2));
    text(v, v->title, v->heading, center, y, width, INK, NULL);
    y += heading;
    if (detail) text(v, v->body, v->detail, center, y + 6 * s, width, MUTED, NULL), y += 6 * s + detail;
    if (v->screen == FAILED) {
        float bw = SDL_floorf(72 * s), bh = SDL_floorf(26 * s), gap = SDL_floorf(8 * s);
        y = SDL_floorf(y + 16 * s);
        v->close = (SDL_FRect){SDL_floorf(center - bw - gap / 2), y, bw, bh};
        v->retry = (SDL_FRect){v->close.x + bw + gap, y, bw, bh};
        button(v, v->close, "Close", 0);
        button(v, v->retry, "Retry", 1);
        return;
    }
    float d = SDL_roundf(6 * s);
    for (int i = 0; i < 3; ++i) {
        float wave = SDL_sinf((float)(SDL_GetTicks() % 1200) / 1200 * 2 * SDL_PI_F - i * 0.9f);
        box(v, (SDL_FRect){SDL_roundf(center - d / 2 + (i - 1) * 2 * d), SDL_roundf(y + 16 * s), d, d}, d / 2, ACCENT,
            0.25f + 0.75f * (wave + 1) / 2);
    }
}

// Where the video goes: as large as the window allows, in the middle.
static SDL_FRect picture(Viewer *v) {
    int w = 0, h = 0;
    SDL_GetRenderOutputSize(v->renderer, &w, &h);
    float s = SDL_min((float)w / v->width, (float)h / v->height);
    SDL_FRect r = {0, 0, SDL_roundf(v->width * s), SDL_roundf(v->height * s)};
    r.x = SDL_floorf((w - r.w) / 2);
    r.y = SDL_floorf((h - r.h) / 2);
    return r;
}

// The owner's pointer as Nexus draws it: an arrow with its tip at 0, 0, or a double one around 7, 9.
enum { POINTER_W = 15, POINTER_H = 20 };
static int inside_arrow(int shape, int x, int y) {
    int a = x - 7, b = y - 9;
    if (shape == 2) { int c = a; a = b; b = c; }
    if (shape == 4) a = -a;
    if (shape < 3) return SDL_abs(a) <= 6 && SDL_abs(b) <= (SDL_abs(a) < 3 ? 0 : 6 - SDL_abs(a));
    return SDL_abs(a) <= 5 && SDL_abs(b) <= 5 && (a == b || (a * b >= 0 && SDL_abs(a + b) >= 6 && SDL_abs(a - b) <= 4));
}

static void draw_pointer(Viewer *v, SDL_FRect r, int shape) {
    static const Uint16 inks[19] = {0, 0, 2, 6, 14, 30, 62, 126, 254, 510, 1022, 126, 110, 102, 194, 192, 384, 384, 0},
                        edges[19] = {1, 3, 5, 9, 17, 33, 65, 129, 257, 513, 1025, 3969, 145, 153, 293, 291, 577, 576, 384};
    if (!v->pointer || v->shape != shape) {
        Uint32 pixels[POINTER_W * POINTER_H] = {0};
        for (int i = 0; i < POINTER_W * POINTER_H; ++i) {
            int x = i % POINTER_W, y = i / POINTER_W, ink = 0, edge = 0;
            if (shape) {
                ink = inside_arrow(shape, x, y);
                for (int j = 0; j < 9; ++j) edge |= inside_arrow(shape, x + j % 3 - 1, y + j / 3 - 1);
            } else if (y < 19) ink = inks[y] >> x & 1, edge = edges[y] >> x & 1;
            pixels[i] = ink ? 0xff17142a : edge ? 0xffffffff : 0;
        }
        if (!v->pointer) v->pointer = SDL_CreateTexture(v->renderer, SDL_PIXELFORMAT_ARGB8888, SDL_TEXTUREACCESS_STATIC, POINTER_W, POINTER_H);
        SDL_UpdateTexture(v->pointer, NULL, pixels, POINTER_W * 4);
        v->shape = shape;
    }
    float s = r.w / v->width, x = v->pointer_x - (shape ? 7 : 0), y = v->pointer_y - (shape ? 9 : 0);
    SDL_RenderTexture(v->renderer, v->pointer, NULL, &(SDL_FRect){r.x + x * s, r.y + y * s, POINTER_W * s, POINTER_H * s});
}

static int present(Viewer *v) {
    int w = 0, h = 0;
    v->dirty = 0;
    v->drawn = SDL_GetTicks();
    float scale = SDL_GetWindowDisplayScale(v->window);
    if (scale > 0 && scale != v->scale) {
        v->scale = scale;
        TTF_SetFontSize(v->title, 17 * scale);
        TTF_SetFontSize(v->body, 13 * scale);
        TTF_SetFontLineSkip(v->body, (int)(18 * scale));
    }
    SDL_GetRenderOutputSize(v->renderer, &w, &h);
    color(v, BACKGROUND, 1);
    SDL_RenderClear(v->renderer);
    if (v->screen != VIDEO) draw_status(v, (float)w, (float)h);
    else {
        SDL_FRect r = picture(v);
        SDL_RenderTexture(v->renderer, v->texture, NULL, &r);
        if (v->pointed) draw_pointer(v, r, v->pointed - 1);
        if (v->notice_until) {
            float s = v->scale, used, limit = SDL_min(w - 56 * s, 480 * s);
            float height = text(v, v->body, v->notice, 0, 0, limit, -1, &used);
            SDL_FRect pill = {SDL_floorf((w - used) / 2 - 12 * s), SDL_floorf(h - height - 28 * s), used + 24 * s, height + 12 * s};
            box(v, pill, 7 * s, BACKGROUND, 0.92f);
            text(v, v->body, v->notice, w / 2.0f, pill.y + 6 * s, limit, INK, NULL);
        }
    }
    return SDL_RenderPresent(v->renderer);
}

// Decoding

static enum AVPixelFormat choose_format(AVCodecContext *c, const enum AVPixelFormat *formats) {
    Viewer *v = c->opaque;
    for (int i = 0; formats[i] != AV_PIX_FMT_NONE; ++i)
        if (formats[i] == v->hardware) return v->hardware;
    for (int i = 0; formats[i] != AV_PIX_FMT_NONE; ++i)
        if (!(av_pix_fmt_desc_get(formats[i])->flags & AV_PIX_FMT_FLAG_HWACCEL)) return formats[i];
    return AV_PIX_FMT_NONE;
}

static void setup_hardware(Viewer *v, const AVCodec *codec) {
    const char *choice = getenv("ECO_VIDEO_DECODER");
    const enum AVHWDeviceType devices[] = {
#ifdef __APPLE__
        AV_HWDEVICE_TYPE_VIDEOTOOLBOX,
#elif defined(_WIN32)
        AV_HWDEVICE_TYPE_D3D11VA, AV_HWDEVICE_TYPE_CUDA,
#else
        AV_HWDEVICE_TYPE_CUDA, AV_HWDEVICE_TYPE_VAAPI,
#endif
        AV_HWDEVICE_TYPE_NONE};
    for (int i = 0; devices[i] != AV_HWDEVICE_TYPE_NONE; ++i) {
        if (choice && strcmp(choice, av_hwdevice_get_type_name(devices[i]))) continue;
        for (int j = 0; ; ++j) {
            const AVCodecHWConfig *cfg = avcodec_get_hw_config(codec, j);
            if (!cfg) break;
            if (cfg->device_type == devices[i] &&
                (cfg->methods & AV_CODEC_HW_CONFIG_METHOD_HW_DEVICE_CTX) &&
                av_hwdevice_ctx_create(&v->decoder->hw_device_ctx, devices[i], NULL, NULL, 0) >= 0) {
                v->hardware = cfg->pix_fmt;
                v->decoder->get_format = choose_format;
                return;
            }
        }
    }
}

static void close_decoder(Viewer *v) {
    if (v->decoder) avcodec_free_context(&v->decoder);
    v->codec = 0;
}

static int open_decoder(Viewer *v, int id) {
    close_decoder(v);
    if (!eco_media()) return 0;
    const AVCodec *codec = avcodec_find_decoder(id == H264 ? AV_CODEC_ID_H264 : id == HEVC ? AV_CODEC_ID_HEVC : AV_CODEC_ID_AV1);
    if (!codec) return 0;
    if (!v->frame) v->frame = av_frame_alloc();
    if (!v->cpu) v->cpu = av_frame_alloc();
    if (!v->packet) v->packet = av_packet_alloc();
    v->decoder = avcodec_alloc_context3(codec);
    if (!v->decoder || !v->frame || !v->cpu || !v->packet) return 0;
    v->decoder->opaque = v;
    v->decoder->thread_count = 1;
    v->decoder->max_pixels = 8192 * 8192;
    v->decoder->flags |= AV_CODEC_FLAG_LOW_DELAY;
    v->hardware = AV_PIX_FMT_NONE;
    if (!v->software) setup_hardware(v, codec);
    if (avcodec_open2(v->decoder, codec, NULL) < 0) { close_decoder(v); return 0; }
    v->codec = id;
    return 1;
}

static int resize_texture(Viewer *v, SDL_PixelFormat format, int width, int height) {
    if (v->texture && v->texture->format == format && v->width == width && v->height == height) return 1;
    SDL_DestroyTexture(v->texture);
    v->texture = SDL_CreateTexture(v->renderer, format, SDL_TEXTUREACCESS_STREAMING, width, height);
    v->width = width;
    v->height = height;
    return v->texture != NULL;
}

static int decode_jpeg(Viewer *v, const uint8_t *data, int size) {
    int w, h, channels;
    uint8_t *pixels = stbi_load_from_memory(data, size, &w, &h, &channels, 3);
    if (!pixels) return -1;
    int ok = resize_texture(v, SDL_PIXELFORMAT_RGB24, w, h) && SDL_UpdateTexture(v->texture, NULL, pixels, w * 3);
    stbi_image_free(pixels);
    return ok ? 1 : -1;
}

// One tile of QOI chunks, in rows of TILE pixels. False unless they fill it and nothing is left.
static int decode_tile(const uint8_t *p, const uint8_t *end, int w, int h, Uint32 *out) {
    Uint32 seen[64] = {0}, color = 0xff000000;
    int run = 0;
    for (int y = 0; y < h; ++y, out += TILE)
        for (int x = 0; x < w; ++x) {
            if (run) { --run; out[x] = color; continue; }
            if (p == end) return 0;
            int op = *p++, r = color >> 16 & 255, g = color >> 8 & 255, b = color & 255;
            if (op == 0xff) return 0;
            if (op == 0xfe) {
                if (end - p < 3) return 0;
                r = p[0]; g = p[1]; b = p[2];
                p += 3;
            } else if (op >= 0xc0) run = op & 63;
            else if (op >= 0x80) {
                if (p == end) return 0;
                int green = (op & 63) - 32;
                r += green + (*p >> 4) - 8;
                g += green;
                b += green + (*p++ & 15) - 8;
            } else if (op >= 0x40) {
                r += (op >> 4 & 3) - 2;
                g += (op >> 2 & 3) - 2;
                b += (op & 3) - 2;
            } else {
                // A place that no pixel took yet holds zero, without alpha, and no encoder names it.
                if (!seen[op]) return 0;
                out[x] = color = seen[op];
                continue;
            }
            r &= 255; g &= 255; b &= 255;
            out[x] = color = 0xff000000 | (Uint32)r << 16 | (Uint32)g << 8 | (Uint32)b;
            seen[(r * 3 + g * 5 + b * 7 + 255 * 11) & 63] = color;
        }
    return !run && p == end;
}

static int decode_tiles(Viewer *v, const uint8_t *data, int size) {
#define U16(p) ((p)[0] | (p)[1] << 8)
    const uint8_t *p = data + TILES_HEADER, *end = data + size;
    if (size < TILES_HEADER) return -1;
    int width = U16(data + 2), height = U16(data + 4), count = U16(data + 10);
    // Without a key it is a change to the picture that is here.
    int follows = v->tiled && v->texture && v->width == width && v->height == height;
    if (!width || !height || (!(data[0] & TILES_KEY) && !follows)) return -1;
    if (!resize_texture(v, SDL_PIXELFORMAT_XRGB8888, width, height)) return -1;
    for (v->tiled = 1; count--;) {
        Uint32 pixels[TILE * TILE];
        if (end - p < 4) return -1;
        int x = p[0] * TILE, y = p[1] * TILE, n = U16(p + 2);
        SDL_Rect area = {x, y, SDL_min(TILE, width - x), SDL_min(TILE, height - y)};
        p += 4;
        if (area.w < 1 || area.h < 1 || end - p < n || !decode_tile(p, p + n, area.w, area.h, pixels) ||
            !SDL_UpdateTexture(v->texture, &area, pixels, TILE * 4)) return -1;
        p += n;
    }
    v->pointed = data[0] & TILES_POINTER ? 1 + SDL_min(data[1], 4) : 0;
    v->pointer_x = U16(data + 6);
    v->pointer_y = U16(data + 8);
    return p == end ? 1 : -1;
#undef U16
}

// 1 with a new picture, 0 when the decoder wants more first, -1 when it fails.
static int decode_video(Viewer *v, const uint8_t *data, int size) {
    av_packet_unref(v->packet);
    if (av_new_packet(v->packet, size) < 0) return -1;
    memcpy(v->packet->data, data, size);
    if (avcodec_send_packet(v->decoder, v->packet) < 0) return -1;
    AVFrame *f = v->frame;
    int result = avcodec_receive_frame(v->decoder, f);
    if (result == AVERROR(EAGAIN)) return 0;
    if (result < 0) return -1;
    const char *format = av_get_pix_fmt_name(f->format);
    if (f->hw_frames_ctx) {
        av_frame_unref(v->cpu);
        if (av_hwframe_transfer_data(v->cpu, f, 0) < 0) return -1;
        f = v->cpu;
    }
    if (!v->texture) fprintf(stderr, "eco: decoded %dx%d (%s)\n", f->width, f->height, format);
    if (!resize_texture(v, SDL_PIXELFORMAT_BGRA32, f->width, f->height)) return -1;
    v->sws = sws_getCachedContext(v->sws, v->width, v->height, f->format, v->width, v->height,
                                  AV_PIX_FMT_BGRA, SWS_FAST_BILINEAR, NULL, NULL, NULL);
    void *pixels;
    int stride[4] = {0};
    if (!v->sws || !SDL_LockTexture(v->texture, NULL, &pixels, stride)) return -1;
    uint8_t *dest[4] = {pixels};
    int rows = sws_scale(v->sws, (const uint8_t *const *)f->data, f->linesize, 0, v->height, dest, stride);
    SDL_UnlockTexture(v->texture);
    return rows == v->height ? 1 : -1;
}

// Interface

EXPORT void eco_view_close(Viewer *v) {
    if (!v) return;
    close_decoder(v);
    if (v->frame) av_frame_free(&v->frame);
    if (v->cpu) av_frame_free(&v->cpu);
    if (v->packet) av_packet_free(&v->packet);
    if (v->sws) sws_freeContext(v->sws);
    SDL_DestroyTexture(v->texture);
    SDL_DestroyTexture(v->pointer);
    TTF_DestroyRendererTextEngine(v->engine);
    TTF_CloseFont(v->title);
    TTF_CloseFont(v->body);
    TTF_Quit();
    SDL_DestroyRenderer(v->renderer);
    SDL_DestroyWindow(v->window);
    SDL_Quit();
    free(v);
}

EXPORT Viewer *eco_view_open(const char *title, const char *font) {
    Viewer *v = calloc(1, sizeof(*v));
    if (!v) return NULL;
    SDL_SetAppMetadata("Eco", NULL, NULL);
    if (!SDL_Init(SDL_INIT_VIDEO) || !TTF_Init() ||
        !SDL_CreateWindowAndRenderer(title, 1152, 648, SDL_WINDOW_RESIZABLE | SDL_WINDOW_HIGH_PIXEL_DENSITY,
                                     &v->window, &v->renderer) ||
        !(v->engine = TTF_CreateRendererTextEngine(v->renderer)) ||
        !(v->title = TTF_OpenFont(font, 17)) || !(v->body = TTF_OpenFont(font, 13))) {
        fprintf(stderr, "eco: %s\n", SDL_GetError());
        eco_view_close(v);
        return NULL;
    }
    SDL_SetWindowMinimumSize(v->window, 400, 260);
    SDL_SetRenderDrawBlendMode(v->renderer, SDL_BLENDMODE_BLEND);
    TTF_SetFontHinting(v->title, TTF_HINTING_LIGHT);
    TTF_SetFontHinting(v->body, TTF_HINTING_LIGHT);
    TTF_SetFontWrapAlignment(v->title, TTF_HORIZONTAL_ALIGN_CENTER);
    TTF_SetFontWrapAlignment(v->body, TTF_HORIZONTAL_ALIGN_CENTER);
    return v;
}

// Whether H.264, HEVC and AV1 can be shown. JPEG and tiles always can.
EXPORT int eco_view_video(void) { return eco_media(); }

EXPORT void eco_view_status(Viewer *v, int failed, const char *heading, const char *detail) {
    v->screen = failed ? FAILED : CONNECTING;
    SDL_strlcpy(v->heading, heading, sizeof(v->heading));
    SDL_strlcpy(v->detail, detail, sizeof(v->detail));
    v->notice_until = 0;
    v->failures = 0;
    close_decoder(v);
    SDL_DestroyTexture(v->texture);
    v->texture = NULL;
    v->tiled = v->pointed = 0;
    SDL_SetWindowKeyboardGrab(v->window, false);
    present(v);
}

// A few seconds over the video.
EXPORT void eco_view_notice(Viewer *v, const char *value) {
    SDL_strlcpy(v->notice, value, sizeof(v->notice));
    v->notice_until = SDL_GetTicks() + 5000;
    v->dirty = 1;
}

static int focused(Viewer *v) { return (SDL_GetWindowFlags(v->window) & SDL_WINDOW_INPUT_FOCUS) != 0; }

// 1 when the picture is on screen, 0 when it needs more frames first, -1 when this computer cannot decode it.
EXPORT int eco_view_draw(Viewer *v, int codec, const uint8_t *data, int size) {
    int result;
    if (codec != TILES) v->tiled = v->pointed = 0;
    if (codec == MJPEG) result = decode_jpeg(v, data, size);
    else if (codec == TILES) result = decode_tiles(v, data, size);
    else {
        if (v->codec != codec && !open_decoder(v, codec)) return -1;
        result = decode_video(v, data, size);
        if (result < 0) {
            // A hardware decoder that opens can still refuse the stream. Without it, the next keyframe is at most
            // two seconds away.
            if (!v->software) { v->software = 1; if (!open_decoder(v, codec)) return -1; result = decode_video(v, data, size); }
            if (result < 0 && ++v->failures < 180) return 0;
        }
    }
    if (result <= 0) return result;
    v->failures = 0;
    if (v->screen != VIDEO) {
        v->screen = VIDEO;
        SDL_SetWindowKeyboardGrab(v->window, v->control && focused(v));
    }
    return present(v) ? 1 : -1;
}

static const char *key_name(SDL_Scancode code) {
    switch (code) {
    case SDL_SCANCODE_LCTRL: case SDL_SCANCODE_RCTRL: return "Ctrl";
    case SDL_SCANCODE_LALT: case SDL_SCANCODE_RALT: return "Alt";
    case SDL_SCANCODE_LSHIFT: case SDL_SCANCODE_RSHIFT: return "Shift";
    case SDL_SCANCODE_LGUI: case SDL_SCANCODE_RGUI: return "Meta";
    case SDL_SCANCODE_KP_ENTER: return "KP_Enter";
    case SDL_SCANCODE_KP_PLUS: return "KP_Add";
    case SDL_SCANCODE_KP_MINUS: return "KP_Subtract";
    case SDL_SCANCODE_KP_DIVIDE: return "KP_Divide";
    case SDL_SCANCODE_KP_MULTIPLY: return "KP_Multiply";
    case SDL_SCANCODE_KP_PERIOD: return "KP_Decimal";
    case SDL_SCANCODE_KP_EQUALS: return "KP_Equal";
    default: return SDL_GetKeyName(SDL_GetKeyFromScancode(code, 0, false));
    }
}

static int status_event(Viewer *v, const SDL_Event *ev) {
    if (v->screen != FAILED) return 0;
    if (ev->type == SDL_EVENT_MOUSE_MOTION || ev->type == SDL_EVENT_WINDOW_MOUSE_LEAVE) v->dirty = 1;
    if (ev->type == SDL_EVENT_KEY_DOWN && !ev->key.repeat) {
        if (ev->key.key == SDLK_RETURN || ev->key.key == SDLK_KP_ENTER) return RETRY;
        if (ev->key.key == SDLK_ESCAPE) return CLOSED;
    }
    if (ev->type == SDL_EVENT_MOUSE_BUTTON_UP && ev->button.button == SDL_BUTTON_LEFT) {
        SDL_FPoint p;
        SDL_RenderCoordinatesFromWindow(v->renderer, ev->button.x, ev->button.y, &p.x, &p.y);
        if (over(&v->retry, p)) return RETRY;
        if (over(&v->close, p)) return CLOSED;
    }
    return 0;
}

static int control_event(Viewer *v, const SDL_Event *ev, Input *out) {
    if (ev->type == SDL_EVENT_WINDOW_FOCUS_LOST) return RELEASE;
    if (!focused(v)) return 0;
    if (ev->type == SDL_EVENT_KEY_DOWN || ev->type == SDL_EVENT_KEY_UP) {
        SDL_Scancode code = ev->key.scancode;
        if (ev->key.repeat) return 0;
        if (code == SDL_SCANCODE_F8) {
            char *value = ev->key.down ? SDL_GetClipboardText() : NULL;
            if (!value) return 0;
            size_t n = SDL_strlcpy(out->text, value, sizeof(out->text));
            SDL_free(value);
            if (n < sizeof(out->text)) return CLIPBOARD_SET;
            eco_view_notice(v, "The clipboard holds more than 128 KiB");
            return 0;
        }
        if (code >= SDL_SCANCODE_KP_1 && code <= SDL_SCANCODE_KP_0)
            snprintf(out->text, sizeof(out->text), "KP_%d", (code - SDL_SCANCODE_KP_1 + 1) % 10);
        else SDL_strlcpy(out->text, key_name(code), sizeof(out->text));
        return ev->key.down ? KEY_DOWN : KEY_UP;
    }
    if (ev->type == SDL_EVENT_MOUSE_WHEEL) {
        int sign = ev->wheel.direction == SDL_MOUSEWHEEL_FLIPPED ? -1 : 1;
        v->wheel_x += sign * ev->wheel.x;
        v->wheel_y -= sign * ev->wheel.y;
        out->a = (int)v->wheel_x;
        out->b = (int)v->wheel_y;
        v->wheel_x -= out->a;
        v->wheel_y -= out->b;
        return out->a || out->b ? SCROLL : 0;
    }
    int move = ev->type == SDL_EVENT_MOUSE_MOTION, down = ev->type == SDL_EVENT_MOUSE_BUTTON_DOWN;
    if (!move && !down && ev->type != SDL_EVENT_MOUSE_BUTTON_UP) return 0;
    if (!move && ev->button.button > SDL_BUTTON_RIGHT) return 0;
    SDL_FPoint p;
    SDL_FRect r = picture(v);
    SDL_RenderCoordinatesFromWindow(v->renderer, move ? ev->motion.x : ev->button.x, move ? ev->motion.y : ev->button.y, &p.x, &p.y);
    if (down && !over(&r, p)) return 0;
    out->x = SDL_clamp((int)((p.x - r.x) * v->width / r.w), 0, v->width - 1);
    out->y = SDL_clamp((int)((p.y - r.y) * v->height / r.h), 0, v->height - 1);
    if (move) return MOVE;
    out->a = ev->button.button == SDL_BUTTON_RIGHT ? 1 : ev->button.button == SDL_BUTTON_MIDDLE ? 2 : 0;
    return down ? MOUSE_DOWN : MOUSE_UP;
}

// Whether what is typed and pointed at here goes to the other computer.
EXPORT void eco_view_control(Viewer *v, int on) {
    v->control = on;
    SDL_SetWindowKeyboardGrab(v->window, on && v->screen == VIDEO && focused(v));
}

// Waits up to wait ms. Returns a desktop_wire action, 0 with none left, CLOSED or RETRY.
EXPORT int eco_view_poll(Viewer *v, Input *out, int wait) {
    SDL_Event ev;
    if (wait > 0) SDL_WaitEventTimeout(NULL, wait);
    while (SDL_PollEvent(&ev)) {
        if (ev.type == SDL_EVENT_QUIT || ev.type == SDL_EVENT_WINDOW_CLOSE_REQUESTED) return CLOSED;
        if (ev.type == SDL_EVENT_WINDOW_EXPOSED || ev.type == SDL_EVENT_WINDOW_PIXEL_SIZE_CHANGED ||
            ev.type == SDL_EVENT_WINDOW_DISPLAY_SCALE_CHANGED) v->dirty = 1;
        if (ev.type == SDL_EVENT_WINDOW_FOCUS_GAINED || ev.type == SDL_EVENT_WINDOW_FOCUS_LOST)
            SDL_SetWindowKeyboardGrab(v->window, v->control && v->screen == VIDEO && ev.type == SDL_EVENT_WINDOW_FOCUS_GAINED);
        int action = v->screen != VIDEO ? status_event(v, &ev) : v->control ? control_event(v, &ev, out) : 0;
        if (action) return action;
    }
    Uint64 now = SDL_GetTicks();
    if (v->notice_until && now >= v->notice_until) v->notice_until = 0, v->dirty = 1;
    if (v->dirty || (v->screen == CONNECTING && now - v->drawn >= 30)) present(v);
    return 0;
}
