package tray

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:unicode/utf8"
import s "vendor:sdl3"
import t "vendor:sdl3/ttf"
import eco ".."

when ODIN_OS == .Darwin {
    foreign import mac "../../.eco-deps/libeco_mac.a"
    foreign mac {
        eco_mac_prepare :: proc "c" () ---
        eco_mac_started :: proc "c" () ---
        eco_mac_at_login :: proc "c" () -> i32 ---
        eco_mac_reopened :: proc "c" () -> i32 ---
        eco_mac_window :: proc "c" (visible: i32) ---
        eco_mac_settings :: proc "c" (page: i32) ---
        eco_mac_panel :: proc "c" () -> rawptr ---
        eco_mac_front :: proc "c" (panel: rawptr) ---
        eco_mac_header :: proc "c" (window: rawptr, height: i32, empty: proc "c" (x, y: i32) -> i32) ---
        eco_mac_header_start :: proc "c" () -> i32 ---
    }
}

THIS :: "this Mac" when ODIN_OS == .Darwin else ("this PC" when ODIN_OS == .Windows else "this computer")

Page :: enum {Devices, Device, Pair, Invite, Settings}
Menu :: enum {None, Folders, Agents}
Confirm :: enum {None, Forget, Workspace, Invite}
App :: struct {
    using pane: Pane,
    home, config_path, clients, server_key, client_key, desktop_path, focus_path: string,
    cfg: Config,
    icon: Icon,
    visible, dirty, quit, login, selected: bool,
    control: Control,
    status: Status,
    server, helper: ^s.Process,
    wanted: bool, // the server has to start
    trouble: string, // why it does not run
    trouble_address: bool, // another address would solve it
    broken: string, // a file that Eco cannot read
    hosts: []eco.Host,
    policy: eco.Sharing,
    peers: []eco.Trust_Entry,
    devices: []Device,
    jobs: []Job,
    refresh, focus_check: u64,
    task, ask, quotas: Task,
    // What remote devices allow this computer. Queried in the background.
    asking: Task,
    remote_cache: map[string]Remote_Cache,
    // Screen Recording and Accessibility on macOS, checked only when a device needs them.
    checking: Task,
    mac_known, mac_screen, mac_input, mac_due: bool,
    mac_asked: [2]bool,
    mac_next, helper_until, helper_retry: u64,
    helper_deaths: int,
    message: string,
    notice_until: u64,
    page: Page,
    device: string, // the one on the page
    note, note_device, note_name: string, // how the last request to it ended, and what it was for when its row says it
    menu: Menu,
    menu_first, menu_at: int,
    confirm: Confirm,
    confirm_name: string,
    confirm_since: u64, // until it takes clicks
    copied: string,
    slides: map[string]Slide, // the levels on screen, by device and folder
    copied_until: u64,
    naming_folder: bool,
    folder_name, browse_for, browse_name, browse_ask: string,
    result, alias, invite_input: string,
    accepted: string, // the computer that the owner said yes to on the page to pair
    code_wanted: bool, // the page to pair was opened, and shows a code
    creating_code: bool, // waiting for the first status after creation
    // An invite being made, the last one made and those that nobody used yet.
    offer: Offer,
    invite_code: string,
    invites: []eco.Unattended,
    relay: eco.Saved_Relay,
    advanced: bool,
    draft_address, draft_path, draft_terminal, draft_relay: string,
    draft_coordinator: Coordinator,
    invalid_coordinator: bool,
    t3: []T3_Entry,
    t3_here: bool, // T3 Code is on this computer
    // The request on the screen and who is using it.
    popup: Pane,
    popup_ticket, answered: string,
    popup_since: u64,
    agent_mask: u8,
    markers: [8]Marker,
    marker_ok: bool,
    blind: bool, // nothing tells a remote click from one of the owner
    focus: ^string,
    enter: Intent,
    scroll, bottom: int,
    side: int, // what the buttons of the window take of the header, on macOS
}

// What the policy, the owner's list and the pinned servers say about one computer.
Device :: struct {name, key, host, address: string}
device_id :: proc(d: ^Device) -> string { return d.key if d.key != "" else d.host }

find_device :: proc(a: ^App, id: string) -> ^Device {
    if id == "" { return nil }
    for &d in a.devices { if d.key == id || d.host == id { return &d } }
    return nil
}

// The name that the owner knows a device by.
device_name :: proc(a: ^App, key: string, fallback := "") -> string {
    d := find_device(a, key)
    return d.name if d != nil else fallback
}

replace :: proc(dst: ^string, value: string) {
    next := strings.clone(value)
    delete(dst^)
    dst^ = next
}

notice :: proc(a: ^App, message: string) {
    replace(&a.message, message)
    a.notice_until = s.GetTicks()+5000
    a.dirty = true
}

show :: proc(a: ^App, visible: bool) {
    when ODIN_OS == .Darwin { eco_mac_window(i32(visible)) }
    if visible {
        a.mac_next = 0
        _ = s.ShowWindow(a.window)
        _ = s.RestoreWindow(a.window)
        _ = s.RaiseWindow(a.window)
    } else {
        _ = s.HideWindow(a.window)
        a.focus, a.hits, a.menu = nil, nil, .None
    }
    a.visible, a.dirty, a.refresh = visible, true, 0
}

folder_callback :: proc "c" (data: rawptr, files: [^]cstring, filter: i32) {
    if files == nil || files[0] == nil { return }
    event: s.Event
    event.type = .USER
    event.user.code = -1
    event.user.data1 = s.strdup(files[0])
    if !s.PushEvent(&event) { s.free(event.user.data1) }
}

// What comes from a chat may end in a line break, and an invite may have them inside.
one_line :: proc(text: string) -> string {
    out := make([dynamic]byte, 0, len(text), context.temp_allocator)
    for b in transmute([]byte)strings.trim_space(text) { if b != '\n' && b != '\r' { append(&out, b) } }
    return string(out[:])
}

edit :: proc(a: ^App, text: string, back := false) {
    if a.focus == nil || !eco.valid_field(text) { return }
    value := "" if a.selected else a.focus^
    if back && value != "" {
        _, n := utf8.decode_last_rune(value)
        value = value[:len(value)-n]
    }
    if len(value)+len(text) > 4096 { return }
    replace(a.focus, fmt.tprintf("%s%s", value, text))
    if a.focus == &a.draft_relay { a.invalid_coordinator = false }
    if a.page == .Pair { replace(&a.result, "") }
    a.selected, a.dirty = false, true
}

scale_window :: proc(a: ^App) {
    previous := a.window_scale
    if !measure(a) || a.window_scale == previous { return }
    ratio := a.window_scale/max(1, previous)
    _ = s.SetWindowMinimumSize(a.window, i32(460*a.window_scale), i32(340*a.window_scale))
    if ratio != 1 { _ = s.SetWindowSize(a.window, i32(f32(a.width)*a.window_scale*ratio), i32(f32(a.height)*a.window_scale*ratio)) }
    a.dirty = true
}

// On macOS the header is the title bar too. A press on what is empty in it moves the window,
// unless it has to close something first.
framed: ^App
header_empty :: proc "c" (x, y: i32) -> i32 {
    context = runtime.default_context()
    a := framed
    if a.menu != .None || a.confirm != .None { return 0 }
    _, found := hit_at(a, int(x), int(y))
    return i32(!found)
}

// The window that an event is about. Without one it is Eco's own.
pane_of :: proc(a: ^App, id: s.WindowID) -> (^Pane, ^Marker) {
    window := s.GetWindowFromID(id)
    if window == nil || window == a.window { return a, nil }
    if window == a.popup.window { return &a.popup, nil }
    for &m in a.markers { if m.window == window { return &m, &m } }
    return a, nil
}

handle :: proc(a: ^App, e: ^s.Event) {
    #partial switch e.type {
    case .QUIT: a.quit = true
    case .WINDOW_CLOSE_REQUESTED: if e.window.windowID == s.GetWindowID(a.window) { show(a, false) }
    case .WINDOW_DISPLAY_SCALE_CHANGED: scale_window(a)
    case .WINDOW_RESIZED, .WINDOW_PIXEL_SIZE_CHANGED, .WINDOW_EXPOSED: a.dirty = true
    case .DISPLAY_ADDED, .DISPLAY_REMOVED, .DISPLAY_MOVED, .DISPLAY_CURRENT_MODE_CHANGED, .DISPLAY_USABLE_BOUNDS_CHANGED:
        for &m in a.markers { m.placed = false }
        a.dirty = true
    case .WINDOW_MOUSE_LEAVE:
        p, _ := pane_of(a, e.window.windowID)
        p.mx, p.my, a.dirty = -1, -1, true
    case .USER:
        if e.user.code == -1 {
            if e.user.data1 != nil {
                folder_chosen(a, string(cstring(e.user.data1)))
                s.free(e.user.data1)
            }
        } else { quick(a, int(e.user.code)) }
    case .MOUSE_MOTION:
        p, marker := pane_of(a, e.motion.windowID)
        p.mx, p.my, a.dirty = int(e.motion.x/p.window_scale), int(e.motion.y/p.window_scale), true
        if marker != nil && marker.dragging { drag(marker, e.motion.x, e.motion.y) }
    case .MOUSE_WHEEL:
        if p, _ := pane_of(a, e.wheel.windowID); p != &a.pane { return }
        if a.menu != .None { a.menu_first = max(0, a.menu_first-int(e.wheel.y)) }
        else { a.scroll = clamp(a.scroll-int(e.wheel.y*48), 0, a.bottom) }
        a.dirty = true
    case .MOUSE_BUTTON_UP:
        for &m in a.markers { m.dragging = false }
    case .MOUSE_BUTTON_DOWN:
        if e.button.button != 1 { return }
        p, marker := pane_of(a, e.button.windowID)
        // The second click of a double one is not an answer.
        if p == &a.pane && a.confirm != .None && a.confirm_since != 0 { return }
        hit, found := hit_at(p, int(e.button.x/p.window_scale), int(e.button.y/p.window_scale))
        a.dirty = true
        if p == &a.pane {
            a.focus, a.selected = nil, false
            if !found { a.menu, a.confirm = .None, .None }
        }
        if found { dispatch(a, hit.intent) }
        else if marker != nil { marker.dragging, marker.grab = true, {e.button.x, e.button.y} }
    case .KEY_DOWN:
        ctrl := e.key.mod & (s.KMOD_CTRL | s.KMOD_GUI) != {}
        switch e.key.key {
        case s.K_ESCAPE:
            a.dirty = true
            switch {
            case a.focus != nil: a.focus = nil
            case a.menu != .None || a.confirm != .None: a.menu, a.confirm = .None, .None
            case a.page != .Devices: dispatch(a, {kind = .Page})
            case: show(a, false)
            }
        case s.K_Q: if ctrl { a.quit = true }
        case s.K_BACKSPACE: edit(a, "", true)
        case s.K_RETURN:
            if a.focus == nil { return }
            a.focus, a.dirty = nil, true
            if a.enter.kind != .None { dispatch(a, a.enter) }
        case s.K_A: if ctrl && a.focus != nil { a.selected, a.dirty = true, true }
        case s.K_V:
            if ctrl && a.focus != nil {
                clip := s.GetClipboardText()
                if clip != nil { edit(a, one_line(string(cstring(clip)))); s.free(clip) }
            }
        }
    case .TEXT_INPUT: edit(a, string(e.text.text))
    }
}

load_data :: proc(a: ^App) {
    if a.visible { a.login, _ = eco.autostart("status") }
    a.t3, a.t3_here = load_t3(a.home), t3_installed()
    broken := ""
    pins: []eco.Trust_Entry
    ok: bool
    invites: eco.Invites
    if invites, ok = eco.load_invites(); !ok { broken = "invites.conf" }
    a.invites = invites.open[:]
    if pins, ok = eco.trust_load(eco.servers_path()); !ok { broken = "servers" }
    hosts: [dynamic]eco.Host
    if hosts, ok = eco.load_hosts(fmt.tprintf("%s/hosts.conf", a.home)); !ok { broken = "hosts.conf" }
    a.hosts = hosts[:]
    if a.peers, ok = eco.trust_load(a.clients); !ok { broken = "clients" }
    if a.policy, ok = eco.load_policy(eco.policy_path()); !ok { broken = "policy.conf" }
    if a.broken != "tray.conf" { replace(&a.broken, broken) }
    a.relay, _ = eco.saved_relay()

    now := eco.unix_now()
    known := make(map[string]string, context.temp_allocator) // key by address
    for &pin in pins { if eco.trust_active(&pin, now) { known[eco.trust_label(&pin)] = eco.hex_key(pin.key) } }
    devices := make([dynamic]Device, context.temp_allocator)
    listed := make(map[string]bool, context.temp_allocator)
    for h in a.hosts {
        d := Device{name = h.name, host = h.name, address = h.address}
        for &peer in a.peers {
            if key := eco.hex_key(peer.key); eco.trust_active(&peer, now) && known[h.address] == key && !listed[key] { d.key = key }
        }
        listed[d.key] = true
        append(&devices, d)
    }
    for &peer in a.peers {
        key := eco.hex_key(peer.key)
        if !eco.trust_active(&peer, now) || listed[key] { continue }
        label := eco.trust_label(&peer)
        if strings.has_prefix(label, "both:") { label = label[strings.last_index_byte(label, ':')+1:] }
        append(&devices, Device{name = label if label != "" else fmt.tprintf("pc-%s", key[:12]), key = key})
    }
    a.devices = devices[:]
    // The computer that was let in is there now, and its page is what comes next.
    if d := find_device(a, a.accepted); d != nil && d.key != "" {
        if a.page == .Pair { dispatch(a, {kind = .Device, key = d.key}) }
        replace(&a.accepted, "")
    }
    if a.page == .Device && find_device(a, a.device) == nil { a.page = .Devices }
    if a.visible { a.jobs = list_jobs(a.home) }
}

run :: proc(a: ^App) {
    snapshot, frame: virtual.Arena
    defer virtual.arena_destroy(&snapshot)
    defer virtual.arena_destroy(&frame)
    context.temp_allocator = virtual.arena_allocator(&frame)
    _ = s.StartTextInput(a.window)
    when ODIN_OS == .Linux { a.icon.item = eco_sni_open() }
    defer destroy_icon(&a.icon)
    defer for task in ([]^Task{&a.task, &a.ask, &a.quotas, &a.asking, &a.checking}) { stop(&task.process) }
    defer stop_server(a)
    a.wanted = true
    for !a.quit && eco.eco_stopping() == 0 {
        now := s.GetTicks()
        if a.message != "" && now >= a.notice_until { notice(a, "") }
        if a.copied != "" && now >= a.copied_until { replace(&a.copied, ""); a.dirty = true }
        if a.confirm_since != 0 && now >= a.confirm_since+CLICK_GUARD { a.confirm_since, a.dirty = 0, true }
        when ODIN_OS == .Linux {
            action := eco_sni_poll(a.icon.item)
            if action > 0 { quick(a, int(action)) }
            if a.icon.item == nil && !a.visible && a.icon.color == 0 { show(a, true) }
        }
        watch_children(a)
        poll_task(a)
        poll_ask(a)
        poll_control(a, now)
        poll_allowed(a, now)
        when ODIN_OS == .Darwin {
            if eco_mac_reopened() != 0 { show(a, true) }
            poll_mac(a, now)
        }
        if now >= a.focus_check {
            if os.remove(a.focus_path) == nil { show(a, true) }
            a.focus_check = now+200
        }
        if now >= a.refresh {
            context.temp_allocator = virtual.arena_allocator(&snapshot)
            free_all(context.temp_allocator)
            load_data(a)
            context.temp_allocator = virtual.arena_allocator(&frame)
            a.refresh, a.dirty = now+1500, true
            if a.wanted && a.broken == "" { start_server(a) }
            sync_quotas(a)
        }
        sync_helper(a, now)
        if poll_floating(a, now) { a.dirty = true }
        if a.dirty {
            a.hits, a.popup.hits = nil, nil
            for &m in a.markers { m.hits = nil }
            free_all(context.temp_allocator)
            a.status, _ = parse_status(a.control.last)
            a.dirty = false
            update_icon(a)
            if a.visible { draw(a) }
            draw_floating(a, now)
        }
        busy := a.control.fd >= 0 || a.visible || a.popup.shown || a.markers[0].shown
        wait: i32 = 15 if busy else i32(clamp(i64(a.control.next)-i64(now), 5, 80))
        event: s.Event
        for more := s.WaitEventTimeout(&event, wait); more; more = s.PollEvent(&event) { handle(a, &event); if a.dirty { break } }
    }
}

init_config :: proc(a: ^App) -> bool {
    home, err := os.user_home_dir(context.temp_allocator)
    if err != nil { return false }
    a.config_path = fmt.tprintf("%s/tray.conf", a.home)
    data, e := eco.read_config(a.config_path, 32768)
    cfg, valid := parse_config(string(data), home)
    if !valid || e != nil && e != .Not_Exist {
        replace(&a.broken, "tray.conf")
        cfg, _ = parse_config("", home)
    } else if e == .Not_Exist && !save_config(a.config_path, cfg) { return false }
    a.cfg = cfg
    for field in ([]^string{&a.cfg.address, &a.cfg.root, &a.cfg.terminal}) { field^ = strings.clone(field^) }
    a.clients = fmt.tprintf("%s/clients", a.home)
    a.server_key = fmt.tprintf("%s/server.key", a.home)
    a.client_key = eco.env("ECO_KEY")
    if a.client_key == "" { a.client_key = fmt.tprintf("%s/client.key", a.home) }
    control := eco.tray_control_path(a.home)
    when ODIN_OS == .Windows {
        a.desktop_path = fmt.tprintf("%s-desktop", eco.default_pipe_name())
    } else {
        a.desktop_path = fmt.tprintf("%s/desktop.sock", a.home)
    }
    a.control.path, a.control.fd = z(control), -1
    // The portal of Wayland moves the real pointer and does not say what is under it.
    a.blind = ODIN_OS == .Linux && eco.env("WAYLAND_DISPLAY") != "" && eco.env("ECO_DESKTOP_BACKEND") != "x11"
    return eco.valid_local_path(control)
}

fatal :: proc(message: string) {
    _ = s.ShowSimpleMessageBox({.ERROR}, "Eco", z(message), nil)
    os.exit(eco.error_exit(message, s.GetError()))
}

main :: proc() {
    a := App{home = eco.eco_home(), dirty = true, agent_mask = 7}
    if !os.is_absolute_path(a.home) { fatal("Eco cannot find its folder. Set ECO_HOME to an absolute path.") }
    when ODIN_OS != .Windows {
        if eco.eco_check_private_dir(z(a.home)) != 1 { fatal(fmt.tprintf("Other users can open %s. Only you should.", a.home)) }
    }
    lock, focus := instance(a.home)
    if lock < 0 { return }
    defer eco.close_fd(&lock)
    a.focus_path = focus
    if !init_config(&a) { fatal(fmt.tprintf("Eco cannot write in %s.", a.home)) }
    _ = s.SetHint(s.HINT_QUIT_ON_LAST_WINDOW_CLOSE, "0")
    // Wayland lets no window stay on top or choose its place. Under Xwayland the marker can do both.
    when ODIN_OS == .Linux { _ = s.SetHint(s.HINT_VIDEO_DRIVER, "x11,wayland") }
    when ODIN_OS == .Darwin {
        _ = s.SetHint(s.HINT_MAC_BACKGROUND_APP, "1")
        eco_mac_prepare()
        eco.migrate_login()
    }
    if !s.Init({.VIDEO}) || !t.Init() { fatal("Eco cannot open a window here.") }
    defer s.Quit()
    defer t.Quit()
    when ODIN_OS == .Darwin { eco_mac_started() }
    eco.eco_install_signals()
    if !s.CreateWindowAndRenderer("Eco", 600, 500, {.HIDDEN, .RESIZABLE, .HIGH_PIXEL_DENSITY},
                                  &a.window, &a.renderer) { fatal("Eco cannot open a window here.") }
    defer close_pane(&a.pane)
    if !open_pane(&a.pane) || !init_icon(&a) { fatal("Eco cannot find a font for its window.") }
    when ODIN_OS == .Darwin {
        framed = &a
        window := s.GetPointerProperty(s.GetWindowProperties(a.window), s.PROP_WINDOW_COCOA_WINDOW_POINTER, nil)
        if window != nil {
            eco_mac_header(window, HEADER, header_empty)
            _ = s.SetWindowSize(a.window, 600, 500)
        }
    }
    scale_window(&a)
    if a.window_scale > 1 { _ = s.SetWindowPosition(a.window, s.WINDOWPOS_CENTERED, s.WINDOWPOS_CENTERED) }
    open_floating(&a)
    defer close_floating(&a)
    hidden := len(os.args) >= 2 && os.args[1] == "--hidden"
    when ODIN_OS == .Darwin { hidden ||= eco_mac_at_login() != 0 }
    if !hidden { show(&a, true) }
    run(&a)
}
