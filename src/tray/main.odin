package tray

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
    }
}

Page :: enum {Server, Shares, Devices}
// Permissions that need a second click, with their consequences on screen.
Confirm :: enum {None, Agents, Full, Watch, Invite, Workspace}
Remote_Cache :: struct {text: string, known: bool, next: u64}
App :: struct {
    home, config_path, clients, server_key, client_key, desktop_path, focus_path: string,
    cfg: Config,
    window: ^s.Window,
    renderer: ^s.Renderer,
    canvas: ^s.Texture,
    engine: ^t.TextEngine,
    fonts: [3]^t.Font,
    icon: Icon,
    visible, dirty, quit, login, selected: bool,
    control: Control,
    status: Status,
    server, helper: ^s.Process,
    hosts: []eco.Host,
    current: string,
    policy: eco.Sharing,
    peers: []eco.Trust_Entry,
    peer_by_address: map[string]string,
    paired: map[string]bool,
    jobs: []Job,
    load_error: string,
    refresh, focus_check: u64,
    task, quotas: Task,
    // What remote devices allow this computer. Queried in the background.
    asking: Task,
    allowed_host, allowed: string,
    allowed_known: bool,
    ask_next: u64,
    remote_cache: map[string]Remote_Cache,
    // Screen Recording and Accessibility on macOS, checked only when a device needs them.
    checking: Task,
    mac_known, mac_screen, mac_input: bool,
    mac_asked: [2]bool,
    mac_next, helper_until, helper_retry: u64,
    message, result, address, alias, share, folder, peer, grant, inspected: string,
    request_host, request_name: string,
    invite_input: string,
    pair_mode: int,
    // An invite being made, the last one made and those that nobody used yet.
    inviting: bool,
    offer: Offer,
    invite_code: string,
    invites: []eco.Unattended,
    relay: eco.Saved_Relay,
    relay_valid: bool,
    joined: string, // the computer whose invite was just used, when it gave its agents
    draft_relay: string,
    host, draft_address, draft_path: string,
    adding, custom, settings: bool,
    confirm: Confirm,
    choosing_agent_folder: bool,
    t3: []T3_Entry,
    raise_requested: bool,
    raise_at, connect_at: u64,
    connect_host, host_label: string,
    connect_kind: Remote,
    agent_ticket: [32]byte,
    agent_mask: u8,
    agent_period, manual_period: int,
    manual_share: string,
    manual_one: bool, // only the folder that manual_share names
    notice_until: u64,
    rights: u8,
    ttl: int,
    page: Page,
    focus: ^string,
    width, height, scroll, bottom, mx, my, top: int,
    hits: [dynamic]Hit,
    scale, window_scale: f32,
}

replace :: proc(dst: ^string, value: string) {
    next := strings.clone(value)
    delete(dst^)
    dst^ = next
}

notice :: proc(a: ^App, message: string) {
    replace(&a.message, message)
    a.notice_until = s.GetTicks()+4000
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
        a.focus, a.hits = nil, nil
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
    a.selected, a.dirty = false, true
}

// SDL window coordinates already include pixel density on macOS and Wayland.
scale_window :: proc(a: ^App) {
    density := s.GetWindowPixelDensity(a.window)
    next := max(1.0, s.GetWindowDisplayScale(a.window)/max(1.0,density))
    if next == a.window_scale { return }
    w,h: i32
    _ = s.GetWindowSize(a.window, &w, &h)
    ratio := next / max(1.0,a.window_scale)
    a.window_scale = next
    _ = s.SetWindowMinimumSize(a.window, i32(700*next), i32(460*next))
    if ratio != 1 { _ = s.SetWindowSize(a.window, i32(f32(w)*ratio), i32(f32(h)*ratio)) }
    a.dirty = true
}

handle :: proc(a: ^App, e: ^s.Event) {
    #partial switch e.type {
    case .QUIT: a.quit = true
    case .WINDOW_CLOSE_REQUESTED: show(a, false)
    case .WINDOW_DISPLAY_SCALE_CHANGED: scale_window(a)
    case .WINDOW_RESIZED, .WINDOW_PIXEL_SIZE_CHANGED, .WINDOW_EXPOSED: a.dirty = true
    case .USER:
        if e.user.code == -1 {
            if e.user.data1 != nil {
                replace(&a.folder, string(cstring(e.user.data1)))
                s.free(e.user.data1)
                a.dirty = true
            }
        } else { quick(a, int(e.user.code)) }
    case .MOUSE_MOTION:
        a.mx, a.my = int(e.motion.x/a.window_scale), int(e.motion.y/a.window_scale)
        a.dirty = true
    case .MOUSE_WHEEL:
        a.scroll = clamp(a.scroll-int(e.wheel.y*48), 0, a.bottom)
        a.dirty = true
    case .MOUSE_BUTTON_DOWN:
        if e.button.button != 1 { return }
        a.focus, a.selected, a.dirty = nil, false, true
        for hit in a.hits {
            if inside(hit.rect, int(e.button.x/a.window_scale), int(e.button.y/a.window_scale)) {
                dispatch(a, hit.intent)
                break
            }
        }
    case .KEY_DOWN:
        ctrl := e.key.mod & (s.KMOD_CTRL | s.KMOD_GUI) != {}
        switch e.key.key {
        case s.K_ESCAPE:
            if a.focus != nil { a.focus, a.dirty = nil, true }
            else if a.settings { dispatch(a, {kind=.Settings}) }
            else if a.adding || a.inviting || a.host != "" || a.peer != "" || a.grant != "" {
                dispatch(a, {kind=.Page,index=int(a.page)})
            } else { show(a, false) }
        case s.K_Q: if ctrl { a.quit = true }
        case s.K_BACKSPACE: edit(a, "", true)
        case s.K_RETURN: a.focus, a.dirty = nil, true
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
    hosts, valid := eco.load_hosts(fmt.tprintf("%s/hosts.conf", a.home))
    a.hosts = hosts[:]
    data, _ := eco.read_config(fmt.tprintf("%s/current", a.home), 132)
    a.current = strings.trim_space(string(data))
    a.load_error = ""
    if !valid { a.load_error = "Invalid hosts.conf" }
    a.t3 = load_t3(a.home)
    a.policy, valid = eco.load_policy(eco.policy_path())
    if !valid { a.load_error = "Invalid policy" }
    invites: eco.Invites
    invites, valid = eco.load_invites()
    if !valid { a.load_error = "Invalid invites.conf" }
    a.invites = invites.open[:]
    a.relay, a.relay_valid = eco.saved_relay()
    if a.visible {
        a.peers, valid = eco.trust_load(a.clients)
        if !valid { a.load_error = "Invalid trust store" }
        a.peer_by_address = make(map[string]string, context.temp_allocator)
        a.paired = make(map[string]bool, context.temp_allocator)
        pins, loaded := eco.trust_load(eco.servers_path())
        if !loaded { a.load_error = "Invalid server list" }
        now := eco.unix_now()
        known := make(map[[32]byte]bool,context.temp_allocator)
        for &peer in a.peers { if eco.trust_active(&peer,now) { known[peer.key] = true } }
        for &pin in pins {
            if known[pin.key] && eco.trust_active(&pin,now) {
                a.peer_by_address[eco.trust_label(&pin)] = eco.hex_key(pin.key)
            }
        }
        for h in a.hosts {
            if key := a.peer_by_address[h.address]; key != "" { a.paired[key] = true }
        }
        a.jobs = list_jobs(a.home)
    }
}

run :: proc(a: ^App) {
    snapshot, frame: virtual.Arena
    defer virtual.arena_destroy(&snapshot)
    defer virtual.arena_destroy(&frame)
    context.temp_allocator = virtual.arena_allocator(&frame)
    _ = s.StartTextInput(a.window)
    when ODIN_OS == .Linux { a.icon.item = eco_sni_open() }
    defer destroy_icon(&a.icon)
    defer stop(&a.task.process)
    defer stop(&a.quotas.process)
    defer stop(&a.asking.process)
    defer stop(&a.checking.process)
    defer stop_server(a)
    start_server(a)
    a.t3 = load_t3(a.home)
    sync_quotas(a)
    for !a.quit && eco.eco_stopping() == 0 {
        now := s.GetTicks()
        if a.message != "" && now >= a.notice_until { notice(a, "") }
        when ODIN_OS == .Linux {
            action := eco_sni_poll(a.icon.item)
            if action > 0 { quick(a, int(action)) }
            if a.icon.item == nil && !a.visible && a.icon.color == 0 { show(a, true) }
        }
        watch_children(a)
        poll_task(a)
        poll_control(a, now)
        apply_later(a, now)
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
            sync_helper(a, now)
        }
        if a.dirty {
            a.hits = nil
            free_all(context.temp_allocator)
            a.status, _ = parse_status(a.control.last)
            a.dirty = false
            update_icon(a)
            if a.visible { draw(a) }
        }
        event: s.Event
        if s.WaitEventTimeout(&event, 20 if a.control.fd >= 0 || a.visible else 80) { handle(a, &event) }
    }
}

init_config :: proc(a: ^App) -> bool {
    home, err := os.user_home_dir(context.temp_allocator)
    if err != nil { return false }
    a.config_path = fmt.tprintf("%s/tray.conf", a.home)
    data, e := eco.read_config(a.config_path, 32768)
    if e != nil && e != .Not_Exist { return false }
    migrated := false
    cfg, valid := parse_config(string(data), home, &migrated)
    if !valid || (e == .Not_Exist || migrated) && !save_config(a.config_path,cfg) { return false }
    a.cfg = cfg
    for field in ([]^string{&a.cfg.address, &a.cfg.root, &a.cfg.terminal}) {
        field^ = strings.clone(field^)
    }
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
    return eco.valid_local_path(control)
}

main :: proc() {
    a := App{home = eco.eco_home(), dirty = true, rights = 1, page = .Devices}
    if !os.is_absolute_path(a.home) { os.exit(eco.error_exit("Expected an absolute ECO_HOME")) }
    when ODIN_OS != .Windows {
        if eco.eco_check_private_dir(z(a.home)) != 1 {
            os.exit(eco.error_exit("ECO_HOME must be a private directory (0700)"))
        }
    }
    lock, focus := instance(a.home)
    if lock < 0 { return }
    defer eco.close_fd(&lock)
    a.focus_path = focus
    if !init_config(&a) { os.exit(eco.error_exit("Invalid tray.conf or control path")) }
    _ = s.SetHint(s.HINT_QUIT_ON_LAST_WINDOW_CLOSE, "0")
    when ODIN_OS == .Darwin {
        _ = s.SetHint(s.HINT_MAC_BACKGROUND_APP, "1")
        eco_mac_prepare()
        eco.migrate_login()
    }
    if !s.Init({.VIDEO}) || !t.Init() { os.exit(eco.error_exit("SDL startup failed", s.GetError())) }
    defer s.Quit()
    defer t.Quit()
    when ODIN_OS == .Darwin { eco_mac_started() }
    eco.eco_install_signals()
    if !s.CreateWindowAndRenderer("Eco Control", 820, 680, {.HIDDEN, .RESIZABLE, .HIGH_PIXEL_DENSITY},
                                  &a.window, &a.renderer) { os.exit(eco.error_exit("Window failed", s.GetError())) }
    defer s.DestroyWindow(a.window)
    defer s.DestroyRenderer(a.renderer)
    defer if a.canvas != nil { s.DestroyTexture(a.canvas) }
    scale_window(&a)
    if a.window_scale > 1 { _ = s.SetWindowPosition(a.window, s.WINDOWPOS_CENTERED, s.WINDOWPOS_CENTERED) }
    a.engine = t.CreateRendererTextEngine(a.renderer)
    defer t.DestroyRendererTextEngine(a.engine)
    if a.engine == nil || !open_fonts(&a) { os.exit(eco.error_exit("Cannot open UI font", s.GetError())) }
    defer for font in a.fonts { t.CloseFont(font) }
    if !init_icon(&a) { os.exit(eco.error_exit("Cannot load Eco artwork", s.GetError())) }
    hidden := len(os.args) >= 2 && os.args[1] == "--hidden"
    when ODIN_OS == .Darwin { hidden ||= eco_mac_at_login() != 0 }
    if !hidden { show(&a, true) }
    run(&a)
}
