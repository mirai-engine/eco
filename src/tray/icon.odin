package tray

import "core:strings"
import s "vendor:sdl3"

when ODIN_OS == .Linux {
    foreign import sni "../../.eco-deps/libeco_sni.a"
    foreign sni {
        eco_sni_open :: proc "c" () -> rawptr ---
        eco_sni_update :: proc "c" (item, pixels: rawptr, toggle, server: cstring,
                                    hosts: [^]cstring, count, hosts_changed: i32) ---
        eco_sni_poll :: proc "c" (item: rawptr) -> i32 ---
        eco_sni_close :: proc "c" (item: rawptr) ---
    }
}

Icon :: struct {
    logo: ^s.Texture,
    item: rawptr,
    tray: ^s.Tray,
    toggle, server: ^s.TrayEntry,
    color: u32,
    visible, managed, external: bool,
    hosts: [dynamic]string,
    pixels: [1024]u32,
}

menu_callback :: proc "c" (data: rawptr, entry: ^s.TrayEntry) {
    event: s.Event
    event.type = .USER
    event.user.code = i32(uintptr(data))
    _ = s.PushEvent(&event)
}

menu_entry :: proc(menu: ^s.TrayMenu, label: cstring, id: int) -> ^s.TrayEntry {
    e := s.InsertTrayEntryAt(menu, -1, label, {.BUTTON})
    if e != nil { s.SetTrayEntryCallback(e, menu_callback, rawptr(uintptr(id))) }
    return e
}

load_art :: proc(data: string) -> ^s.Surface {
    stream := s.IOFromConstMem(raw_data(data), uint(len(data)))
    if stream == nil { return nil }
    return s.LoadPNG_IO(stream, true)
}

init_icon :: proc(a: ^App) -> bool {
    logo := load_art(#load("eco.png", string))
    if logo == nil { return false }
    defer s.DestroySurface(logo)
    stag := load_art(#load("stag.png", string))
    if stag == nil { return false }
    defer s.DestroySurface(stag)
    tile := s.CreateSurfaceFrom(32, 32, .ARGB8888, &a.icon.pixels, 128)
    if tile == nil { return false }
    defer s.DestroySurface(tile)
    for y in 0..<32 {
        for x in 0..<32 {
            dx, dy := max(0, abs(2*x-31)-16), max(0, abs(2*y-31)-16)
            if dx*dx+dy*dy <= 225 { a.icon.pixels[32*y+x] = 0xff06332f }
        }
    }
    if !s.BlitSurface(stag, nil, tile, nil) { return false }
    a.icon.logo = s.CreateTextureFromSurface(a.renderer, logo)
    return a.icon.logo != nil
}

badge :: proc(pixels: ^[1024]u32, color: u32) {
    for y in 19..<32 {
        for x in 19..<32 {
            dot := (x-25)*(x-25)+(y-25)*(y-25)
            if dot <= 36 { pixels[32*y+x] = color if dot <= 18 else 0xff071514 }
        }
    }
}

update_icon :: proc(a: ^App) {
    icon := &a.icon
    color := u32(0xff96a2b4)
    if a.status.mode != "" { color = 0xff46dca1 }
    if a.status.pending.code != "" || a.status.access.ticket != "" { color = 0xffffba53 }
    managed, external := a.server != nil, a.server == nil && a.status.mode != ""
    changed := len(icon.hosts) != len(a.hosts)
    if !changed {
        for host, i in a.hosts { if host.name != icon.hosts[i] { changed = true; break } }
    }
    if !changed && icon.color == color && icon.visible == a.visible &&
       icon.managed == managed && icon.external == external { return }
    icon.color, icon.visible, icon.managed, icon.external = color, a.visible, managed, external
    badge(&icon.pixels, color)
    surface := s.CreateSurfaceFrom(32, 32, .ARGB8888, &icon.pixels, 128)
    if surface == nil { return }
    defer s.DestroySurface(surface)
    _ = s.SetWindowIcon(a.window, surface)
    toggle: cstring = "Hide Control Window" if a.visible else "Show Control Window"
    server: cstring = "Stop Allowing Connections" if a.server != nil else "Allow Connections"
    if a.server == nil && a.status.mode != "" { server = "Managed Elsewhere" }
    for host in icon.hosts { delete(host) }
    clear(&icon.hosts)
    names := make([]cstring, len(a.hosts), context.temp_allocator)
    for host, i in a.hosts {
        append(&icon.hosts, strings.clone(host.name))
        names[i] = z(host.name)
    }
    when ODIN_OS == .Linux {
        eco_sni_update(icon.item, &icon.pixels, toggle, server, raw_data(names),
                       i32(len(names)), i32(changed))
    } else {
        if icon.tray != nil && !changed {
            s.SetTrayIcon(icon.tray, surface)
            s.SetTrayEntryLabel(icon.toggle, toggle)
            s.SetTrayEntryLabel(icon.server, server)
            return
        }
        if icon.tray != nil { s.DestroyTray(icon.tray) }
        icon.tray = s.CreateTray(surface, "Eco")
        if icon.tray == nil { show(a, true); return }
        menu := s.CreateTrayMenu(icon.tray)
        icon.toggle = menu_entry(menu, toggle, 1)
        icon.server = menu_entry(menu, server, 2)
        entry := s.InsertTrayEntryAt(menu, -1, "Control Desktop", {.SUBMENU})
        sub := s.CreateTraySubmenu(entry)
        if len(names) == 0 { s.SetTrayEntryEnabled(entry, false) }
        for name, i in names { menu_entry(sub, name, 4+i) }
        menu_entry(menu, "Quit", 3)
    }
}

quick :: proc(a: ^App, id: int) {
    switch id {
    case 1: show(a, !a.visible)
    case 2: toggle_server(a)
    case 3: a.quit = true
    case:
        if id >= 4 && id-4 < len(a.icon.hosts) { query(a,.Control,a.icon.hosts[id-4]) }
    }
}

destroy_icon :: proc(icon: ^Icon) {
    s.DestroyTexture(icon.logo)
    when ODIN_OS == .Linux { eco_sni_close(icon.item) }
    else { if icon.tray != nil { s.DestroyTray(icon.tray) } }
    for host in icon.hosts { delete(host) }
    delete(icon.hosts)
}
