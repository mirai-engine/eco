package eco

import "core:c"
import "core:fmt"
import "core:net"
import "core:strings"
import "core:time"

Control :: struct {
    listener, lock, fd: c.int,
    name: cstring,
    started: time.Tick,
    input: [FRAME_MAX]byte,
    output: [8192]byte,
    used, length, sent: int,
}

start_control :: proc(ctrl: ^Control, path: string) -> bool {
    ctrl.listener, ctrl.lock, ctrl.fd = -1, -1, -1
    if path == "" { return true }
    if !valid_local_path(path) { return false }
    when ODIN_OS != .Windows {
        ctrl.lock = config_lock(path)
        if ctrl.lock < 0 { return false }
    }
    ctrl.name = strings.clone_to_cstring(path, context.temp_allocator)
    if eco_prepare_socket(ctrl.name) < 0 { return false }
    ctrl.listener = eco_listen_local(ctrl.name)
    return ctrl.listener >= 0
}

stop_control :: proc(ctrl: ^Control) {
    close_fd(&ctrl.fd)
    if ctrl.listener >= 0 {
        close_fd(&ctrl.listener)
        _ = eco_unlink(ctrl.name)
    }
    close_fd(&ctrl.lock)
}

pair_pending :: proc(p: ^Pairing) -> bool {
    return p.active && p.completed && p.status == .Pending && time.tick_since(p.started) < PAIR_WAIT &&
           (!p.invited || time.tick_since(p.invite_started) < INVITE_LIFE)
}

// UI actions can outlive a server restart. Bind them to the responder's fresh nonce
// even if the same eight display digits happen to recur.
pair_ticket :: proc(p: ^Pairing) -> string {
    return hex_key(scope_key(string(p.nonce[:])))[:32]
}

matches_pending :: proc(p: ^Pairing, value: string) -> bool {
    if !pair_pending(p) { return false }
    code := value
    if i := strings.index_byte(value, '@'); i >= 0 {
        if value[i+1:] != pair_ticket(p) { return false }
        code = value[:i]
    }
    if p.invited { return code == PAIR_KNOWN && value != code }
    return code == string(p.code[:]) ||
           (len(code) == 8 && code[:4] == string(p.code[:4]) && code[4:] == string(p.code[5:]))
}

// The name that the owner has for a device.
device_label :: proc(s: ^Server, key: [32]byte) -> string {
    entries, _ := trust_load(s.clients)
    for &entry in entries { if entry.key == key { return trust_label(&entry) } }
    return ""
}

control_action :: proc(s: ^Server, request: string) -> string {
    p := s.pairing
    if request == "status" || request == "pending" || request == "sessions" {
        b: strings.Builder
        strings.builder_init(&b, context.temp_allocator)
        if request == "status" { fmt.sbprintf(&b, "running\t%v\n", s.access) }
        if request == "status" && invite_live(&s.invite) {
            left := (INVITE_LIFE-time.tick_since(s.invite.started)+time.Second-1)/time.Second
            fmt.sbprintf(&b, "invite\t%s\t%d\n", invite_text(s.invite.code), int(left))
        }
        if request != "sessions" && pair_pending(p) {
            fmt.sbprintf(&b, "pending\t%s\t%s\t%s\t%s\t%s\n", string(p.code[:]) if !p.invited else PAIR_KNOWN, hex_key(p.client),
                         string(p.label[:p.label_len]), net.endpoint_to_string(p.address, context.temp_allocator),
                         pair_ticket(p))
        }
        if stream, call := pending_access(s); request != "sessions" && call != nil {
            key, q := stream.link.client_key, &call.request
            name := string(q.name[:q.length])
            policy, valid := server_policy(s)
            entries, loaded := trust_load(s.clients)
            if !valid || !loaded { return "error\tinvalid sharing state\n" }
            share := request_target(&policy, name)
            rights, path := "", ""
            if share != nil { rights, path = rights_text(share.mask), share.path }
            for &entry in entries {
                if entry.key != key || !trust_active(&entry, unix_now()) { continue }
                if call.op == .Request_Agents {
                    fmt.sbprintf(&b, "agents-request\t%s\t%s\t%s\t%s\n", hex_key(q.nonce)[:32],
                                 hex_key(key), string(q.return_host[:q.return_len]), name)
                    break
                }
                fmt.sbprintf(&b, "request\t%s\t%s\t%s\t%s\t%s\t%s\n",
                             share_ticket(q, share), hex_key(key), trust_label(&entry), name,
                             rights, path)
                break
            }
        }
        for l in s.links {
            if request == "pending" || l == nil || l.closing || l.invite != {} { continue }
            fmt.sbprintf(&b, "session\t%s\t%s\t%s\t%d\t%s\n", hex_key(l.client_key),
                         binding_name(&l.binding), rights_text(l.rights), l.grant_expiry,
                         net.endpoint_to_string(link_remote(l), context.temp_allocator))
            if l.binding.once != 0 && request == "status" {
                target := binding_name(&l.binding)
                if target == "" {
                    once := l.binding.once
                    target = REQUEST_PC if once & CAP_ALL != 0 else (REQUEST_CONTROL if once & CAP_CONTROL != 0 else REQUEST_WATCH)
                }
                fmt.sbprintf(&b,"once\t%s\t%s\n",hex_key(l.client_key),target)
            }
            if kind := screen_session(l); kind != .None && request == "status" {
                names := screen_names
                fmt.sbprintf(&b, "screen\t%s\t%s\t%s\t%s\n", hex_key(l.client_key), device_label(s, l.client_key), names[kind],
                             "once" if l.binding.once & CAP_VIEW != 0 else "always")
            }
            if a := &l.binding.agent_once; a.host[0] != 0 && request == "status" {
                fmt.sbprintf(&b, "agents-once\t%s\t%s\t%s\t%s\n", hex_key(l.client_key),
                             strings.trim_right(string(a.share[:]), "\x00"),
                             strings.trim_right(string(a.providers[:]), "\x00"),
                             "no-usage" if a.no_usage else "usage")
            }
        }
        result := strings.to_string(b)
        return result if result != "" else "none\n"
    }
    if request == "marker" { s.marker = time.tick_now(); return "ok\n" }
    if request == "reload" {
        _, ok := server_policy(s)
        for l in s.links { if l != nil { l.binding.checked = {} } }
        return "ok\n" if ok else "error\tinvalid policy\n"
    }
    args := strings.split(request, "\t", context.temp_allocator)
    if len(args) == 3 && args[0] == "screen" {
        key, valid := parse_peer(args[1])
        screen, known := parse_screen(args[2])
        return screen_action(s, key, screen) if valid && known else "error\texpected a device and none, watch or control\n"
    }
    if len(args) == 2 && args[0] == "invite" { return invite_control(s, args[1]) }
    if args[0] == "allow-agents" || args[0] == "reject-agents" { return agent_decision(s, args) }
    // A name after end-once keeps the rest of what the device has only once.
    if len(args) == 2 && args[0] == "end-agents" || (len(args) == 2 || len(args) == 3) && args[0] == "end-once" {
        key, valid := parse_peer(args[1])
        if !valid { return "error\tinvalid peer\n" }
        for link in s.links {
            if link == nil || link.client_key != key { continue }
            if args[0] == "end-agents" { link.binding.agent_once = {}; continue }
            if link.binding.once != 0 && (len(args) == 2 || binding_name(&link.binding) == args[2]) { link.closing = true }
        }
        return "ok\n"
    }
    if len(args) == 2 && args[0] == "reject-share" {
        return share_decision(s, args[1], .Deny)
    }
    if args[0] == "allow-share" {
        if len(args) == 3 {
            switch args[2] {
            case "once": return share_decision(s, args[1], .Once)
            case "always": return share_decision(s, args[1], .Always)
            }
        }
        return "error\texpected once or always\n"
    }
    if len(args) < 2 || !matches_pending(p, args[1]) { return "error\tno matching request\n" }
    if args[0] == "deny" && len(args) == 2 {
        pair_failed(p)
    } else if args[0] == "approve" && len(args) == 3 &&
              (args[2] == "full" || args[2] == "guest" || args[2] == "both") {
        if p.invited && args[2] != "both" { return "error\tinvitation requires two-way guest pairing\n" }
        lock := config_lock(s.policy_file)
        if lock < 0 { return "error\tpolicy busy\n" }
        defer close_fd(&lock)
        policy, valid := server_policy(s)
        if !valid { return "error\tinvalid policy\n" }
        previous := policy_text(&policy)
        if args[2] == "both" {
            port := return_port(string(p.label[:p.label_len]))
            if port == 0 || !remember_return_host(s,p,port) {
                return "error\tcannot add return computer\n"
            }
            if peer_index(&policy,p.client)<0 || !trust_permits(s.clients,p.client[:]) {
                set_peer(&policy,p.client)
            }
        } else {
            set_peer(&policy, p.client, args[2] == "full")
        }
        if !save_policy(s.policy_file, &policy) { return "error\tcannot save policy\n" }
        s.policy_required = true
        post_pair_answer(p, p.serial, .Yes)
        tick_pair(s)
        if p.status != .Approved {
            // A failed trust write must not upgrade an already paired guest.
            if !save_private(s.policy_file, transmute([]byte)previous) {
                return "error\tcannot restore policy after trust write failed\n"
            }
            return "error\tcannot approve\n"
        }
        if args[2] == "both" { p.status = .Both }
    } else { return "error\tinvalid control action\n" }
    send_pair_status(p.socket, p)
    return "ok\n"
}

// One bounded request at a time. A partial frame must never block the UDP loop.
poll_control :: proc(s: ^Server, ctrl: ^Control, fd, event, timeout: ^c.int) {
    if ctrl.fd < 0 {
        ctrl.fd = eco_accept_local(ctrl.listener)
        ctrl.started = time.tick_now()
        ctrl.used, ctrl.length, ctrl.sent = 0, 0, 0
    }
    if ctrl.fd >= 0 && ctrl.length == 0 {
        frame, ok := read_frame(ctrl.fd, ctrl.input[:], &ctrl.used)
        if !ok || (frame != nil && frame[0] != byte(Op.Session)) { close_fd(&ctrl.fd) }
        else if frame != nil {
            result := control_action(s, string(frame[1:]))
            if len(result)+2 > len(ctrl.output) { result = "error\tresponse too large\n" }
            ctrl.length = frame_local(ctrl.output[:], transmute([]byte)result)
        }
    }
    if ctrl.fd >= 0 && ctrl.length != 0 {
        n := eco_write(ctrl.fd, &ctrl.output[ctrl.sent], c.int(ctrl.length-ctrl.sent))
        if n > 0 { ctrl.sent += int(n) }
        if n == 0 || n == -1 || ctrl.sent == ctrl.length { close_fd(&ctrl.fd) }
    }
    if ctrl.fd >= 0 && time.tick_since(ctrl.started) > 2*time.Second { close_fd(&ctrl.fd) }
    fd^, event^ = ctrl.listener, POLL_READ
    if ctrl.fd >= 0 {
        fd^ = ctrl.fd
        if ctrl.length > 0 { event^ = POLL_WRITE }
        timeout^ = min(timeout^, 100)
    }
}

tray_control_path :: proc(home: string) -> string {
    if path := env("ECO_CONTROL_SOCKET"); path != "" { return path }
    when ODIN_OS == .Windows { return fmt.tprintf("%s-control", default_pipe_name()) }
    else { return fmt.tprintf("%s/control", home) }
}

control_exchange :: proc(path, request: string) -> (reply, error: string) {
    if !valid_local_path(path) { return "", "set ECO_CONTROL_SOCKET to a private endpoint" }
    fd := eco_connect_local(strings.clone_to_cstring(path, context.temp_allocator))
    if fd < 0 { return "", "control endpoint unavailable" }
    defer close_fd(&fd)
    if !send_local(fd, .Session, transmute([]byte)request) { return "", "cannot send control request" }
    buf := make([]byte, 8192, context.temp_allocator)
    return string(read_local(fd, buf)), ""
}

control_cli :: proc(args: []string) -> int {
    if len(args) == 0 || len(args) > 5 { return error_exit(USAGE) }
    for arg in args { if !valid_field(arg) { return error_exit(USAGE) } }
    request := strings.join(args, "\t", context.temp_allocator)
    reply, error := control_exchange(env("ECO_CONTROL_SOCKET"),request)
    if error != "" { return error_exit(error) }
    if reply == "" || strings.has_prefix(reply, "error\t") { return error_exit("control request failed", reply) }
    fmt.print(reply)
    return 0
}
