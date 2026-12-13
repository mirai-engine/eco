package main

import "core:c"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sys/linux"
import dw "../desktop_wire"

foreign import desktop "../../.eco-deps/libeco_desktop.a"

@(default_calling_convention="c")
foreign desktop {
    eco_check_private_dir :: proc(name: cstring) -> c.int ---
    eco_lock_local :: proc(name: cstring) -> c.int ---
    eco_prepare_socket :: proc(name: cstring) -> c.int ---
    eco_unlink :: proc(name: cstring) -> c.int ---
}

@(default_calling_convention="c")
foreign desktop {
    eco_portal_open :: proc() -> rawptr ---
    eco_portal_close :: proc(p: rawptr) ---
    eco_portal_fd :: proc(p: rawptr) -> c.int ---
    eco_portal_pump :: proc(p: rawptr) ---
    eco_portal_frame :: proc(p: rawptr, size: [^]c.int, rgb: [^]byte, capacity: c.int) -> c.int ---
    eco_portal_input :: proc(p: rawptr, kind, a, b: c.int) -> c.int ---
    eco_portal_clipboard :: proc(set: c.int, text: [^]byte, length: c.int) -> c.int ---
}

portal_open :: proc(backend: ^Backend) -> string {
    backend.portal = eco_portal_open()
    if backend.portal == nil { return "Wayland needs ScreenCast and RemoteDesktop permission, PipeWire and a portal backend" }
    return ""
}

portal_info :: proc(p: rawptr, info: ^dw.Info) -> string {
    size: [4]c.int
    if eco_portal_frame(p, &size[0], nil, 0) == 0 { return "portal frame unavailable or session closed" }
    info.backend, info.count = .Portal, 1
    info.monitors[0] = {primary = true, name = "Shared monitor", pixel_width = int(size[0]),
                        pixel_height = int(size[1]), width = int(size[2]), height = int(size[3])}
    return ""
}

portal_input :: proc(p: rawptr, kind, a, b: int) -> string {
    if eco_portal_input(p, c.int(kind), c.int(a), c.int(b)) == 0 {
        return "portal input device or key unavailable"
    }
    return ""
}

Backend :: struct {
    x11: X11,
    portal: rawptr,
}

backend_open :: proc(backend: ^Backend, name: string) -> string {
    switch name {
    case "", "auto":
        if os.get_env("WAYLAND_DISPLAY", context.temp_allocator) != "" { return portal_open(backend) }
        if os.get_env("DISPLAY", context.temp_allocator) == "" {
            return "no graphical session: set DISPLAY (e.g. Xvfb :99) or WAYLAND_DISPLAY"
        }
    case "x11":
        if os.get_env("DISPLAY", context.temp_allocator) == "" { return "--backend x11 needs DISPLAY" }
    case "portal": return portal_open(backend)
    case: return "--backend must be auto, x11 or portal"
    }
    return x11_open(&backend.x11)
}

backend_close :: proc(backend: ^Backend) {
    if backend.portal != nil { eco_portal_close(backend.portal); return }
    x11_close(&backend.x11)
}
backend_fd :: proc(backend: ^Backend) -> c.int {
    if backend.portal != nil { return eco_portal_fd(backend.portal) }
    return x11_fd(&backend.x11)
}
backend_timeout :: proc() -> c.int { return 1000 }
backend_pump :: proc(backend: ^Backend) {
    if backend.portal != nil { eco_portal_pump(backend.portal); return }
    x11_pump(&backend.x11)
}

Resolved_Key :: X11_Key

// The lock file keeps a second helper off a live socket; the socket replaces a stale one.
listen_endpoint :: proc(path: string) -> c.int {
    parent := filepath.dir(path)
    if !filepath.is_abs(path) || strings.index_byte(path, 0) >= 0 ||
       eco_check_private_dir(strings.clone_to_cstring(parent, context.temp_allocator)) != 1 {
        fail("use an absolute socket path in a private directory owned by this user")
    }
    name := strings.clone_to_cstring(path, context.temp_allocator)
    if eco_lock_local(strings.clone_to_cstring(strings.concatenate({path, ".lock"}, context.temp_allocator),
                                              context.temp_allocator)) < 0 {
        fail("another process owns the desktop socket")
    }
    if eco_prepare_socket(name) != 0 { fail("cannot prepare the desktop socket") }
    listener := eco_listen_local(name)
    if listener < 0 { fail("cannot listen on the desktop socket") }
    return listener
}

unlisten_endpoint :: proc(path: string) {
    eco_unlink(strings.clone_to_cstring(path, context.temp_allocator))
}

// Only processes of this user may drive the desktop.
peer_allowed :: proc(fd: c.int) -> bool {
    Ucred :: struct { pid: i32, uid: u32, gid: u32 }
    credentials: Ucred
    size := u32(size_of(Ucred))
    SOL_SOCKET :: 1
    SO_PEERCRED :: 17
    result := linux.syscall(linux.SYS_getsockopt, fd, SOL_SOCKET, SO_PEERCRED, &credentials, &size)
    return result == 0 && size == size_of(Ucred) && credentials.uid == u32(linux.geteuid())
}
