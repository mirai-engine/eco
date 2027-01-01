// Encodes a drawing with every fallback of desktop_encoder.c, and leaves the frames in the folder given as argument
// for desktop_viewer_test.py. Built there.
#include "desktop_encoder.c"

#define STB_IMAGE_WRITE_IMPLEMENTATION
#define STBI_WRITE_NO_STDIO
#include <stb_image_write.h>

enum { W = 640, H = 360, COUNT = 40, ROOM = 1 << 20 };
static uint8_t rgb[W * H * 3], out[ROOM];

static void require(int ok, const char *what) {
    if (ok) return;
    fprintf(stderr, "failed: %s\n", what);
    exit(1);
}

// The left half is red and the right one blue, with a white square that moves.
static void picture(int step) {
    for (int y = 0; y < H; ++y)
        for (int x = 0; x < W; ++x) {
            int square = y >= 100 && y < 200 && x >= step * 5 && x < step * 5 + 100;
            uint8_t *p = rgb + (y * W + x) * 3;
            p[0] = square || x < W / 2 ? 230 : 20;
            p[1] = square ? 230 : 20;
            p[2] = square || x >= W / 2 ? 230 : 20;
        }
}

static void save(FILE *file, const void *data, int size) {
    uint8_t header[4] = {size, size >> 8, size >> 16, size >> 24};
    require(fwrite(header, 1, 4, file) == 4 && fwrite(data, 1, size, file) == (size_t)size, "write");
}

static FILE *create(const char *folder, const char *name) {
    char path[1024];
    snprintf(path, sizeof(path), "%s/%s", folder, name);
    FILE *file = fopen(path, "wb");
    require(file != NULL, path);
    return file;
}

static void sequence(const char *folder, const char *name, const char *encoder, int codec, int adapt, int gives) {
    setenv("ECO_VIDEO_ENCODER", encoder, 1);
    Encoder *e = NULL;
    FILE *file = create(folder, name);
    for (int i = 0; i < COUNT; ++i) {
        picture(i);
        int n = eco_encode_video(&e, rgb, W, H, W, H, codec, adapt, 60, 4000, i % 20 == 0, out, ROOM);
        require(n > 6 && out[0] == gives && (i % 20 || out[1] == 1), name);
        save(file, out, n);
    }
    fclose(file);
    eco_encoder_close(e);
}

// libaom or SVT-AV1, when FFmpeg has one. The helper does not encode AV1, but other computers do.
static void av1(const char *folder) {
    FILE *file = create(folder, "av1");
    const AVCodec *codec = avcodec_find_encoder_by_name("libsvtav1");
    if (!codec) codec = avcodec_find_encoder(AV_CODEC_ID_AV1);
    AVCodecContext *c = codec ? avcodec_alloc_context3(codec) : NULL;
    if (c) {
        c->width = W, c->height = H, c->pix_fmt = AV_PIX_FMT_YUV420P;
        c->time_base = (AVRational){1, 60}, c->framerate = (AVRational){60, 1};
        c->gop_size = 20, c->max_b_frames = 0;
        av_opt_set(c->priv_data, "preset", "10", 0);
        av_opt_set(c->priv_data, "crf", "30", 0);
        av_opt_set(c->priv_data, "svtav1-params", "pred-struct=1:lookahead=0", 0);
        av_opt_set(c->priv_data, "usage", "realtime", 0);
    }
    if (c && avcodec_open2(c, codec, NULL) >= 0) {
        struct SwsContext *scale = sws_getContext(W, H, AV_PIX_FMT_RGB24, W, H, c->pix_fmt, SWS_FAST_BILINEAR, NULL, NULL, NULL);
        AVFrame *frame = av_frame_alloc();
        AVPacket *packet = av_packet_alloc();
        frame->width = W, frame->height = H, frame->format = c->pix_fmt;
        require(scale && av_frame_get_buffer(frame, 0) >= 0, "av1 frame");
        for (int i = 0; i <= COUNT; ++i) {
            if (i < COUNT) {
                picture(i);
                require(av_frame_make_writable(frame) >= 0, "av1 frame");
                sws_scale(scale, (const uint8_t *[]){rgb}, (int[]){W * 3}, 0, H, frame->data, frame->linesize);
                frame->pts = i;
            }
            require(avcodec_send_frame(c, i < COUNT ? frame : NULL) >= 0, "av1");
            while (avcodec_receive_packet(c, packet) >= 0) {
                require(packet->size + 2 <= ROOM && packet->data[0] == 0x12 && !packet->data[1], "a temporal delimiter");
                out[0] = 4, out[1] = !!(packet->flags & AV_PKT_FLAG_KEY);
                memcpy(out + 2, packet->data, packet->size);
                save(file, out, packet->size + 2);
                av_packet_unref(packet);
            }
        }
        av_packet_free(&packet);
        av_frame_free(&frame);
        sws_freeContext(scale);
    }
    avcodec_free_context(&c);
    fclose(file);
}

static uint32_t pixel(int x, int y) {
    const uint8_t *p = rgb + (y * W + x) * 3;
    return 0xff000000 | (uint32_t)p[0] << 16 | (uint32_t)p[1] << 8 | p[2];
}

// A tile as QOI chunks, with every kind of them but QOI_OP_RGBA.
static int tile(int left, int top, uint8_t *to) {
    uint32_t seen[64] = {0}, last = 0xff000000;
    int w = W - left < 64 ? W - left : 64, h = H - top < 64 ? H - top : 64, n = 0, run = 0;
    for (int i = 0; i < w * h; ++i) {
        uint32_t now = pixel(left + i % w, top + i / w);
        if (now == last) {
            if (++run == 62) to[n++] = 0xc0 | 61, run = 0;
            continue;
        }
        if (run) to[n++] = 0xc0 | (run - 1), run = 0;
        int r = now >> 16 & 255, g = now >> 8 & 255, b = now & 255, at = (r * 3 + g * 5 + b * 7 + 255 * 11) & 63;
        int8_t dr = r - (last >> 16 & 255), dg = g - (last >> 8 & 255), db = b - (last & 255), rg = dr - dg, bg = db - dg;
        if (seen[at] == now) to[n++] = at;
        else if (dr >= -2 && dr < 2 && dg >= -2 && dg < 2 && db >= -2 && db < 2) to[n++] = 0x40 | (dr + 2) << 4 | (dg + 2) << 2 | (db + 2);
        else if (dg >= -32 && dg < 32 && rg >= -8 && rg < 8 && bg >= -8 && bg < 8) to[n++] = 0x80 | (dg + 32), to[n++] = (rg + 8) << 4 | (bg + 8);
        else to[n++] = 0xfe, to[n++] = r, to[n++] = g, to[n++] = b;
        seen[at] = last = now;
    }
    if (run) to[n++] = 0xc0 | (run - 1);
    return n;
}

// All the tiles first, and then only those that the square touches, with the pointer on its corner.
static void tiles(const char *folder) {
    static uint8_t before[sizeof(rgb)];
    FILE *file = create(folder, "tiles");
    for (int i = 0; i < COUNT; ++i) {
        memcpy(before, rgb, sizeof(rgb));
        picture(i);
        // A ramp under the square, so that small differences are there too.
        for (int y = 320; y < H; ++y)
            for (int x = 0; x < W; ++x) rgb[(y * W + x) * 3 + y % 3] += x / (1 + y % 7);
        int key = !i, count = 0, n = 14;
        for (int y = 0; y < H; y += 64)
            for (int x = 0; x < W; x += 64) {
                int same = !key;
                for (int j = y; same && j < y + 64 && j < H; ++j) same = !memcmp(before + (j * W + x) * 3, rgb + (j * W + x) * 3, 64 * 3);
                if (same) continue;
                int size = tile(x, y, out + n + 4);
                out[n] = x / 64, out[n + 1] = y / 64, out[n + 2] = size, out[n + 3] = size >> 8;
                n += 4 + size, ++count;
            }
        require(key ? count == 60 : count && count <= 12, "only what changed");
        memcpy(out, (uint8_t[]){5, key, key | 2, 0, W & 255, W >> 8, H & 255, H >> 8, i * 5, 0, 100, 0, count, 0}, 14);
        save(file, out, n);
    }
    fclose(file);
}

static void jpeg(void *context, void *data, int size) {
    Encoder *at = context;
    memcpy(out + at->pts, data, size);
    at->pts += size;
}

int main(int argc, char **argv) {
    require(argc == 2, "usage: desktop_encoder_test FOLDER");
    sequence(argv[1], "h264", "libx264", 2, 0, 2);
    sequence(argv[1], "hevc", "libx265", 3, 0, 3);
    sequence(argv[1], "adapted", "libx264", 3, 1, 2);
    sequence(argv[1], "from-tiles", "libx264", 5, 1, 2);
    av1(argv[1]);
    tiles(argv[1]);
    Encoder *e = NULL;
    setenv("ECO_VIDEO_ENCODER", "libx264", 1);
    require(eco_encode_video(&e, rgb, W, H, W, H, 3, 0, 60, 4000, 1, out, ROOM) == -1 && !e, "no other codec unasked");
    setenv("ECO_VIDEO_ENCODER", "none", 1);
    require(eco_encode_video(&e, rgb, W, H, W, H, 2, 1, 60, 4000, 1, out, ROOM) == -1 && !e, "no encoder at all");
    FILE *file = create(argv[1], "mjpeg");
    for (int i = 0; i < COUNT; ++i) {
        picture(i);
        Encoder at = {.pts = 2};
        out[0] = out[1] = 1;
        require(stbi_write_jpg_to_func(jpeg, &at, W, H, 3, rgb, 70), "jpeg");
        save(file, out, (int)at.pts);
    }
    fclose(file);
    return 0;
}
