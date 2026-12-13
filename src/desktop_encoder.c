// One encoder per helper connection. Never queue a second input behind an unfinished frame.
#include <libavcodec/avcodec.h>
#include <libavutil/hwcontext.h>
#include <libavutil/opt.h>
#include <libswscale/swscale.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    AVCodecContext *context;
    AVFrame *cpu, *gpu;
    AVPacket *packet;
    struct SwsContext *scale;
    int source_w, source_h, codec, fps, kbps;
    int64_t pts;
} Encoder;

void eco_encoder_close(Encoder *e) {
    if (!e) return;
    avcodec_free_context(&e->context);
    av_frame_free(&e->cpu);
    av_frame_free(&e->gpu);
    av_packet_free(&e->packet);
    sws_freeContext(e->scale);
    free(e);
}

static int va_frames(AVCodecContext *c, const char *path) {
    AVBufferRef *device = NULL;
    if (av_hwdevice_ctx_create(&device, AV_HWDEVICE_TYPE_VAAPI, path, NULL, 0) < 0) return 0;
    c->hw_frames_ctx = av_hwframe_ctx_alloc(device);
    av_buffer_unref(&device);
    if (!c->hw_frames_ctx) return 0;
    AVHWFramesContext *frames = (AVHWFramesContext *)c->hw_frames_ctx->data;
    frames->format = AV_PIX_FMT_VAAPI;
    frames->sw_format = AV_PIX_FMT_NV12;
    frames->width = c->width;
    frames->height = c->height;
    frames->initial_pool_size = 4;
    return av_hwframe_ctx_init(c->hw_frames_ctx) >= 0;
}

static Encoder *open_encoder(int sw, int sh, int w, int h, int codec, int fps, int kbps,
                            const char *name, const char *device) {
    const AVCodec *implementation = avcodec_find_encoder_by_name(name);
    if (!implementation) return NULL;
    Encoder *e = calloc(1, sizeof(*e));
    if (!e) return NULL;
    e->source_w = sw;
    e->source_h = sh;
    e->codec = codec;
    e->fps = fps;
    e->kbps = kbps;
    AVCodecContext *c = e->context = avcodec_alloc_context3(implementation);
    if (!c || !(e->cpu = av_frame_alloc()) || !(e->packet = av_packet_alloc())) goto fail;
    c->width = w;
    c->height = h;
    c->time_base = (AVRational){1, fps};
    c->framerate = (AVRational){fps, 1};
    c->bit_rate = kbps * 1000;
    c->rc_max_rate = c->bit_rate;
    c->rc_buffer_size = (int)c->bit_rate / 2;
    c->gop_size = fps * 2;
    c->max_b_frames = 0;
    c->flags |= AV_CODEC_FLAG_LOW_DELAY | AV_CODEC_FLAG_CLOSED_GOP;
    c->pix_fmt = AV_PIX_FMT_YUV420P;
    if (device) {
        c->pix_fmt = AV_PIX_FMT_VAAPI;
        av_opt_set(c->priv_data, "async_depth", "1", 0);
        if (!va_frames(c, device) || !(e->gpu = av_frame_alloc())) goto fail;
    } else if (strstr(name, "nvenc")) {
        c->pix_fmt = AV_PIX_FMT_NV12;
        av_opt_set(c->priv_data, "preset", "p1", 0);
        av_opt_set(c->priv_data, "tune", "ull", 0);
        av_opt_set(c->priv_data, "zerolatency", "1", 0);
        av_opt_set(c->priv_data, "delay", "0", 0);
        av_opt_set(c->priv_data, "forced-idr", "1", 0);
#ifdef _WIN32
    } else if (strstr(name, "_mf")) {
        c->pix_fmt = AV_PIX_FMT_NV12;
        av_opt_set(c->priv_data, "hw_encoding", "1", 0);
        av_opt_set(c->priv_data, "scenario", "displayremoting", 0);
#endif
    } else {
        c->thread_count = 4;
        av_opt_set(c->priv_data, "preset", "ultrafast", 0);
        av_opt_set(c->priv_data, "tune", "zerolatency", 0);
        av_opt_set(c->priv_data, "forced-idr", "1", 0);
        if (codec == 3)
            av_opt_set(c->priv_data, "x265-params",
                       "repeat-headers=1:open-gop=0:log-level=error:pools=4:frame-threads=1", 0);
        else av_opt_set(c->priv_data, "x264-params", "repeat-headers=1:annexb=1", 0);
    }
    if (avcodec_open2(c, implementation, NULL) < 0) goto fail;
    e->cpu->width = w;
    e->cpu->height = h;
    e->cpu->format = device ? AV_PIX_FMT_NV12 : c->pix_fmt;
    if (av_frame_get_buffer(e->cpu, 32) < 0) goto fail;
    e->scale = sws_getContext(sw, sh, AV_PIX_FMT_RGB24, w, h, e->cpu->format,
                              SWS_FAST_BILINEAR, NULL, NULL, NULL);
    if (!e->scale) goto fail;
    fprintf(stderr, "eco-desktop: %s %dx%d %d fps %d kbps\n", name, w, h, fps, kbps);
    return e;
fail:
    eco_encoder_close(e);
    return NULL;
}

static int encode(Encoder *e, const uint8_t *rgb, int force, uint8_t *out, int capacity) {
    AVCodecContext *c = e->context;
    AVFrame *frame = e->cpu;
    const uint8_t *src[4] = {rgb};
    int stride[4] = {e->source_w * 3};
    if (av_frame_make_writable(frame) < 0 ||
        sws_scale(e->scale, src, stride, 0, e->source_h, frame->data, frame->linesize) != c->height)
        return -1;
    if (e->gpu) {
        av_frame_unref(e->gpu);
        if (av_hwframe_get_buffer(c->hw_frames_ctx, e->gpu, 0) < 0 ||
            av_hwframe_transfer_data(e->gpu, frame, 0) < 0) return -1;
        frame = e->gpu;
    }
    frame->pts = e->pts++;
    frame->pict_type = force ? AV_PICTURE_TYPE_I : AV_PICTURE_TYPE_NONE;
    AVPacket *p = e->packet;
    if (avcodec_send_frame(c, frame) < 0 || avcodec_receive_packet(c, p) < 0) return -1;
    int n = p->size;
    if (n < 4 || n > capacity - 2 || (force && !(p->flags & AV_PKT_FLAG_KEY)) ||
        p->data[0] || p->data[1] || (p->data[2] != 1 && (p->data[2] || p->data[3] != 1))) {
        av_packet_unref(p);
        return -1;
    }
    out[0] = e->codec;
    out[1] = !!(p->flags & AV_PKT_FLAG_KEY);
    memcpy(out + 2, p->data, n);
    av_packet_unref(p);
    return n + 2;
}

int eco_encode_video(Encoder **slot, const uint8_t *rgb, int sw, int sh, int w, int h,
                     int codec, int fps, int kbps, int force, uint8_t *out, int capacity) {
    Encoder *e = *slot;
    if (e && e->source_w == sw && e->source_h == sh && e->context->width == w &&
        e->context->height == h && e->codec == codec && e->fps == fps && e->kbps == kbps) {
        int n = encode(e, rgb, force, out, capacity);
        if (n > 0) return n;
    }
    eco_encoder_close(e);
    *slot = NULL;
    const char *choice = getenv("ECO_VIDEO_ENCODER");
    const char *names[] = {codec == 2 ? "h264_nvenc" : "hevc_nvenc",
#ifdef _WIN32
                           codec == 2 ? "h264_mf" : "hevc_mf",
#else
                           codec == 2 ? "h264_vaapi" : "hevc_vaapi",
#endif
                           codec == 2 ? "libx264" : "libx265"};
    for (int i = 0; i < 3; ++i) {
        if (choice && *choice && strcmp(choice, names[i])) continue;
        int va = strstr(names[i], "vaapi") != NULL;
        for (int j = 0; j < (va ? 4 : 1); ++j) {
            char path[48];
            snprintf(path, sizeof(path), "/dev/dri/renderD%d", 128 + j);
            e = open_encoder(sw, sh, w, h, codec, fps, kbps, names[i], va ? path : NULL);
            if (!e) continue;
            int n = encode(e, rgb, 1, out, capacity);
            if (n > 0) { *slot = e; return n; }
            eco_encoder_close(e);
        }
    }
    return -1;
}
