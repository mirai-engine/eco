#ifndef ECO_DESKTOP_IPC_H
#define ECO_DESKTOP_IPC_H

#include "desktop_pointer.h"

// Desktop protocol v2. Literal numbers only, so Swift imports them; desktop_test.py checks that
// they match src/desktop_wire/wire.odin.
#define DESKTOP_VERSION 2
#define DESKTOP_DEFAULT_DIM 1280
#define DESKTOP_DIM_MAX 16384
#define DESKTOP_DEFAULT_QUALITY 70
#define DESKTOP_DEFAULT_FPS 4
#define DESKTOP_FPS_MAX 10
#define DESKTOP_CAPTURE_MAX 16777216
#define DESKTOP_STREAM_MAX 262144
#define DESKTOP_TYPE_MAX 4096
#define DESKTOP_CLIPBOARD_SET_MAX 131072
#define DESKTOP_CLIPBOARD_GET_MAX 1048576
#define DESKTOP_KEYS_MAX 16
#define DESKTOP_SCROLL_MAX 100
#define DESKTOP_MONITORS_MAX 16
#define DESKTOP_NAME_MAX 63
#define DESKTOP_ERROR_MAX 512
#define DESKTOP_CAPTURE_SIZE 12
#define DESKTOP_POINTER_SIZE 24
#define DESKTOP_KEY_SIZE 6
#define DESKTOP_META_SIZE 28
#define DESKTOP_INFO_HEADER 12
#define DESKTOP_MONITOR_HEADER 19
#define DESKTOP_LABEL_MAX 64
#define DESKTOP_REQUEST_MAX 131074
#define DESKTOP_RESPONSE_MAX 16777245
#define DESKTOP_DRAG_STEPS 12

void eco_install_signals(void);
int eco_stopping(void);
int eco_check_private_dir(const char *name);
int eco_lock_local(const char *name);
int eco_prepare_socket(const char *name);
int eco_listen_local(const char *name);
int eco_accept_local(int listener);
int eco_wait(int fd, int timeout);

#endif
