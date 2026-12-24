#ifndef ECO_DESKTOP_MEDIA_H
#define ECO_DESKTOP_MEDIA_H

// On Windows FFmpeg comes apart from Eco. It is loaded on first use, so without it a program still starts, and
// the screen goes as JPEG. Call nothing of FFmpeg where this is 0.
#include <libavcodec/version_major.h>
#include <libavutil/version.h>
#include <libswscale/version_major.h>

#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#define ECO_TEXT(x) #x
#define ECO_DLL(name, version) name "-" ECO_TEXT(version) ".dll"
static int eco_media(void) {
    static int ready = -1;
    if (ready < 0) ready = LoadLibraryA(ECO_DLL("avutil", LIBAVUTIL_VERSION_MAJOR)) &&
                           LoadLibraryA(ECO_DLL("avcodec", LIBAVCODEC_VERSION_MAJOR)) &&
                           LoadLibraryA(ECO_DLL("swscale", LIBSWSCALE_VERSION_MAJOR));
    return ready;
}
#else
static int eco_media(void) { return 1; }
#endif

#endif
