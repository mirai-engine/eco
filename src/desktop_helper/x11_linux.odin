package main

import "core:c"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"
import "core:unicode/utf8"
import "vendor:x11/xlib"
import dw "../desktop_wire"

foreign import xext "system:Xext"
foreign import xtst "system:Xtst"
foreign import xfixes "system:Xfixes"
foreign import xinput "system:Xi"
foreign import x11lib "system:X11"

// Declarations the vendor binding lacks.
XShmSegmentInfo :: struct {
    shmseg: xlib.XID,
    shmid: c.int,
    shmaddr: rawptr,
    read_only: b32,
}

XFixesCursorImage :: struct {
    x, y: i16,
    width, height, xhot, yhot: u16,
    cursor_serial: c.ulong,
    pixels: [^]c.ulong,
    atom: xlib.Atom,
    name: cstring,
}

@(default_calling_convention="c")
foreign xext {
    XShmQueryExtension :: proc(display: ^xlib.Display) -> b32 ---
    XShmCreateImage :: proc(display: ^xlib.Display, visual: ^xlib.Visual, depth: u32, format: xlib.ImageFormat,
                            data: rawptr, info: ^XShmSegmentInfo, width, height: u32) -> ^xlib.XImage ---
    XShmAttach :: proc(display: ^xlib.Display, info: ^XShmSegmentInfo) -> b32 ---
    XShmDetach :: proc(display: ^xlib.Display, info: ^XShmSegmentInfo) -> b32 ---
    XShmGetImage :: proc(display: ^xlib.Display, drawable: xlib.Drawable, image: ^xlib.XImage, x, y: i32,
                         plane_mask: c.ulong) -> b32 ---
    XShapeCombineRectangles :: proc(display: ^xlib.Display, window: xlib.Window, kind, x, y: c.int, rects: rawptr,
                                    count, op, ordering: c.int) ---
    XShapeCombineMask :: proc(display: ^xlib.Display, window: xlib.Window, kind, x, y: c.int, mask: xlib.Pixmap,
                              op: c.int) ---
}

// XIAddMasterInfo and XIRemoveMasterInfo share their first member; the union has room for each.
XIHierarchyChange :: struct #raw_union {
    add: struct { type: c.int, name: cstring, send_core, enable: b32 },
    remove: struct { type, device, return_mode, return_pointer, return_keyboard: c.int },
}

XIDeviceInfo :: struct {
    id: c.int,
    name: cstring,
    use, attachment: c.int,
    enabled: b32,
    class_count: c.int,
    classes: rawptr,
}

XI_ADD_MASTER :: 1
XI_REMOVE_MASTER :: 2
XI_ATTACH_TO_MASTER :: 1
XI_ALL_MASTERS :: 1
XI_MASTER_POINTER :: 1

@(default_calling_convention="c")
foreign x11lib {
    XGetDefault :: proc(display: ^xlib.Display, program, option: cstring) -> cstring ---
    XCreateBitmapFromData :: proc(display: ^xlib.Display, drawable: xlib.Drawable, data: [^]byte,
                                  width, height: u32) -> xlib.Pixmap ---
}

@(default_calling_convention="c")
foreign xinput {
    XIQueryVersion :: proc(display: ^xlib.Display, major, minor: ^c.int) -> c.int ---
    XIQueryDevice :: proc(display: ^xlib.Display, device: c.int, count: ^c.int) -> [^]XIDeviceInfo ---
    XIFreeDeviceInfo :: proc(info: [^]XIDeviceInfo) ---
    XIChangeHierarchy :: proc(display: ^xlib.Display, changes: [^]XIHierarchyChange, count: c.int) -> c.int ---
    XISetClientPointer :: proc(display: ^xlib.Display, window: xlib.Window, device: c.int) -> c.int ---
    XISetFocus :: proc(display: ^xlib.Display, device: c.int, focus: xlib.Window, time: xlib.Time) -> c.int ---
}

@(default_calling_convention="c")
foreign xtst {
    XTestQueryExtension :: proc(display: ^xlib.Display, event_base, error_base, major, minor: ^i32) -> b32 ---
    XTestFakeMotionEvent :: proc(display: ^xlib.Display, screen, x, y: i32, delay: c.ulong) -> i32 ---
    XTestFakeButtonEvent :: proc(display: ^xlib.Display, button: u32, is_press: b32, delay: c.ulong) -> i32 ---
    XTestFakeKeyEvent :: proc(display: ^xlib.Display, keycode: u32, is_press: b32, delay: c.ulong) -> i32 ---
}

@(default_calling_convention="c")
foreign xfixes {
    XFixesQueryExtension :: proc(display: ^xlib.Display, event_base, error_base: ^i32) -> b32 ---
    XFixesQueryVersion :: proc(display: ^xlib.Display, major, minor: ^i32) -> i32 ---
    XFixesGetCursorImage :: proc(display: ^xlib.Display) -> ^XFixesCursorImage ---
}

XA_ATOM :: xlib.Atom(4)
XA_STRING :: xlib.Atom(31)
NO_SYMBOL :: xlib.KeySym(0)
CLIPBOARD_WAIT :: time.Second

modifier_keysym :: proc(bit: u8) -> uint {
    switch bit {
    case dw.MOD_SHIFT: return X11_KEYSYMS[.Shift]
    case dw.MOD_CTRL: return X11_KEYSYMS[.Control]
    case dw.MOD_ALT: return X11_KEYSYMS[.Alt]
    }
    return X11_KEYSYMS[.Meta]
}

X11_Key :: struct {
    keycode: u32,
    shift: bool,
}

Remap :: struct {
    keycode: u8,
    keysym: uint,
    original: [8]xlib.KeySym,
}

X11 :: struct {
    display: ^xlib.Display,
    screen: i32,
    root, window: xlib.Window,
    has_randr, has_xfixes, has_shm: bool,
    shm: XShmSegmentInfo,
    shm_image: ^xlib.XImage,
    // Core keyboard mapping, refreshed before each key or type request.
    min_keycode, max_keycode, per_keycode: int,
    keymap: [dynamic]xlib.KeySym,
    // Empty keycodes lent to keysyms that the layout lacks; kept until the helper exits so a
    // client reading its events late still translates them.
    spares: [dynamic]u8,
    remaps: [dynamic]Remap,
    next_spare: int,
    clipboard, targets, utf8_string, text_plain, incr, property: xlib.Atom,
    owned: bool,
    clipboard_text: [dynamic]byte,
    own: Own_Pointer,
}

// A second master pointer, driven over a connection whose core requests all go to it.
Own_Pointer :: struct {
    display: ^xlib.Display,
    id: c.int,
    // Holding this pipe open keeps the watcher waiting.
    alive: ^os.File,
    watcher: os.Process,
    label: xlib.Window,
    label_name: string,
    label_x, label_y: int,
}

@(private="file")
last_x11_error: u8

@(private="file")
record_x11_error :: proc "c" (display: ^xlib.Display, event: ^xlib.XErrorEvent) -> i32 {
    last_x11_error = event.error_code
    return 0
}

// Runs the queued requests and reports whether any of them failed since the last check.
x11_failed :: proc(x: ^X11) -> bool {
    xlib.Sync(x.display, false)
    failed := last_x11_error != 0
    last_x11_error = 0
    return failed
}

x11_open :: proc(x: ^X11) -> string {
    xlib.SetErrorHandler(record_x11_error)
    x.display = xlib.OpenDisplay(nil)
    if x.display == nil { return "cannot open the X display in DISPLAY" }
    x.screen = xlib.DefaultScreen(x.display)
    x.root = xlib.DefaultRootWindow(x.display)
    opcode, event_base, error_base, major, minor: i32
    if !XTestQueryExtension(x.display, &event_base, &error_base, &major, &minor) {
        return "the X server lacks the XTEST extension"
    }
    if xlib.QueryExtension(x.display, "XWAYLAND", &opcode, &event_base, &error_base) {
        fmt.eprintln("eco-desktop: warning: this X server is Xwayland; only X11 clients can be seen and driven")
    }
    x.has_randr = bool(xlib.QueryExtension(x.display, "RANDR", &opcode, &event_base, &error_base))
    if XFixesQueryExtension(x.display, &event_base, &error_base) {
        major, minor = 4, 0
        XFixesQueryVersion(x.display, &major, &minor)
        x.has_xfixes = major >= 1
    }
    x.has_shm = bool(XShmQueryExtension(x.display))
    x.window = xlib.CreateSimpleWindow(x.display, x.root, 0, 0, 1, 1, 0, 0, 0)
    xlib.SelectInput(x.display, x.window, {.PropertyChange})
    x.clipboard = xlib.InternAtom(x.display, "CLIPBOARD", false)
    x.targets = xlib.InternAtom(x.display, "TARGETS", false)
    x.utf8_string = xlib.InternAtom(x.display, "UTF8_STRING", false)
    x.text_plain = xlib.InternAtom(x.display, "text/plain;charset=utf-8", false)
    x.incr = xlib.InternAtom(x.display, "INCR", false)
    x.property = xlib.InternAtom(x.display, "ECO_DESKTOP_CLIPBOARD", false)
    if error := x11_load_keymap(x); error != "" { return error }
    for i in 0..=x.max_keycode-x.min_keycode {
        empty := true
        for sym in x.keymap[i*x.per_keycode:][:x.per_keycode] { if sym != NO_SYMBOL { empty = false } }
        if empty { append(&x.spares, u8(x.min_keycode+i)) }
    }
    if len(x.spares) == 0 { append(&x.spares, u8(x.max_keycode)) }
    if x11_failed(x) { return "the X server rejected the helper's setup" }
    return ""
}

x11_close :: proc(x: ^X11) {
    if x.display == nil { return }
    for remap in x.remaps {
        original := remap.original
        xlib.ChangeKeyboardMapping(x.display, i32(remap.keycode), i32(x.per_keycode), &original[0], 1)
    }
    x11_release_shm(x)
    x11_remove_pointer(x)
    xlib.Sync(x.display, false)
    xlib.CloseDisplay(x.display)
    delete(x.keymap)
    delete(x.spares)
    delete(x.remaps)
    delete(x.clipboard_text)
}

x11_fd :: proc(x: ^X11) -> c.int { return c.int(xlib.ConnectionNumber(x.display)) }

x11_pump :: proc(x: ^X11) {
    for xlib.Pending(x.display) > 0 {
        event: xlib.XEvent
        xlib.NextEvent(x.display, &event)
        x11_event(x, &event)
    }
    for x.own.display != nil && xlib.Pending(x.own.display) > 0 {
        event: xlib.XEvent
        xlib.NextEvent(x.own.display, &event)
    }
}

x11_event :: proc(x: ^X11, event: ^xlib.XEvent) {
    #partial switch event.type {
    case .SelectionRequest: x11_serve_selection(x, &event.xselectionrequest)
    case .SelectionClear:
        if event.xselectionclear.selection == x.clipboard {
            x.owned = false
            clear(&x.clipboard_text)
        }
    case .MappingNotify: xlib.RefreshKeyboardMapping(&event.xmapping)
    }
}

backend_monitors :: proc(backend: ^Backend, info: ^dw.Info) -> string {
    if backend.portal != nil { return portal_info(backend.portal, info) }
    x := &backend.x11
    info.backend = .X11
    root_width := int(xlib.DisplayWidth(x.display, x.screen))
    root_height := int(xlib.DisplayHeight(x.display, x.screen))
    if x.has_randr {
        count: i32
        monitors := xlib.XRRGetMonitors(x.display, x.root, true, &count)
        defer if monitors != nil { xlib.Free(monitors) }
        for monitor in monitors[:max(count, 0)] {
            left, top := max(int(monitor.x), 0), max(int(monitor.y), 0)
            right := min(int(monitor.x)+int(monitor.width), root_width, left+65535)
            bottom := min(int(monitor.y)+int(monitor.height), root_height, top+65535)
            if right <= left || bottom <= top || info.count == dw.DESKTOP_MONITORS_MAX { continue }
            name := "monitor"
            if monitor.name != 0 {
                if atom := xlib.GetAtomName(x.display, monitor.name); atom != nil {
                    name = dw.truncate_name(strings.clone(string(atom), context.temp_allocator))
                    xlib.Free(rawptr(atom))
                }
            }
            info.monitors[info.count] = {
                primary = bool(monitor.primary), pixel_width = right-left, pixel_height = bottom-top,
                x = left, y = top, width = right-left, height = bottom-top, name = name,
            }
            info.count += 1
        }
    }
    if info.count == 0 {
        info.monitors[0] = {
            primary = true, pixel_width = min(root_width, 65535), pixel_height = min(root_height, 65535),
            width = min(root_width, 65535), height = min(root_height, 65535), name = "screen",
        }
        info.count = 1
    }
    return ""
}

backend_pointer_position :: proc(backend: ^Backend) -> (x, y: int, known: bool) {
    if backend.portal != nil { return 0, 0, false }
    root, child: xlib.Window
    root_x, root_y, window_x, window_y: i32
    mask: xlib.InputMask
    if !xlib.QueryPointer(backend.x11.display, backend.x11.root, &root, &child, &root_x, &root_y,
                          &window_x, &window_y, &mask) {
        return 0, 0, false
    }
    return int(root_x), int(root_y), true
}

x11_release_shm :: proc(x: ^X11) {
    if x.shm_image == nil { return }
    XShmDetach(x.display, &x.shm)
    x.shm_image.f.destroy_image(x.shm_image)
    posix.shmdt(x.shm.shmaddr)
    x.shm_image = nil
}

// A shared-memory image of the requested size, or nil when MIT-SHM cannot be used.
x11_shm_image :: proc(x: ^X11, width, height: int) -> ^xlib.XImage {
    if !x.has_shm { return nil }
    if x.shm_image != nil && int(x.shm_image.width) == width && int(x.shm_image.height) == height {
        return x.shm_image
    }
    x11_release_shm(x)
    visual := xlib.DefaultVisual(x.display, x.screen)
    depth := u32(xlib.DefaultDepth(x.display, x.screen))
    image := XShmCreateImage(x.display, visual, depth, .ZPixmap, nil, &x.shm, u32(width), u32(height))
    if image == nil { x.has_shm = false; return nil }
    flags := transmute(posix.SHM_Flags)c.int(posix.IPC_CREAT | 0o600)
    x.shm.shmid = c.int(posix.shmget(posix.IPC_PRIVATE, c.size_t(image.bytes_per_line*image.height), flags))
    if x.shm.shmid < 0 {
        image.f.destroy_image(image)
        x.has_shm = false
        return nil
    }
    x.shm.shmaddr = posix.shmat(posix.FD(x.shm.shmid), nil, {})
    attached := x.shm.shmaddr != rawptr(~uintptr(0)) && XShmAttach(x.display, &x.shm) && !x11_failed(x)
    posix.shmctl(posix.FD(x.shm.shmid), .RMID, nil)
    if !attached {
        // A remote X server cannot map this segment; fall back to GetImage for good.
        if x.shm.shmaddr != rawptr(~uintptr(0)) { posix.shmdt(x.shm.shmaddr) }
        image.f.destroy_image(image)
        x.has_shm = false
        return nil
    }
    image.data = x.shm.shmaddr
    x.shm_image = image
    return image
}

backend_grab :: proc(backend: ^Backend, monitor: ^dw.Monitor, cursor: bool, rgb: []byte) -> string {
    if backend.portal != nil {
        size := [4]c.int{c.int(monitor.pixel_width), c.int(monitor.pixel_height), 0, 0}
        if eco_portal_frame(backend.portal, &size[0], raw_data(rgb), c.int(len(rgb))) == 0 {
            return "shared monitor changed or portal closed"
        }
        return ""
    }
    x := &backend.x11
    width, height := monitor.pixel_width, monitor.pixel_height
    image := x11_shm_image(x, width, height)
    owned := false
    if image != nil {
        if !XShmGetImage(x.display, x.root, image, i32(monitor.x), i32(monitor.y), c.ulong(xlib.AllPlanes)) ||
           x11_failed(x) {
            return "cannot capture the X screen"
        }
    } else {
        image = xlib.GetImage(x.display, x.root, i32(monitor.x), i32(monitor.y), u32(width), u32(height),
                              xlib.AllPlanes, .ZPixmap)
        if image == nil || x11_failed(x) { return "cannot capture the X screen" }
        owned = true
    }
    defer if owned { image.f.destroy_image(image) }
    if image.bits_per_pixel != 32 || image.red_mask != 0xff0000 || image.green_mask != 0xff00 ||
       image.blue_mask != 0xff || image.byte_order != 0 || int(image.width) != width || int(image.height) != height {
        return "unsupported X visual: eco-desktop needs 24-bit TrueColor with 32-bit pixels"
    }
    stride := int(image.bytes_per_line)
    bgrx_to_rgb(([^]byte)(image.data)[:stride*height], stride, width, height, rgb)
    if cursor && x.has_xfixes {
        if image := XFixesGetCursorImage(x.display); image != nil {
            defer xlib.Free(image)
            count := int(image.width)*int(image.height)
            pixels := make([]u32, count, context.temp_allocator)
            // XFixes stores 32-bit ARGB in each unsigned long.
            for i in 0..<count { pixels[i] = u32(image.pixels[i]) }
            blend_cursor(rgb, width, height, pixels, int(image.width), int(image.height),
                         int(image.x)-int(image.xhot)-monitor.x, int(image.y)-int(image.yhot)-monitor.y)
        }
    }
    return ""
}

backend_flush :: proc(backend: ^Backend) {
    if backend.portal != nil { return }
    if backend.x11.own.display != nil { xlib.Sync(backend.x11.own.display, false) }
    xlib.Sync(backend.x11.display, false)
}

backend_steps :: proc(backend: ^Backend, steps: []Pointer_Step) -> string {
    for step in steps {
        a, b := int(step.x), int(step.y)
        #partial switch step.kind {
        case .Move:
            if backend.portal != nil {
                if error := portal_input(backend.portal, 0, a, b); error != "" { return error }
            } else {
                XTestFakeMotionEvent(backend.x11.own.display, -1, i32(a), i32(b), 0)
            }
        case .Down, .Up:
            down := step.kind == .Down
            if backend.portal != nil {
                if error := portal_input(backend.portal, 1, int(step.button), int(down)); error != "" { return error }
            } else {
                numbers := [dw.Button]u32{.Left = 1, .Middle = 2, .Right = 3}
                XTestFakeButtonEvent(backend.x11.own.display, numbers[dw.Button(step.button)], b32(down), 0)
            }
        case .Scroll:
            if backend.portal != nil {
                if error := portal_input(backend.portal, 2, a, b); error != "" { return error }
                continue
            }
            // Buttons 4/5 scroll up/down and 6/7 left/right, one press per notch.
            for i in 0..<abs(b) + abs(a) {
                button: u32 = (5 if b > 0 else 4) if i < abs(b) else (7 if a > 0 else 6)
                XTestFakeButtonEvent(backend.x11.own.display, button, true, 0)
                XTestFakeButtonEvent(backend.x11.own.display, button, false, 0)
            }
        }
    }
    return ""
}

REMOVE_POINTER :: "--remove-pointer"
POINTER_NAME :: "Eco remote "

// Masters outlive the client that made them. Removes those of a helper, and of helpers that are gone.
x11_sweep_pointers :: proc(display: ^xlib.Display, helper: int) {
    count: c.int
    devices := XIQueryDevice(display, XI_ALL_MASTERS, &count)
    defer if devices != nil { XIFreeDeviceInfo(devices) }
    for device in devices[:max(count, 0)] {
        name := string(device.name)
        if device.use != XI_MASTER_POINTER || !strings.has_prefix(name, POINTER_NAME) { continue }
        pid, ok := strconv.parse_int(strings.trim_suffix(name[len(POINTER_NAME):], " pointer"), 10)
        if !ok || pid <= 0 || pid != helper && posix.kill(posix.pid_t(pid), .NONE) == .OK { continue }
        // The virtual core pair always has the ids 2 and 3.
        change := XIHierarchyChange{remove = {XI_REMOVE_MASTER, device.id, XI_ATTACH_TO_MASTER, 2, 3}}
        XIChangeHierarchy(display, &change, 1)
    }
    xlib.Sync(display, false)
}

// `eco-desktop --remove-pointer PID` waits for the helper that started it to end, however it does.
watch_pointer :: proc(pid: string) {
    helper, ok := strconv.parse_int(pid, 10)
    if !ok { fail(USAGE) }
    buffer: [16]byte
    for {
        n, error := os.read(os.stdin, buffer[:])
        if n <= 0 || error != nil { break }
    }
    xlib.SetErrorHandler(record_x11_error)
    display := xlib.OpenDisplay(nil)
    if display == nil { return }
    x11_sweep_pointers(display, helper)
    xlib.CloseDisplay(display)
}

backend_open_pointer :: proc(backend: ^Backend, pointer: ^Pointer) -> string {
    pointer.direct = 1
    x := &backend.x11
    if backend.portal != nil || x.own.display != nil { return "" }
    own := &x.own
    own.display = xlib.OpenDisplay(nil)
    if own.display == nil { return "cannot open a second connection to the X display" }
    major, minor: c.int = 2, 0
    opcode, event_base, error_base: i32
    // Asked for by name first: without XInput the version request would only fail.
    if !xlib.QueryExtension(own.display, "XInputExtension", &opcode, &event_base, &error_base) ||
       XIQueryVersion(own.display, &major, &minor) != 0 || major < 2 {
        x11_remove_pointer(x)
        return "the X server lacks XInput 2, which gives the remote side a pointer of its own"
    }
    helper := os.get_pid()
    x11_sweep_pointers(own.display, helper)
    x11_watch_self(own, helper)
    name := fmt.ctprintf("%s%d", POINTER_NAME, helper)
    change := XIHierarchyChange{add = {XI_ADD_MASTER, name, true, true}}
    XIChangeHierarchy(own.display, &change, 1)
    count: c.int
    devices := XIQueryDevice(own.display, XI_ALL_MASTERS, &count)
    defer if devices != nil { XIFreeDeviceInfo(devices) }
    for device in devices[:max(count, 0)] {
        if device.use != XI_MASTER_POINTER || string(device.name) != fmt.tprintf("%s pointer", name) { continue }
        own.id = device.id
        XISetClientPointer(own.display, 0, device.id)
        // Its keyboard only lends modifiers to clicks; typing stays with the one keyboard focus.
        XISetFocus(own.display, device.attachment, 0, xlib.CurrentTime)
        if pointer.placed != 0 {
            XTestFakeMotionEvent(own.display, -1, i32(pointer.x), i32(pointer.y), 0)
        }
    }
    xlib.Sync(own.display, false)
    if own.id == 0 || x11_failed(x) {
        x11_remove_pointer(x)
        return "the X server gave no second pointer"
    }
    return ""
}

x11_watch_self :: proc(own: ^Own_Pointer, helper: int) {
    path, path_error := os.get_executable_path(context.temp_allocator)
    read, write, pipe_error := os.pipe()
    if path_error != nil || pipe_error != nil { return }
    process, error := os.process_start({command = {path, REMOVE_POINTER, fmt.tprint(helper)}, stdin = read})
    os.close(read)
    if error != nil { os.close(write); return }
    own.watcher, own.alive = process, write
}

x11_remove_pointer :: proc(x: ^X11) {
    own := &x.own
    if own.display == nil { return }
    if own.label != 0 { xlib.DestroyWindow(x.display, own.label) }
    if own.id != 0 { x11_sweep_pointers(own.display, os.get_pid()) }
    xlib.CloseDisplay(own.display)
    if own.alive != nil {
        os.close(own.alive)
        _, _ = os.process_wait(own.watcher, time.Second)
    }
    delete(own.label_name)
    own^ = {}
}

backend_hide_pointer :: proc(backend: ^Backend) {
    if backend.portal == nil { x11_remove_pointer(&backend.x11) }
}

// The X server already draws the second pointer, so only the name goes beside it.
backend_show_pointer :: proc(backend: ^Backend, x, y: int, name: string) {
    if backend.portal != nil || backend.x11.own.display == nil { return }
    b := &backend.x11
    own := &b.own
    if own.label == 0 || own.label_name != name {
        if own.label != 0 { xlib.DestroyWindow(b.display, own.label) }
        delete(own.label_name)
        own.label_name = strings.clone(name)
        own.label = x11_label(b, name)
        own.label_x = -1
    }
    if own.label == 0 || own.label_x == x && own.label_y == y { return }
    own.label_x, own.label_y = x, y
    xlib.MoveWindow(b.display, own.label, i32(x-POINTER_TIP), i32(y-POINTER_TIP))
    xlib.MapRaised(b.display, own.label)
    xlib.Flush(b.display)
}

x11_label :: proc(x: ^X11, name: string) -> xlib.Window {
    pixels := make([]u32, POINTER_PIXELS, context.temp_allocator)
    width, height: c.int
    if eco_pointer_draw(strings.clone_to_cstring(name, context.temp_allocator), 0, x11_scale(x), raw_data(pixels),
                        c.int(len(pixels)), &width, &height) == 0 { return 0 }
    // With a compositor the edges are smooth. Without one the window is cut to its solid pixels.
    info: xlib.XVisualInfo
    smooth: b32 = xlib.GetSelectionOwner(x.display, xlib.InternAtom(x.display, fmt.ctprintf("_NET_WM_CM_S%d", x.screen), false)) != 0 &&
              xlib.MatchVisualInfo(x.display, x.screen, 32, xlib.TrueColor, &info)
    visual, depth := xlib.DefaultVisual(x.display, x.screen), xlib.DefaultDepth(x.display, x.screen)
    attributes := xlib.XSetWindowAttributes{override_redirect = true}
    mask := xlib.WindowAttributeMask{.CWOverrideRedirect, .CWBackPixel, .CWBorderPixel}
    if smooth {
        visual, depth = info.visual, 32
        attributes.colormap = xlib.CreateColormap(x.display, x.root, visual, .AllocNone)
        mask += {.CWColormap}
    }
    window := xlib.CreateWindow(x.display, x.root, 0, 0, u32(width), u32(height), 0, depth, .InputOutput, visual, mask,
                                &attributes)
    // Clicks pass through: the window has no input area.
    XShapeCombineRectangles(x.display, window, 2, 0, 0, nil, 0, 0, 0)
    if !smooth {
        shape := make([]byte, (width+7)/8*height, context.temp_allocator)
        for pixel, i in pixels[:width*height] {
            column, row := c.int(i)%width, c.int(i)/width
            if pixel>>24 >= 128 { shape[row*((width+7)/8) + column/8] |= 1 << uint(column%8) }
            if a := pixel>>24; a > 0 && a < 255 {
                // Undo the premultiplication: what stays is solid.
                pixels[i] = min(255, (pixel>>16&255)*255/a)<<16 | min(255, (pixel>>8&255)*255/a)<<8 |
                            min(255, (pixel&255)*255/a)
            }
        }
        bitmap := XCreateBitmapFromData(x.display, window, raw_data(shape), u32(width), u32(height))
        XShapeCombineMask(x.display, window, 0, 0, 0, bitmap, 0)
        xlib.FreePixmap(x.display, bitmap)
    }
    // As its background, so the server repaints it by itself.
    picture := xlib.CreatePixmap(x.display, window, u32(width), u32(height), u32(depth))
    gc := xlib.CreateGC(x.display, picture, {}, nil)
    image := xlib.CreateImage(x.display, visual, u32(depth), .ZPixmap, 0, raw_data(pixels), u32(width), u32(height),
                              32, 4*width)
    if image != nil {
        xlib.PutImage(x.display, picture, gc, image, 0, 0, 0, 0, u32(width), u32(height))
        image.data = nil  // Not Xlib's to free.
        image.f.destroy_image(image)
    }
    xlib.FreeGC(x.display, gc)
    xlib.SetWindowBackgroundPixmap(x.display, window, picture)
    xlib.FreePixmap(x.display, picture)
    if attributes.colormap != 0 { xlib.FreeColormap(x.display, attributes.colormap) }
    return window
}

// Desktops publish their scale as the Xft.dpi resource.
x11_scale :: proc(x: ^X11) -> f64 {
    text := XGetDefault(x.display, "Xft", "dpi")
    dpi, ok := strconv.parse_f64(string(text) if text != nil else "")
    return clamp(dpi/96, 1, 4) if ok else 1
}

// Whether a window, or one that holds it, belongs to the eco-tray beside this helper.
x11_own_window :: proc(x: ^X11, window: xlib.Window) -> bool {
    window := window
    for window > 1 && window != x.root {
        type: xlib.Atom
        format: i32
        count, after: uint
        data: [^]u8
        pid := xlib.InternAtom(x.display, "_NET_WM_PID", false)
        if xlib.GetWindowProperty(x.display, window, pid, 0, 1, false, 6, &type, &format, &count, &after, &data) == 0 &&
           data != nil {
            owner := (^c.ulong)(data)^ if count == 1 && format == 32 else 0
            xlib.Free(data)
            if owner != 0 { return is_tray(int(owner)) }
        }
        root, parent: xlib.Window
        children: [^]xlib.Window
        total: u32
        if !xlib.QueryTree(x.display, window, &root, &parent, &children, &total) { break }
        if children != nil { xlib.Free(children) }
        window = parent
    }
    return false
}

is_tray :: proc(pid: int) -> bool {
    mine, mine_error := os.get_executable_path(context.temp_allocator)
    path, error := os.read_link(fmt.tprintf("/proc/%d/exe", pid), context.temp_allocator)
    // An update replaces the file under a running program.
    return mine_error == nil && error == nil &&
           strings.trim_suffix(path, " (deleted)") == fmt.tprintf("%s/eco-tray", filepath.dir(mine))
}

backend_seen :: proc(backend: ^Backend, x, y: int) -> (seen: Seen_Set) {
    // Wayland does not say what is under the pointer.
    if backend.portal != nil { return }
    b := &backend.x11
    // Down through the frames of the window manager to the innermost window at the point.
    window := b.root
    for {
        child: xlib.Window
        at_x, at_y: i32
        if !xlib.TranslateCoordinates(b.display, b.root, window, i32(x), i32(y), &at_x, &at_y, &child) ||
           child == 0 { break }
        window = child
    }
    if x11_own_window(b, window) { seen += {.Own_Window} }
    _ = x11_failed(b)  // The window may be gone by now.
    return
}

backend_own_focus :: proc(backend: ^Backend) -> bool {
    if backend.portal != nil { return false }
    focus: xlib.Window
    revert: xlib.FocusRevert
    xlib.GetInputFocus(backend.x11.display, &focus, &revert)
    own := x11_own_window(&backend.x11, focus)
    _ = x11_failed(&backend.x11)
    return own
}

x11_load_keymap :: proc(x: ^X11) -> string {
    low, high, per: i32
    xlib.DisplayKeycodes(x.display, &low, &high)
    if low < 8 || high > 255 || high < low { return "invalid X keyboard mapping" }
    syms := xlib.GetKeyboardMapping(x.display, xlib.KeyCode(low), high-low+1, &per)
    if syms == nil || per < 1 || per > 8 { return "cannot read the X keyboard mapping" }
    defer xlib.Free(syms)
    x.min_keycode, x.max_keycode, x.per_keycode = int(low), int(high), int(per)
    resize(&x.keymap, int(high-low+1)*int(per))
    copy(x.keymap[:], syms[:len(x.keymap)])
    return ""
}

// The keycode producing a keysym at level 0 (or level 1 when Shift is allowed).
x11_find :: proc(x: ^X11, keysym: uint, allow_shift: bool) -> (keycode: u32, shift, found: bool) {
    for level in 0..<(2 if allow_shift else 1) {
        if level >= x.per_keycode { break }
        for i in 0..=x.max_keycode-x.min_keycode {
            if uint(x.keymap[i*x.per_keycode+level]) == keysym {
                return u32(x.min_keycode+i), level == 1, true
            }
        }
    }
    return
}

// Lends a spare keycode to a keysym missing from the layout.
x11_remap :: proc(x: ^X11, keysym: uint) -> (u32, string) {
    for remap in x.remaps {
        if remap.keysym == keysym { return u32(remap.keycode), "" }
    }
    keycode := x.spares[x.next_spare % len(x.spares)]
    x.next_spare += 1
    slot := -1
    for remap, i in x.remaps { if remap.keycode == keycode { slot = i } }
    if slot < 0 {
        remap := Remap{keycode = keycode}
        index := (int(keycode)-x.min_keycode)*x.per_keycode
        copy(remap.original[:], x.keymap[index:][:x.per_keycode])
        append(&x.remaps, remap)
        slot = len(x.remaps)-1
    }
    syms: [8]xlib.KeySym
    for i in 0..<x.per_keycode { syms[i] = xlib.KeySym(keysym) }
    xlib.ChangeKeyboardMapping(x.display, i32(keycode), i32(x.per_keycode), &syms[0], 1)
    if x11_failed(x) { return 0, "cannot change the X keyboard mapping" }
    x.remaps[slot].keysym = keysym
    copy(x.keymap[(int(keycode)-x.min_keycode)*x.per_keycode:][:x.per_keycode], syms[:x.per_keycode])
    return u32(keycode), ""
}

x11_key :: proc(x: ^X11, keysym: uint, allow_shift: bool) -> (X11_Key, string) {
    if keycode, shift, found := x11_find(x, keysym, allow_shift); found { return {keycode, shift}, "" }
    keycode, error := x11_remap(x, keysym)
    return {keycode = keycode}, error
}

backend_resolve_key :: proc(backend: ^Backend, key: dw.Key) -> (X11_Key, string) {
    if backend.portal != nil {
        sym := X11_KEYSYMS[dw.Named_Key(key.named)] if key.named != 0 else char_keysym(key.char)
        return {keycode = u32(sym)}, ""
    }
    x := &backend.x11
    if error := x11_load_keymap(x); error != "" { return {}, error }
    keysym := X11_KEYSYMS[dw.Named_Key(key.named)] if key.named != 0 else char_keysym(key.char)
    return x11_key(x, keysym, false)
}

x11_press :: proc(x: ^X11, keycode: u32, down: bool) {
    XTestFakeKeyEvent(x.display, keycode, b32(down), 0)
    // A click takes its modifiers from the keyboard paired with its pointer.
    index := (int(keycode)-x.min_keycode)*x.per_keycode
    if x.own.display == nil || index < 0 || index >= len(x.keymap) { return }
    if sym := uint(x.keymap[index]); sym >= 0xffe1 && sym <= 0xffee {
        XTestFakeKeyEvent(x.own.display, keycode, b32(down), 0)
        xlib.Sync(x.own.display, false)
    }
}

backend_tap :: proc(backend: ^Backend, key: X11_Key) -> string {
    if backend.portal != nil {
        if error := backend_key_state(backend, key, true); error != "" { return error }
        return backend_key_state(backend, key, false)
    }
    x := &backend.x11
    shift: X11_Key
    if key.shift {
        error: string
        if shift, error = x11_key(x, X11_KEYSYMS[.Shift], false); error != "" { return error }
        x11_press(x, shift.keycode, true)
    }
    x11_press(x, key.keycode, true)
    x11_press(x, key.keycode, false)
    if key.shift { x11_press(x, shift.keycode, false) }
    return ""
}

backend_modifier :: proc(backend: ^Backend, bit: u8, down: bool) -> string {
    if backend.portal != nil { return portal_input(backend.portal, 3, int(modifier_keysym(bit)), int(down)) }
    x := &backend.x11
    if len(x.keymap) == 0 {
        if error := x11_load_keymap(x); error != "" { return error }
    }
    key, error := x11_key(x, modifier_keysym(bit), false)
    if error != "" { return error }
    x11_press(x, key.keycode, down)
    return ""
}

backend_type :: proc(backend: ^Backend, text: string) -> string {
    if backend.portal != nil {
        for char in text {
            sym := char_keysym(char)
            if char == '\n' || char == '\r' { sym = X11_KEYSYMS[.Return] }
            if char == '\t' { sym = X11_KEYSYMS[.Tab] }
            if error := backend_tap(backend, {keycode = u32(sym)}); error != "" { return error }
        }
        return ""
    }
    x := &backend.x11
    if error := x11_load_keymap(x); error != "" { return error }
    defer xlib.Sync(x.display, false)
    count := 0
    for char, i in text {
        if char == '\r' && i+1 < len(text) && text[i+1] == '\n' { continue }
        keysym: uint
        switch char {
        case '\n', '\r': keysym = X11_KEYSYMS[.Return]
        case '\t': keysym = X11_KEYSYMS[.Tab]
        case: keysym = char_keysym(char)
        }
        key, error := x11_key(x, keysym, true)
        if error != "" { return error }
        if error = backend_tap(backend, key); error != "" { return error }
        count += 1
        if count % 32 == 0 { xlib.Sync(x.display, false) }
    }
    return ""
}

// Waits for an event of one type on the helper window, serving everything else meanwhile.
x11_wait :: proc(x: ^X11, type: xlib.EventType, atom: xlib.Atom, deadline: time.Tick) -> (event: xlib.XEvent, ok: bool) {
    for {
        for xlib.Pending(x.display) > 0 {
            xlib.NextEvent(x.display, &event)
            if event.type == type && event.xany.window == x.window {
                if type != .PropertyNotify ||
                   (event.xproperty.atom == atom && event.xproperty.state == .PropertyNewValue) {
                    return event, true
                }
                continue
            }
            x11_event(x, &event)
        }
        left := time.tick_diff(time.tick_now(), deadline)
        if left <= 0 { return {}, false }
        descriptor := posix.pollfd{fd = posix.FD(x11_fd(x)), events = {.IN}}
        posix.poll(&descriptor, 1, c.int(max(1, time.duration_milliseconds(left))))
    }
}

latin1_to_utf8 :: proc(data: []byte, out: ^[dynamic]byte) {
    for b in data {
        buffer, n := utf8.encode_rune(rune(b))
        append(out, ..buffer[:n])
    }
}

backend_clipboard_get :: proc(backend: ^Backend, out: ^[dynamic]byte) -> string {
    if backend.portal != nil {
        resize(out, dw.DESKTOP_CLIPBOARD_GET_MAX+1)
        n := eco_portal_clipboard(0, raw_data(out^), c.int(len(out^)))
        if n < 0 { return "wl-paste failed or clipboard exceeds 1 MiB" }
        resize(out, int(n))
        return ""
    }
    x := &backend.x11
    if x.owned {
        append(out, ..x.clipboard_text[:])
        return ""
    }
    if xlib.GetSelectionOwner(x.display, x.clipboard) == 0 { return "" }
    deadline := time.tick_add(time.tick_now(), CLIPBOARD_WAIT)
    for target in ([2]xlib.Atom{x.utf8_string, XA_STRING}) {
        xlib.DeleteProperty(x.display, x.window, x.property)
        xlib.ConvertSelection(x.display, x.clipboard, target, x.property, x.window, xlib.CurrentTime)
        event, ok := x11_wait(x, .SelectionNotify, 0, deadline)
        if !ok { return "the clipboard owner did not answer" }
        if event.xselection.property == 0 { continue }
        latin1 := target == XA_STRING
        type, error := x11_read_property(x, out, latin1)
        if error != "" { return error }
        if type != x.incr { return "" }
        for {
            if _, ok = x11_wait(x, .PropertyNotify, x.property, deadline); !ok {
                return "the clipboard owner stopped sending"
            }
            size := len(out)
            if _, error = x11_read_property(x, out, latin1); error != "" { return error }
            if len(out) == size { return "" }
        }
    }
    return ""
}

// Appends and deletes the helper's clipboard property; INCR transfers announce themselves.
x11_read_property :: proc(x: ^X11, out: ^[dynamic]byte, latin1: bool) -> (type: xlib.Atom, error: string) {
    format: i32
    count, after: uint
    data: [^]u8
    longs := (dw.DESKTOP_CLIPBOARD_GET_MAX - len(out))/4 + 1
    if xlib.GetWindowProperty(x.display, x.window, x.property, 0, longs, true, 0, &type, &format, &count,
                              &after, &data) != 0 {
        return 0, "cannot read the clipboard"
    }
    defer if data != nil { xlib.Free(data) }
    if type == x.incr { return }
    if after > 0 || len(out)+int(count) > dw.DESKTOP_CLIPBOARD_GET_MAX {
        return 0, "the clipboard holds more than 1 MiB of text"
    }
    if count > 0 && format != 8 { return 0, "the clipboard does not hold text" }
    if latin1 { latin1_to_utf8(data[:count], out) } else { append(out, ..data[:count]) }
    return
}

backend_clipboard_set :: proc(backend: ^Backend, text: []byte) -> string {
    if backend.portal != nil {
        if eco_portal_clipboard(1, raw_data(text), c.int(len(text))) < 0 { return "wl-copy failed" }
        return ""
    }
    x := &backend.x11
    clear(&x.clipboard_text)
    append(&x.clipboard_text, ..text)
    // ICCCM wants a real timestamp: a zero-length append yields one through PropertyNotify.
    xlib.ChangeProperty(x.display, x.window, x.property, XA_STRING, 8, xlib.PropModeAppend, nil, 0)
    stamp := xlib.Time(xlib.CurrentTime)
    if event, ok := x11_wait(x, .PropertyNotify, x.property, time.tick_add(time.tick_now(), CLIPBOARD_WAIT)); ok {
        stamp = event.xproperty.time
    }
    xlib.SetSelectionOwner(x.display, x.clipboard, x.window, stamp)
    if xlib.GetSelectionOwner(x.display, x.clipboard) != x.window {
        xlib.SetSelectionOwner(x.display, x.clipboard, x.window, xlib.CurrentTime)
    }
    x.owned = xlib.GetSelectionOwner(x.display, x.clipboard) == x.window
    return "" if x.owned else "cannot take the X clipboard"
}

x11_serve_selection :: proc(x: ^X11, request: ^xlib.XSelectionRequestEvent) {
    reply := xlib.XEvent{xselection = {
        type = .SelectionNotify, display = x.display, requestor = request.requestor,
        selection = request.selection, target = request.target, time = request.time,
    }}
    property := request.property if request.property != 0 else request.target
    if x.owned && request.selection == x.clipboard {
        switch request.target {
        case x.targets:
            atoms := [4]c.long{c.long(x.targets), c.long(x.utf8_string), c.long(x.text_plain), c.long(XA_STRING)}
            xlib.ChangeProperty(x.display, request.requestor, property, XA_ATOM, 32, xlib.PropModeReplace,
                                &atoms[0], len(atoms))
            reply.xselection.property = property
        case x.utf8_string, x.text_plain:
            xlib.ChangeProperty(x.display, request.requestor, property, request.target, 8, xlib.PropModeReplace,
                                raw_data(x.clipboard_text), i32(len(x.clipboard_text)))
            reply.xselection.property = property
        case XA_STRING:
            latin1 := make([dynamic]byte, 0, len(x.clipboard_text), context.temp_allocator)
            for char in string(x.clipboard_text[:]) { append(&latin1, byte(char) if char <= 0xff else '?') }
            xlib.ChangeProperty(x.display, request.requestor, property, XA_STRING, 8, xlib.PropModeReplace,
                                raw_data(latin1), i32(len(latin1)))
            reply.xselection.property = property
        }
    }
    xlib.SendEvent(x.display, request.requestor, false, {}, &reply)
    xlib.Flush(x.display)
}

backend_key_state :: proc(backend: ^Backend, key: Resolved_Key, down: bool) -> string {
    if backend.portal != nil { return portal_input(backend.portal, 3, int(key.keycode), int(down)) }
    x11_press(&backend.x11, key.keycode, down)
    return ""
}
