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
