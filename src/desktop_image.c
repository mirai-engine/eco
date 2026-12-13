// JPEG and PNG encoding for eco-desktop on Linux and Windows, over the pinned stb header.
#include <stddef.h>
#include <string.h>

#define STB_IMAGE_WRITE_IMPLEMENTATION
#define STB_IMAGE_WRITE_STATIC
#define STBI_WRITE_NO_STDIO
#include "stb_image_write.h"

typedef struct {
    unsigned char *data;
    int capacity, size;
} EcoImageOutput;

static void append(void *context, void *data, int size) {
    EcoImageOutput *output = context;
    if (size > 0 && output->size <= output->capacity - size) {
        memcpy(output->data + output->size, data, (size_t)size);
    }
    // Past capacity only the size keeps counting, so the caller sees the overflow.
    output->size = output->size > 0x7fffffff - size ? 0x7fffffff : output->size + size;
}

// RGB to JPEG (format 1, quality 1..100) or PNG (format 2). Returns the encoded size, which
// exceeds capacity when the image did not fit, or -1 on failure.
int eco_image_encode(const unsigned char *rgb, int width, int height, int format, int quality,
                     unsigned char *out, int capacity) {
    if (!rgb || !out || width < 1 || height < 1 || capacity < 0 || quality < 1 || quality > 100) {
        return -1;
    }
    EcoImageOutput output = {out, capacity, 0};
    int ok = 0;
    if (format == 1) {
        ok = stbi_write_jpg_to_func(append, &output, width, height, 3, rgb, quality);
    } else if (format == 2) {
        // Level 1 trades size for speed; captures are already bounded by --max-dim.
        stbi_write_png_compression_level = 1;
        ok = stbi_write_png_to_func(append, &output, width, height, 3, rgb, width * 3);
    }
    return ok ? output.size : -1;
}
