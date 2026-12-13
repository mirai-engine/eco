// Loaded only by the desktop viewer. SDL stays on the calling thread.
#include <SDL3/SDL.h>
#include <libavcodec/avcodec.h>
#include <libavutil/hwcontext.h>
#include <libavutil/pixdesc.h>
#include <libswscale/swscale.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#define EXPORT __declspec(dllexport)
#else
#define EXPORT __attribute__((visibility("default")))
#endif

typedef struct {
    SDL_Window *window;
    SDL_Renderer *renderer;
    SDL_Texture *texture;
    AVCodecContext *decoder;
    AVFrame *frame, *cpu;
    AVPacket *packet;
    struct SwsContext *scale;
    enum AVPixelFormat hardware;
    int width, height, grabbed, view_only;
    float wheel_x, wheel_y;
} Viewer;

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

EXPORT void eco_view_close(Viewer *v) {
    if (!v) return;
    avcodec_free_context(&v->decoder);
    av_frame_free(&v->frame);
    av_frame_free(&v->cpu);
    av_packet_free(&v->packet);
    sws_freeContext(v->scale);
    SDL_DestroyTexture(v->texture);
    SDL_DestroyRenderer(v->renderer);
    SDL_DestroyWindow(v->window);
    SDL_Quit();
    free(v);
}

static void grab(Viewer *v, int on) {
    v->grabbed = on;
    SDL_SetWindowMouseGrab(v->window, on);
    SDL_SetWindowKeyboardGrab(v->window, on);
    if (on) SDL_HideCursor(); else SDL_ShowCursor();
    SDL_SetWindowTitle(v->window, on ? "Eco desktop  |  F12 release  |  F8 send clipboard" :
                                      "Eco desktop  |  F12 take control");
}

EXPORT Viewer *eco_view_open_mode(int id, int view_only) {
    const AVCodec *codec = avcodec_find_decoder(id == 2 ? AV_CODEC_ID_H264 :
                                               id == 3 ? AV_CODEC_ID_HEVC : AV_CODEC_ID_MJPEG);
    if (!codec) return NULL;
    Viewer *v = calloc(1, sizeof(*v));
    if (!v) return NULL;
    if (!SDL_Init(SDL_INIT_VIDEO) ||
        !SDL_CreateWindowAndRenderer("Eco desktop", 1024, 640, SDL_WINDOW_RESIZABLE,
                                     &v->window, &v->renderer)) {
        fprintf(stderr, "SDL: %s\n", SDL_GetError());
        goto fail;
    }
    v->decoder = avcodec_alloc_context3(codec);
    v->frame = av_frame_alloc();
    v->cpu = av_frame_alloc();
    v->packet = av_packet_alloc();
    if (!v->decoder || !v->frame || !v->cpu || !v->packet) goto fail;
    v->decoder->opaque = v;
    v->decoder->thread_count = 1;
    v->decoder->max_pixels = 8192 * 8192;
    v->decoder->flags |= AV_CODEC_FLAG_LOW_DELAY;
    if (id != 1) setup_hardware(v, codec);
    if (avcodec_open2(v->decoder, codec, NULL) < 0) goto fail;
    v->view_only = view_only;
    if (view_only) SDL_SetWindowTitle(v->window, "Eco desktop  |  View only");
    else grab(v, 1);
    return v;
fail:
    eco_view_close(v);
    return NULL;
}

EXPORT int eco_view_draw(Viewer *v, const uint8_t *data, int size) {
    av_packet_unref(v->packet);
    if (av_new_packet(v->packet, size) < 0) return 0;
    memcpy(v->packet->data, data, size);
    if (avcodec_send_packet(v->decoder, v->packet) < 0) return 0;
    AVFrame *f = v->frame;
    int result = avcodec_receive_frame(v->decoder, f);
    if (result == AVERROR(EAGAIN)) return 1;
    if (result < 0) return 0;
    if (!v->width) fprintf(stderr, "eco: decoded %dx%d (%s)\n", f->width, f->height,
                           av_get_pix_fmt_name(f->format));
    if (f->hw_frames_ctx) {
        av_frame_unref(v->cpu);
        if (av_hwframe_transfer_data(v->cpu, f, 0) < 0) return 0;
        f = v->cpu;
    }
    if (v->width != f->width || v->height != f->height) {
        SDL_DestroyTexture(v->texture);
        v->width = f->width;
        v->height = f->height;
        v->texture = SDL_CreateTexture(v->renderer, SDL_PIXELFORMAT_BGRA32,
                                       SDL_TEXTUREACCESS_STREAMING, v->width, v->height);
        if (!v->texture || !SDL_SetRenderLogicalPresentation(v->renderer, v->width, v->height,
                                                            SDL_LOGICAL_PRESENTATION_LETTERBOX)) return 0;
    }
    v->scale = sws_getCachedContext(v->scale, v->width, v->height, f->format, v->width, v->height,
                                    AV_PIX_FMT_BGRA, SWS_FAST_BILINEAR, NULL, NULL, NULL);
    void *pixels;
    int stride[4] = {0};
    if (!v->scale || !SDL_LockTexture(v->texture, NULL, &pixels, stride)) return 0;
    uint8_t *dest[4] = {pixels};
    int rows = sws_scale(v->scale, (const uint8_t *const *)f->data, f->linesize, 0, v->height, dest, stride);
    SDL_UnlockTexture(v->texture);
    return rows == v->height && SDL_RenderClear(v->renderer) &&
           SDL_RenderTexture(v->renderer, v->texture, NULL, NULL) && SDL_RenderPresent(v->renderer);
}

typedef struct { int x, y, a, b; char text[131073]; } Input;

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

// Positive results are desktop_wire action numbers. F12 and focus loss release held input.
EXPORT int eco_view_poll(Viewer *v, Input *out) {
    SDL_Event ev;
    while (SDL_PollEvent(&ev)) {
        if (ev.type == SDL_EVENT_QUIT || ev.type == SDL_EVENT_WINDOW_CLOSE_REQUESTED) return -1;
        if (v->view_only) continue;
        if (ev.type == SDL_EVENT_WINDOW_FOCUS_LOST ||
            (ev.type == SDL_EVENT_KEY_DOWN && !ev.key.repeat && ev.key.scancode == SDL_SCANCODE_F12)) {
            grab(v, ev.type == SDL_EVENT_KEY_DOWN && !v->grabbed);
            return 17;
        }
        if (!v->grabbed || !v->width) continue;
        if (ev.type == SDL_EVENT_KEY_DOWN || ev.type == SDL_EVENT_KEY_UP) {
            SDL_Scancode code = ev.key.scancode;
            if (ev.key.repeat || code == SDL_SCANCODE_F12) continue;
            if (code == SDL_SCANCODE_F8) {
                if (!ev.key.down) continue;
                char *text = SDL_GetClipboardText();
                if (!text) continue;
                size_t n = SDL_strlcpy(out->text, text, sizeof(out->text));
                SDL_free(text);
                if (n >= sizeof(out->text)) { fprintf(stderr, "eco: clipboard exceeds 128 KiB\n"); continue; }
                return 12;
            }
            if (code >= SDL_SCANCODE_KP_1 && code <= SDL_SCANCODE_KP_0)
                snprintf(out->text, sizeof(out->text), "KP_%d", (code - SDL_SCANCODE_KP_1 + 1) % 10);
            else SDL_strlcpy(out->text, key_name(code), sizeof(out->text));
            return ev.key.down ? 15 : 16;
        }
        if (ev.type == SDL_EVENT_MOUSE_WHEEL) {
            int sign = ev.wheel.direction == SDL_MOUSEWHEEL_FLIPPED ? -1 : 1;
            v->wheel_x += sign * ev.wheel.x;
            v->wheel_y -= sign * ev.wheel.y;
            out->a = (int)v->wheel_x;
            out->b = (int)v->wheel_y;
            v->wheel_x -= out->a;
            v->wheel_y -= out->b;
            if (out->a || out->b) return 8;
        }
        if (ev.type == SDL_EVENT_MOUSE_MOTION || ev.type == SDL_EVENT_MOUSE_BUTTON_DOWN ||
            ev.type == SDL_EVENT_MOUSE_BUTTON_UP) {
            if (!SDL_ConvertEventToRenderCoordinates(v->renderer, &ev)) continue;
            int move = ev.type == SDL_EVENT_MOUSE_MOTION;
            out->x = SDL_clamp((int)(move ? ev.motion.x : ev.button.x), 0, v->width - 1);
            out->y = SDL_clamp((int)(move ? ev.motion.y : ev.button.y), 0, v->height - 1);
            if (move) return 3;
            if (ev.button.button > SDL_BUTTON_RIGHT) continue;
            out->a = ev.button.button == SDL_BUTTON_RIGHT ? 1 : ev.button.button == SDL_BUTTON_MIDDLE ? 2 : 0;
            return ev.button.down ? 4 : 5;
        }
    }
    return 0;
}
