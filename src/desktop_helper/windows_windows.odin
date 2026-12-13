package main

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:strings"
import win "core:sys/windows"
import dw "../desktop_wire"

foreign import desktop "../../.eco-deps/eco_desktop.lib"

@(default_calling_convention="c")
foreign desktop {
    eco_dxgi_grab :: proc(slot: ^rawptr, x, y, w, h: c.int, pixels: rawptr) -> c.int ---
    eco_dxgi_close :: proc(slot: rawptr) ---
}

foreign import user32 "system:User32.lib"
foreign import gdi32 "system:Gdi32.lib"

// Declarations core:sys/windows lacks.
@(default_calling_convention="system")
foreign user32 {
    VkKeyScanExW :: proc(ch: win.WCHAR, layout: win.HANDLE) -> win.SHORT ---
    MapVirtualKeyExW :: proc(code, map_type: win.UINT, layout: win.HANDLE) -> win.UINT ---
    GetKeyboardLayout :: proc(thread: win.DWORD) -> win.HANDLE ---
    GetIconInfo :: proc(icon: win.HICON, info: ^win.ICONINFO) -> win.BOOL ---
    DrawIconEx :: proc(hdc: win.HDC, x, y: win.INT, icon: win.HICON, width, height: win.INT, step: win.UINT,
                       brush: win.HBRUSH, flags: win.UINT) -> win.BOOL ---
}

@(default_calling_convention="system")
foreign gdi32 {
    GdiFlush :: proc() -> win.BOOL ---
}

KEYEVENTF_EXTENDEDKEY :: 0x0001
KEYEVENTF_KEYUP :: 0x0002
KEYEVENTF_UNICODE :: 0x0004
KEYEVENTF_SCANCODE :: 0x0008
SRCCOPY :: 0x00CC0020
CAPTUREBLT :: 0x40000000
CURSOR_SHOWING :: 0x00000001
DI_NORMAL :: 0x0003
WHEEL_DELTA :: 120
SM_YVIRTUALSCREEN :: 77
SM_CYVIRTUALSCREEN :: 79
CLIPBOARD_TRIES :: 10

Resolved_Key :: struct {
    vk, scan: u16,
    extended: bool,
    // Shift, Ctrl and Alt that the keyboard layout needs for a character (AltGr is Ctrl+Alt).
    mods: u8,
}

Backend :: struct {
    duplication: rawptr,
    streaming: bool,
    window: win.HWND,
    memory: win.HDC,
    bitmap: win.HBITMAP,
    bits: rawptr,
    width, height: int,
}

backend_open :: proc(backend: ^Backend, name: string) -> string {
    if name != "" && name != "auto" { return "--backend applies to Linux only" }
    // Every Win32 rectangle is then in physical pixels, on every monitor.
    win.SetProcessDpiAwarenessContext(win.DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2)
    instance := win.HINSTANCE(win.GetModuleHandleW(nil))
    class_name: cstring16 = "EcoDesktopClipboard"
    class := win.WNDCLASSEXW{
        cbSize = size_of(win.WNDCLASSEXW), lpfnWndProc = win.DefWindowProcW, hInstance = instance,
        lpszClassName = class_name,
    }
    win.RegisterClassExW(&class)
    // A message-only window owns the clipboard while the helper sets it.
    backend.window = win.CreateWindowExW(0, class_name, nil, 0, 0, 0, 0, 0, win.HWND_MESSAGE, nil, instance, nil)
    if backend.window == nil { return "cannot create the clipboard window" }
    return ""
}

backend_close :: proc(backend: ^Backend) {
    release_bitmap(backend)
    if backend.window != nil { win.DestroyWindow(backend.window) }
}

backend_fd :: proc(backend: ^Backend) -> c.int { return -1 }
backend_timeout :: proc() -> c.int { return 50 }

backend_pump :: proc(backend: ^Backend) {
    message: win.MSG
    for win.PeekMessageW(&message, nil, 0, 0, win.PM_REMOVE) {
        win.TranslateMessage(&message)
        win.DispatchMessageW(&message)
    }
}

listen_endpoint :: proc(path: string) -> c.int {
    if !strings.has_prefix(path, `\\.\pipe\`) || strings.index_byte(path, 0) >= 0 {
        fail(`use a named pipe such as \\.\pipe\eco-desktop`)
    }
    listener := eco_listen_local(strings.clone_to_cstring(path, context.temp_allocator))
    if listener < 0 { fail("another process owns the desktop pipe, or it cannot be created") }
    return listener
}

unlisten_endpoint :: proc(path: string) {}

// The pipe's DACL admits only this user and SYSTEM.
peer_allowed :: proc(fd: c.int) -> bool { return true }

Monitor_List :: struct {
    info: ^dw.Info,
    context_: runtime.Context,
}

collect_monitor :: proc "system" (monitor: win.HMONITOR, dc: win.HDC, rect: win.LPRECT, data: win.LPARAM) -> win.BOOL {
    list := (^Monitor_List)(rawptr(uintptr(data)))
    context = list.context_
    info := list.info
    if info.count == dw.DESKTOP_MONITORS_MAX { return false }
    details := win.MONITORINFOEXW{}
    details.cbSize = size_of(win.MONITORINFOEXW)
    if !win.GetMonitorInfoW(monitor, (^win.MONITORINFO)(&details)) { return true }
    bounds := details.rcMonitor
    width, height := int(bounds.right-bounds.left), int(bounds.bottom-bounds.top)
    if width < 1 || height < 1 || width > 65535 || height > 65535 { return true }
    length := 0
    for length < len(details.szDevice) && details.szDevice[length] != 0 { length += 1 }
    name, _ := win.utf16_to_utf8(details.szDevice[:length], context.temp_allocator)
    info.monitors[info.count] = {
        primary = details.dwFlags & win.MONITORINFOF_PRIMARY != 0, pixel_width = width, pixel_height = height,
        x = int(bounds.left), y = int(bounds.top), width = width, height = height,
        name = dw.truncate_name(strings.trim_prefix(name, `\\.\`)),
    }
    info.count += 1
    return true
}

backend_monitors :: proc(backend: ^Backend, info: ^dw.Info) -> string {
    info.backend = .Windows
    list := Monitor_List{info = info, context_ = context}
    if !win.EnumDisplayMonitors(nil, nil, collect_monitor, win.LPARAM(uintptr(&list))) && info.count == 0 {
        return "cannot list the monitors"
    }
    return ""
}

backend_pointer_position :: proc(backend: ^Backend) -> (x, y: int, known: bool) {
    point: win.POINT
    if !win.GetCursorPos(&point) { return 0, 0, false }
    return int(point.x), int(point.y), true
}

release_bitmap :: proc(backend: ^Backend) {
    if backend.memory != nil { win.DeleteDC(backend.memory) }
    if backend.bitmap != nil { win.DeleteObject(win.HGDIOBJ(backend.bitmap)) }
    backend.memory, backend.bitmap, backend.bits = nil, nil, nil
}

backend_grab :: proc(backend: ^Backend, monitor: ^dw.Monitor, cursor: bool, rgb: []byte) -> string {
    width, height := monitor.pixel_width, monitor.pixel_height
    screen := win.GetDC(nil)
    if screen == nil { return "desktop is locked or on the secure desktop" }
    defer win.ReleaseDC(nil, screen)
    if backend.bitmap == nil || backend.width != width || backend.height != height {
        release_bitmap(backend)
        header := win.BITMAPINFO{bmiHeader = {
            biSize = size_of(win.BITMAPINFOHEADER), biWidth = i32(width), biHeight = -i32(height),
            biPlanes = 1, biBitCount = 32,
        }}
        backend.bitmap = win.CreateDIBSection(screen, &header, win.DIB_RGB_COLORS, &backend.bits, nil, 0)
        backend.memory = win.CreateCompatibleDC(screen)
        if backend.bitmap == nil || backend.memory == nil || backend.bits == nil {
            release_bitmap(backend)
            return "cannot allocate the capture bitmap"
        }
        win.SelectObject(backend.memory, win.HGDIOBJ(backend.bitmap))
        backend.width, backend.height = width, height
    }
    duplicated := backend.streaming && eco_dxgi_grab(&backend.duplication, c.int(monitor.x), c.int(monitor.y),
                                                      c.int(width), c.int(height), backend.bits) != 0
    if !duplicated && !win.BitBlt(backend.memory, 0, 0, i32(width), i32(height), screen, i32(monitor.x), i32(monitor.y),
                   SRCCOPY | CAPTUREBLT) {
        return "desktop is locked or on the secure desktop"
    }
    if cursor {
        info := win.CURSORINFO{cbSize = size_of(win.CURSORINFO)}
        if win.GetCursorInfo(&info) && info.flags & CURSOR_SHOWING != 0 {
            icon: win.ICONINFO
            if GetIconInfo(win.HICON(info.hCursor), &icon) {
                if icon.hbmMask != nil { win.DeleteObject(win.HGDIOBJ(icon.hbmMask)) }
                if icon.hbmColor != nil { win.DeleteObject(win.HGDIOBJ(icon.hbmColor)) }
                DrawIconEx(backend.memory, info.ptScreenPos.x - i32(monitor.x) - i32(icon.xHotspot),
                           info.ptScreenPos.y - i32(monitor.y) - i32(icon.yHotspot), win.HICON(info.hCursor),
                           0, 0, 0, nil, DI_NORMAL)
            }
        }
    }
    GdiFlush()
    bgrx_to_rgb(([^]byte)(backend.bits)[:width*height*4], width*4, width, height, rgb)
    return ""
}

send :: proc(inputs: []win.INPUT) -> string {
    if len(inputs) == 0 { return "" }
    if int(win.SendInput(win.UINT(len(inputs)), raw_data(inputs), size_of(win.INPUT))) != len(inputs) {
        return "input was blocked (UIPI: the target window may run elevated)"
    }
    return ""
}

mouse :: proc(flags: win.DWORD, data: i32 = 0, x: i32 = 0, y: i32 = 0) -> win.INPUT {
    return {type = .MOUSE, mi = {dx = x, dy = y, mouseData = transmute(win.DWORD)data, dwFlags = flags}}
}

backend_flush :: proc(backend: ^Backend) {}

backend_move :: proc(backend: ^Backend, x, y: int) -> string {
    vx, vy := int(win.GetSystemMetrics(win.SM_XVIRTUALSCREEN)), int(win.GetSystemMetrics(SM_YVIRTUALSCREEN))
    vw := max(2, int(win.GetSystemMetrics(win.SM_CXVIRTUALSCREEN)))
    vh := max(2, int(win.GetSystemMetrics(SM_CYVIRTUALSCREEN)))
    nx := ((x-vx)*65535 + (vw-1)/2)/(vw-1)
    ny := ((y-vy)*65535 + (vh-1)/2)/(vh-1)
    input := [1]win.INPUT{mouse(win.MOUSEEVENTF_MOVE | win.MOUSEEVENTF_ABSOLUTE | win.MOUSEEVENTF_VIRTUALDESK,
                                0, i32(nx), i32(ny))}
    if error := send(input[:]); error != "" { return error }
    // Normalized coordinates can land one pixel off on wide virtual desktops.
    point: win.POINT
    if win.GetCursorPos(&point) && (int(point.x) != x || int(point.y) != y) { win.SetCursorPos(i32(x), i32(y)) }
    return ""
}

backend_button :: proc(backend: ^Backend, button: dw.Button, down: bool) -> string {
    flags := [dw.Button][2]win.DWORD{
        .Left = {win.MOUSEEVENTF_LEFTUP, win.MOUSEEVENTF_LEFTDOWN},
        .Right = {win.MOUSEEVENTF_RIGHTUP, win.MOUSEEVENTF_RIGHTDOWN},
        .Middle = {win.MOUSEEVENTF_MIDDLEUP, win.MOUSEEVENTF_MIDDLEDOWN},
    }
    input := [1]win.INPUT{mouse(flags[button][1 if down else 0])}
    return send(input[:])
}

backend_scroll :: proc(backend: ^Backend, dx, dy: int) -> string {
    inputs: [2]win.INPUT
    count := 0
    if dy != 0 { inputs[count] = mouse(win.MOUSEEVENTF_WHEEL, i32(-dy*WHEEL_DELTA)); count += 1 }
    if dx != 0 { inputs[count] = mouse(win.MOUSEEVENTF_HWHEEL, i32(dx*WHEEL_DELTA)); count += 1 }
    return send(inputs[:count])
}

foreground_layout :: proc() -> win.HANDLE {
    return GetKeyboardLayout(win.GetWindowThreadProcessId(win.GetForegroundWindow(), nil))
}

key_input :: proc(key: Resolved_Key, down: bool) -> win.INPUT {
    flags: win.DWORD = 0 if down else KEYEVENTF_KEYUP
    if key.extended { flags |= KEYEVENTF_EXTENDEDKEY }
    return {type = .KEYBOARD, ki = {wVk = key.vk, wScan = key.scan, dwFlags = flags}}
}

resolve_vk :: proc(vk: u16, extended: bool, layout: win.HANDLE) -> Resolved_Key {
    scan := MapVirtualKeyExW(win.UINT(vk), win.MAPVK_VK_TO_VSC_EX, layout)
    return {vk = vk, scan = u16(scan & 0xff), extended = extended || scan >> 8 == 0xe0 || scan >> 8 == 0xe1}
}

modifier_key :: proc(bit: u8) -> Resolved_Key {
    named: dw.Named_Key
    switch bit {
    case dw.MOD_SHIFT: named = .Shift
    case dw.MOD_CTRL: named = .Control
    case dw.MOD_ALT: named = .Alt
    case: named = .Meta
    }
    return resolve_vk(WINDOWS_KEYS[named].vk, WINDOWS_KEYS[named].extended, foreground_layout())
}

backend_resolve_key :: proc(backend: ^Backend, key: dw.Key) -> (Resolved_Key, string) {
    layout := foreground_layout()
    if key.named != 0 {
        entry := WINDOWS_KEYS[dw.Named_Key(key.named)]
        return resolve_vk(entry.vk, entry.extended, layout), ""
    }
    scanned := VkKeyScanExW(win.WCHAR(key.char), layout) if key.char <= 0xffff else -1
    if scanned == -1 || u16(scanned) & 0xff == 0xff {
        return {}, fmt.tprintf("key '%s' is not on the current keyboard layout", dw.describe_key(key))
    }
    resolved := resolve_vk(u16(scanned) & 0xff, false, layout)
    state := u16(scanned) >> 8
    if state & 1 != 0 { resolved.mods |= dw.MOD_SHIFT }
    if state & 2 != 0 { resolved.mods |= dw.MOD_CTRL }
    if state & 4 != 0 { resolved.mods |= dw.MOD_ALT }
    return resolved, ""
}

backend_tap :: proc(backend: ^Backend, key: Resolved_Key) -> string {
    inputs: [8]win.INPUT
    count := 0
    order := MOD_ORDER
    for bit in order {
        if key.mods & bit != 0 { inputs[count] = key_input(modifier_key(bit), true); count += 1 }
    }
    inputs[count], inputs[count+1] = key_input(key, true), key_input(key, false)
    count += 2
    for i := 3; i >= 0; i -= 1 {
        if key.mods & order[i] != 0 { inputs[count] = key_input(modifier_key(order[i]), false); count += 1 }
    }
    return send(inputs[:count])
}

backend_modifier :: proc(backend: ^Backend, bit: u8, down: bool) -> string {
    input := [1]win.INPUT{key_input(modifier_key(bit), down)}
    return send(input[:])
}

backend_type :: proc(backend: ^Backend, text: string) -> string {
    inputs := make([dynamic]win.INPUT, 0, 4*len(text), context.temp_allocator)
    layout := foreground_layout()
    for char, i in text {
        if char == '\r' && i+1 < len(text) && text[i+1] == '\n' { continue }
        if char == '\n' || char == '\r' || char == '\t' {
            key := resolve_vk(win.VK_TAB if char == '\t' else win.VK_RETURN, false, layout)
            append(&inputs, key_input(key, true), key_input(key, false))
            continue
        }
        units: [2]u16
        count := 1
        if char > 0xffff {
            value := u32(char) - 0x10000
            units = {u16(0xd800 + (value >> 10)), u16(0xdc00 + (value & 0x3ff))}
            count = 2
        } else {
            units[0] = u16(char)
        }
        for unit in units[:count] {
            for up in ([2]bool{false, true}) {
                flags: win.DWORD = KEYEVENTF_UNICODE | (KEYEVENTF_KEYUP if up else 0)
                append(&inputs, win.INPUT{type = .KEYBOARD, ki = {wScan = unit, dwFlags = flags}})
            }
        }
    }
    return send(inputs[:])
}

open_clipboard :: proc(backend: ^Backend) -> bool {
    for _ in 0..<CLIPBOARD_TRIES {
        if win.OpenClipboard(backend.window) { return true }
        win.Sleep(10)
    }
    return false
}

backend_clipboard_get :: proc(backend: ^Backend, out: ^[dynamic]byte) -> string {
    if !open_clipboard(backend) { return "the clipboard is busy" }
    defer win.CloseClipboard()
    handle := win.GetClipboardData(win.CF_UNICODETEXT)
    if handle == nil { return "" }
    data := ([^]u16)(win.GlobalLock(win.HGLOBAL(handle)))
    if data == nil { return "cannot read the clipboard" }
    defer win.GlobalUnlock(win.HGLOBAL(handle))
    limit := int(win.GlobalSize(rawptr(handle)))/2
    length := 0
    for length < limit && data[length] != 0 { length += 1 }
    if length > dw.DESKTOP_CLIPBOARD_GET_MAX { return "the clipboard holds more than 1 MiB of text" }
    text, error := win.utf16_to_utf8(data[:length], context.temp_allocator)
    if error != nil { return "cannot read the clipboard" }
    append(out, text)
    return ""
}

backend_clipboard_set :: proc(backend: ^Backend, text: []byte) -> string {
    wide: []u16
    if len(text) > 0 {
        wide = win.utf8_to_utf16(string(text), context.temp_allocator)
        if wide == nil { return "cannot convert the clipboard text" }
    }
    if !open_clipboard(backend) { return "the clipboard is busy" }
    defer win.CloseClipboard()
    if !win.EmptyClipboard() { return "cannot clear the clipboard" }
    if len(wide) == 0 { return "" }
    memory := win.GlobalAlloc(win.GMEM_MOVEABLE, win.SIZE_T((len(wide)+1)*2))
    if memory == nil { return "cannot allocate the clipboard text" }
    target := ([^]u16)(win.GlobalLock(win.HGLOBAL(memory)))
    if target == nil { win.GlobalFree(memory); return "cannot allocate the clipboard text" }
    copy(target[:len(wide)], wide)
    target[len(wide)] = 0
    win.GlobalUnlock(win.HGLOBAL(memory))
    if win.SetClipboardData(win.CF_UNICODETEXT, win.HANDLE(memory)) == nil {
        win.GlobalFree(memory)
        return "cannot set the clipboard"
    }
    return ""
}

backend_key_state :: proc(backend: ^Backend, key: Resolved_Key, down: bool) -> string {
    inputs := [1]win.INPUT{key_input(key, down)}
    return send(inputs[:])
}
