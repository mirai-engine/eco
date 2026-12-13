package main

import "core:c"
import "core:fmt"
import "core:strings"
import "core:sys/posix"
import "core:time"
import "core:unicode/utf8"
import "vendor:x11/xlib"
import dw "../desktop_wire"

foreign import xext "system:Xext"
foreign import xtst "system:Xtst"
foreign import xfixes "system:Xfixes"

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
    if backend.portal == nil { xlib.Sync(backend.x11.display, false) }
}

backend_move :: proc(backend: ^Backend, x, y: int) -> string {
    if backend.portal != nil { return portal_input(backend.portal, 0, x, y) }
    XTestFakeMotionEvent(backend.x11.display, -1, i32(x), i32(y), 0)
    return ""
}

backend_button :: proc(backend: ^Backend, button: dw.Button, down: bool) -> string {
    if backend.portal != nil { return portal_input(backend.portal, 1, int(button), int(down)) }
    numbers := [dw.Button]u32{.Left = 1, .Middle = 2, .Right = 3}
    XTestFakeButtonEvent(backend.x11.display, numbers[button], b32(down), 0)
    return ""
}

backend_scroll :: proc(backend: ^Backend, dx, dy: int) -> string {
    if backend.portal != nil { return portal_input(backend.portal, 2, dx, dy) }
    // Buttons 4/5 scroll up/down and 6/7 left/right, one press per notch.
    for i in 0..<abs(dy) + abs(dx) {
        button: u32 = (5 if dy > 0 else 4) if i < abs(dy) else (7 if dx > 0 else 6)
        XTestFakeButtonEvent(backend.x11.display, button, true, 0)
        XTestFakeButtonEvent(backend.x11.display, button, false, 0)
    }
    return ""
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
