// One user-selected monitor, with input and PipeWire access granted by the same portal session.
#include <libportal/portal.h>
#include <pipewire/pipewire.h>
#include <spa/param/video/format-utils.h>
#include <libei.h>
#include <xkbcommon/xkbcommon.h>
#include <linux/input-event-codes.h>
#include <sys/mman.h>
#include <unistd.h>
#include <stdio.h>

typedef struct {
    XdpPortal *portal;
    XdpSession *session;
    int started, done;
    uint32_t node, sequence;
    int x, y, width, height;
    char *mapping;
    struct pw_thread_loop *loop;
    struct pw_context *context;
    struct pw_core *core;
    struct pw_stream *stream;
    struct spa_hook listener;
    struct spa_video_info_raw format;
    uint8_t *rgb;
    int w, h, running, failed;
    struct ei *ei;
    struct ei_device *pointer, *button, *scroll, *keyboard;
    struct ei_region *region;
    struct xkb_keymap *keys;
} Portal;

static void started(GObject *object, GAsyncResult *result, gpointer data) {
    Portal *p = data;
    GError *error = NULL;
    p->started = xdp_session_start_finish(XDP_SESSION(object), result, &error);
    if (error) { fprintf(stderr, "portal: %s\n", error->message); g_error_free(error); }
    p->done = 1;
}

static void created(GObject *object, GAsyncResult *result, gpointer data) {
    Portal *p = data;
    GError *error = NULL;
    p->session = xdp_portal_create_remote_desktop_session_finish(XDP_PORTAL(object), result, &error);
    if (!p->session) {
        if (error) { fprintf(stderr, "portal: %s\n", error->message); g_error_free(error); }
        p->done = 1;
        return;
    }
    xdp_session_start(p->session, NULL, NULL, started, p);
}

static void stream_state(void *data, enum pw_stream_state old, enum pw_stream_state state,
                         const char *error) {
    Portal *p = data;
    if (state == PW_STREAM_STATE_ERROR ||
        (old >= PW_STREAM_STATE_PAUSED && state == PW_STREAM_STATE_UNCONNECTED)) {
        p->failed = 1;
        pw_thread_loop_signal(p->loop, false);
        if (error) fprintf(stderr, "PipeWire: %s\n", error);
    }
}

static void format_changed(void *data, uint32_t id, const struct spa_pod *param) {
    Portal *p = data;
    if (id != SPA_PARAM_Format || !param) return;
    if (spa_format_video_raw_parse(param, &p->format) < 0) { p->failed = 1; return; }
    uint8_t buffer[512];
    struct spa_pod_builder b = SPA_POD_BUILDER_INIT(buffer, sizeof(buffer));
    const struct spa_pod *buffers = spa_pod_builder_add_object(&b,
        SPA_TYPE_OBJECT_ParamBuffers, SPA_PARAM_Buffers, SPA_PARAM_BUFFERS_dataType,
        SPA_POD_CHOICE_FLAGS_Int((1 << SPA_DATA_MemFd) | (1 << SPA_DATA_MemPtr)));
    pw_stream_update_params(p->stream, &buffers, 1);
}

static void process(void *data) {
    Portal *p = data;
    struct pw_buffer *buf = pw_stream_dequeue_buffer(p->stream);
    if (!buf) return;
    struct spa_buffer *s = buf->buffer;
    uint32_t w = p->format.size.width, h = p->format.size.height;
    if (!s->n_datas || !w || !h || w > 16384 || h > 16384) goto done;
    struct spa_data *d = &s->datas[0];
    if (!d->data || !d->chunk || !d->chunk->size || d->chunk->stride < (int)(4*w) ||
        (d->chunk->flags & SPA_CHUNK_FLAG_CORRUPTED)) goto done;
    size_t bytes = (size_t)(h - 1) * d->chunk->stride + 4*w;
    if (bytes > d->chunk->size || d->chunk->offset > d->maxsize ||
        bytes > d->maxsize - d->chunk->offset) goto done;
    if (p->w != (int)w || p->h != (int)h) {
        uint8_t *rgb = realloc(p->rgb, 3*w*h);
        if (!rgb) { p->failed = 1; goto done; }
        p->w = w;
        p->h = h;
        p->rgb = rgb;
        pw_thread_loop_signal(p->loop, false);
    }
    int red = p->format.format == SPA_VIDEO_FORMAT_BGRA || p->format.format == SPA_VIDEO_FORMAT_BGRx ? 2 : 0;
    for (uint32_t y = 0; y < h; y++) {
        uint8_t *src = (uint8_t *)d->data + d->chunk->offset + (size_t)y*d->chunk->stride;
        uint8_t *dst = p->rgb + 3*w*y;
        for (uint32_t x = 0; x < w; x++, src += 4, dst += 3) {
            dst[0] = src[red]; dst[1] = src[1]; dst[2] = src[2-red];
        }
    }
done:
    pw_stream_queue_buffer(p->stream, buf);
}

static int start_pipewire(Portal *p) {
    static const struct pw_stream_events events = {
        PW_VERSION_STREAM_EVENTS, .state_changed = stream_state,
        .param_changed = format_changed, .process = process
    };
    pw_init(NULL, NULL);
    p->loop = pw_thread_loop_new("eco-screen", NULL);
    if (!p->loop) return 0;
    p->context = pw_context_new(pw_thread_loop_get_loop(p->loop), NULL, 0);
    if (!p->context) return 0;
    int fd = xdp_session_open_pipewire_remote(p->session);
    if (fd < 0) return 0;
    p->core = pw_context_connect_fd(p->context, fd, NULL, 0);
    if (!p->core) return 0;
    p->stream = pw_stream_new(p->core, "Eco desktop", NULL);
    if (!p->stream) return 0;
    pw_stream_add_listener(p->stream, &p->listener, &events, p);
    uint8_t storage[1024];
    struct spa_pod_builder b = SPA_POD_BUILDER_INIT(storage, sizeof(storage));
    const struct spa_pod *format = spa_pod_builder_add_object(&b,
        SPA_TYPE_OBJECT_Format, SPA_PARAM_EnumFormat,
        SPA_FORMAT_mediaType, SPA_POD_Id(SPA_MEDIA_TYPE_video),
        SPA_FORMAT_mediaSubtype, SPA_POD_Id(SPA_MEDIA_SUBTYPE_raw),
        SPA_FORMAT_VIDEO_format, SPA_POD_CHOICE_ENUM_Id(5, SPA_VIDEO_FORMAT_BGRx,
            SPA_VIDEO_FORMAT_BGRx, SPA_VIDEO_FORMAT_BGRA, SPA_VIDEO_FORMAT_RGBx, SPA_VIDEO_FORMAT_RGBA),
        SPA_FORMAT_VIDEO_maxFramerate, SPA_POD_CHOICE_RANGE_Fraction(
            &SPA_FRACTION(60,1), &SPA_FRACTION(1,1), &SPA_FRACTION(60,1)));
    if (pw_stream_connect(p->stream, PW_DIRECTION_INPUT, p->node,
                          PW_STREAM_FLAG_AUTOCONNECT | PW_STREAM_FLAG_MAP_BUFFERS, &format, 1) < 0 ||
        pw_thread_loop_start(p->loop) < 0) return 0;
    p->running = 1;
    return 1;
}

static void load_keyboard(Portal *p, struct ei_device *dev) {
    struct ei_keymap *map = ei_device_keyboard_get_keymap(dev);
    if (!map) return;
    size_t n = ei_keymap_get_size(map);
    if (!n || n > 16*1024*1024) return;
    char *data = mmap(NULL, n, PROT_READ, MAP_PRIVATE, ei_keymap_get_fd(map), 0);
    if (data == MAP_FAILED) return;
    struct xkb_context *ctx = xkb_context_new(XKB_CONTEXT_NO_FLAGS);
    if (ctx) {
        p->keys = xkb_keymap_new_from_buffer(ctx, data, n - (data[n-1] == 0),
                                            XKB_KEYMAP_FORMAT_TEXT_V1, XKB_KEYMAP_COMPILE_NO_FLAGS);
        xkb_context_unref(ctx);
    }
    munmap(data, n);
}

static void resume(Portal *p, struct ei_device *dev) {
    if (!p->pointer && ei_device_has_capability(dev, EI_DEVICE_CAP_POINTER_ABSOLUTE)) {
        struct ei_region *r;
        for (int i = 0; (r = ei_device_get_region(dev, i)); i++) {
            const char *mapping = ei_region_get_mapping_id(r);
            if (p->mapping && mapping ? strcmp(p->mapping, mapping) != 0 :
                ((int)ei_region_get_x(r) != p->x || (int)ei_region_get_y(r) != p->y)) continue;
            p->pointer = ei_device_ref(dev);
            p->region = r;
            break;
        }
    }
    if (!p->button && ei_device_has_capability(dev, EI_DEVICE_CAP_BUTTON)) p->button = ei_device_ref(dev);
    if (!p->scroll && ei_device_has_capability(dev, EI_DEVICE_CAP_SCROLL)) p->scroll = ei_device_ref(dev);
    if (!p->keyboard && ei_device_has_capability(dev, EI_DEVICE_CAP_KEYBOARD)) {
        p->keyboard = ei_device_ref(dev);
        load_keyboard(p, dev);
    }
    ei_device_start_emulating(dev, ++p->sequence);
}

static void pause_device(Portal *p, struct ei_device *dev) {
    if (p->pointer == dev) { p->pointer = ei_device_unref(dev); p->region = NULL; }
    if (p->button == dev) p->button = ei_device_unref(dev);
    if (p->scroll == dev) p->scroll = ei_device_unref(dev);
    if (p->keyboard == dev) {
        p->keyboard = ei_device_unref(dev);
        xkb_keymap_unref(p->keys);
        p->keys = NULL;
    }
}

int eco_portal_fd(Portal *p) { return p->ei ? ei_get_fd(p->ei) : -1; }

void eco_portal_pump(Portal *p) {
    while (g_main_context_iteration(NULL, FALSE)) {}
    if (!p->ei) return;
    ei_dispatch(p->ei);
    struct ei_event *ev;
    while ((ev = ei_get_event(p->ei))) {
        switch (ei_event_get_type(ev)) {
        case EI_EVENT_SEAT_ADDED:
            ei_seat_bind_capabilities(ei_event_get_seat(ev), EI_DEVICE_CAP_POINTER_ABSOLUTE,
                                      EI_DEVICE_CAP_KEYBOARD, EI_DEVICE_CAP_BUTTON, EI_DEVICE_CAP_SCROLL, NULL);
            break;
        case EI_EVENT_DEVICE_RESUMED: resume(p, ei_event_get_device(ev)); break;
        case EI_EVENT_DEVICE_PAUSED: case EI_EVENT_DEVICE_REMOVED: pause_device(p, ei_event_get_device(ev)); break;
        default: break;
        }
        ei_event_unref(ev);
    }
}

void eco_portal_close(Portal *p) {
    if (p->running) pw_thread_loop_stop(p->loop);
    if (p->stream) pw_stream_destroy(p->stream);
    if (p->core) pw_core_disconnect(p->core);
    if (p->context) pw_context_destroy(p->context);
    if (p->loop) pw_thread_loop_destroy(p->loop);
    if (p->pointer) pause_device(p, p->pointer);
    if (p->button) pause_device(p, p->button);
    if (p->scroll) pause_device(p, p->scroll);
    if (p->keyboard) pause_device(p, p->keyboard);
    if (p->ei) ei_unref(p->ei);
    if (p->session) { xdp_session_close(p->session); g_object_unref(p->session); }
    g_clear_object(&p->portal);
    g_free(p->mapping);
    free(p->rgb);
    free(p);
}

Portal *eco_portal_open(void) {
    Portal *p = calloc(1, sizeof(*p));
    if (!p) return NULL;
    p->portal = xdp_portal_new();
    if (!p->portal) goto fail;
    int devices = XDP_DEVICE_KEYBOARD | XDP_DEVICE_POINTER;
    xdp_portal_create_remote_desktop_session(p->portal, devices, XDP_OUTPUT_MONITOR,
        XDP_REMOTE_DESKTOP_FLAG_NONE, XDP_CURSOR_MODE_EMBEDDED, NULL, created, p);
    while (!p->done) g_main_context_iteration(NULL, TRUE);
    if (!p->started || (xdp_session_get_devices(p->session) & devices) != (unsigned)devices) goto fail;
    GVariant *streams = xdp_session_get_streams(p->session);
    if (!streams) goto fail;
    if (g_variant_n_children(streams) != 1) { g_variant_unref(streams); goto fail; }
    GVariant *props;
    g_variant_get_child(streams, 0, "(u@a{sv})", &p->node, &props);
    g_variant_lookup(props, "position", "(ii)", &p->x, &p->y);
    g_variant_lookup(props, "size", "(ii)", &p->width, &p->height);
    g_variant_lookup(props, "mapping_id", "s", &p->mapping);
    g_variant_unref(props);
    g_variant_unref(streams);
    int fd = xdp_session_connect_to_eis(p->session, NULL);
    if (fd >= 0) {
        p->ei = ei_new_sender(NULL);
        if (!p->ei) { close(fd); goto fail; }
        if (ei_setup_backend_fd(p->ei, fd) < 0) goto fail;
    }
    if (!start_pipewire(p)) goto fail;
    pw_thread_loop_lock(p->loop);
    struct timespec deadline;
    pw_thread_loop_get_time(p->loop, &deadline, 5000000000LL);
    while (!p->rgb && !p->failed && pw_thread_loop_timed_wait_full(p->loop, &deadline) == 0) {}
    int ready = p->rgb && !p->failed;
    pw_thread_loop_unlock(p->loop);
    if (!ready) { fprintf(stderr, "PipeWire: no mapped screen frame\n"); goto fail; }
    eco_portal_pump(p);
    return p;
fail:
    eco_portal_close(p);
    return NULL;
}

int eco_portal_frame(Portal *p, int *size, uint8_t *rgb, int capacity) {
    if (xdp_session_get_session_state(p->session) != XDP_SESSION_ACTIVE) return 0;
    pw_thread_loop_lock(p->loop);
    int ok = p->rgb && !p->failed;
    if (ok && rgb) {
        ok = capacity == p->w*p->h*3 && size[0] == p->w && size[1] == p->h;
        if (ok) memcpy(rgb, p->rgb, capacity);
    }
    size[0] = p->w; size[1] = p->h;
    size[2] = p->width > 0 ? p->width : p->w;
    size[3] = p->height > 0 ? p->height : p->h;
    pw_thread_loop_unlock(p->loop);
    return ok;
}

static int evdev_key(struct xkb_keymap *map, xkb_keysym_t sym, xkb_level_index_t level) {
    xkb_keycode_t last = xkb_keymap_max_keycode(map);
    for (xkb_keycode_t code = 8; code <= last; ++code) {
        const xkb_keysym_t *syms;
        if (xkb_keymap_key_get_syms_by_level(map, code, 0, level, &syms) == 1 &&
            *syms == sym) return (int)code-8;
    }
    return -1;
}

int eco_portal_input(Portal *p, int kind, int a, int b) {
    if (xdp_session_get_session_state(p->session) != XDP_SESSION_ACTIVE) return 0;
    struct ei_device *dev = NULL;
    switch (kind) {
    case 0:
        if (!p->ei) xdp_session_pointer_position(p->session, p->node, a, b);
        else if ((dev = p->pointer)) {
            struct ei_region *r = p->region;
            pw_thread_loop_lock(p->loop);
            int w = p->width > 0 ? p->width : p->w;
            int h = p->height > 0 ? p->height : p->h;
            pw_thread_loop_unlock(p->loop);
            if (a < 0 || b < 0 || a >= w || b >= h) return 0;
            double x = ei_region_get_x(r) + (a + .5)*ei_region_get_width(r)/w;
            double y = ei_region_get_y(r) + (b + .5)*ei_region_get_height(r)/h;
            ei_device_pointer_motion_absolute(dev, x, y);
        }
        break;
    case 1:
        if (!p->ei) xdp_session_pointer_button(p->session, BTN_LEFT + a, b);
        else if ((dev = p->button)) ei_device_button_button(dev, BTN_LEFT + a, b);
        break;
    case 2:
        if (!p->ei) {
            if (a) xdp_session_pointer_axis_discrete(p->session, XDP_AXIS_HORIZONTAL_SCROLL, a);
            if (b) xdp_session_pointer_axis_discrete(p->session, XDP_AXIS_VERTICAL_SCROLL, b);
        } else if ((dev = p->scroll)) ei_device_scroll_discrete(dev, a*120, b*120);
        break;
    case 3:
        if (!p->ei) xdp_session_keyboard_key(p->session, TRUE, a, b);
        else if ((dev = p->keyboard) && p->keys) {
            int key = evdev_key(p->keys, a, 0);
            int shift = -1;
            if (key < 0) {
                key = evdev_key(p->keys, a, 1);
                shift = evdev_key(p->keys, XKB_KEY_Shift_L, 0);
                if (key < 0 || shift < 0) return 0;
            }
            if (shift >= 0 && b) ei_device_keyboard_key(dev, shift, true);
            ei_device_keyboard_key(dev, key, b);
            if (shift >= 0 && !b) ei_device_keyboard_key(dev, shift, false);
        } else return 0;
        break;
    }
    if (dev) ei_device_frame(dev, ei_now(p->ei));
    return !p->ei || dev != NULL;
}

// wl-clipboard negotiates the compositor's data-control protocol in the helper's user session.
int eco_portal_clipboard(int set, uint8_t *text, int length) {
    GSubprocess *proc = set ?
        g_subprocess_new(G_SUBPROCESS_FLAGS_STDIN_PIPE, NULL, "wl-copy", "--type",
                         "text/plain;charset=utf-8", NULL) :
        g_subprocess_new(G_SUBPROCESS_FLAGS_STDOUT_PIPE, NULL, "wl-paste", "--no-newline",
                         "--type", "text", NULL);
    if (!proc) return -1;
    int result = -1;
    if (set) {
        GOutputStream *in = g_subprocess_get_stdin_pipe(proc);
        if ((!length || g_output_stream_write_all(in, text, length, NULL, NULL, NULL)) &&
            g_output_stream_close(in, NULL, NULL)) result = 0;
    } else {
        gsize n = 0;
        if (g_input_stream_read_all(g_subprocess_get_stdout_pipe(proc), text, length, &n, NULL, NULL) &&
            n < (gsize)length) result = (int)n;
    }
    if (result < 0) g_subprocess_force_exit(proc);
    if (!g_subprocess_wait_check(proc, NULL, NULL)) result = -1;
    g_object_unref(proc);
    return result;
}
