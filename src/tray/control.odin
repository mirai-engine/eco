package tray

import "core:c"
import "core:fmt"
import "core:strings"
import sdl "vendor:sdl3"
import eco ".."

Pending :: struct {code, ticket, label, address, key: string}
Share_Request :: struct {
    ticket, key, label, name, folder: string,
    mask: u8,
    agents: bool,
}
Status :: struct {
    mode: string,
    invitation: string,
    seconds: int,
    pending: Pending,
    access: Share_Request,
    sessions: map[string]int,
    screens: [dynamic]Screen_Row,
    once: map[string][dynamic]string, // names of requests, by device
    agent_once: map[string]eco.Agent_Grant,
}
// Somebody is using the screen of this computer.
Screen_Row :: struct {key, label: string, control, once: bool}

hex_id :: proc(s: string, n: int) -> bool {
    if len(s) != n { return false }
    for b in transmute([]byte)s {
        if !(b >= '0' && b <= '9' || b >= 'a' && b <= 'f') { return false }
    }
    return true
}

parse_status :: proc(text: string) -> (s: Status, ok: bool) {
    if !strings.has_suffix(text, "\n") { return {}, false }
    s.sessions = make(map[string]int, context.temp_allocator)
    s.once = make(map[string][dynamic]string, context.temp_allocator)
    s.screens = make([dynamic]Screen_Row, context.temp_allocator)
    s.agent_once = make(map[string]eco.Agent_Grant, context.temp_allocator)
    rest := text
    for line in strings.split_iterator(&rest, "\n") {
        if line == "" { continue }
        f := strings.split(line, "\t", context.temp_allocator)
        switch f[0] {
        case "running":
            if len(f) != 2 || s.mode != "" { return {}, false }
            switch f[1] {
            case "Read", "Write", "Tunnel", "Run": s.mode = f[1]
            case: return {}, false
            }
        case "invite":
            if len(f) != 3 || s.invitation != "" { return {}, false }
            code, valid := eco.parse_invite(f[1])
            seconds, parsed := eco.decimal_seconds(f[2])
            if !valid || !parsed || seconds == 0 || seconds > 300 { return {}, false }
            s.invitation, s.seconds = eco.invite_text(code), int(seconds)
        case "pending":
            if len(f) != 6 || !hex_id(f[2], 64) || !hex_id(f[5], 32) ||
               len(f[1]) != 9 || f[1][4] != '-' || s.pending.code != "" { return {}, false }
            for b, i in transmute([]byte)f[1] {
                if i != 4 && (b < '0' || b > '9') { return {}, false }
            }
            s.pending = {f[1], f[5], f[3], f[4], f[2]}
        case "request":
            if len(f) != 7 || !hex_id(f[1],32) || !hex_id(f[2],64) || s.access.ticket != "" ||
               !eco.valid_request(f[4]) || !eco.valid_field(f[3]) || !eco.valid_field(f[6]) { return {}, false }
            mask := eco.parse_rights(f[5])
            if (f[6] != "") != (mask != 0) || (f[6] == "" && f[5] != "") { return {}, false }
            s.access = {f[1],f[2],f[3],f[4],f[6],mask,false}
        case "agents-request":
            if len(f) != 5 || !hex_id(f[1],32) || !hex_id(f[2],64) || s.access.ticket != "" ||
               !eco.valid_name(f[3]) || !eco.valid_name(f[4]) { return {}, false }
            s.access = {ticket = f[1], key = f[2], label = f[3], name = f[4], agents = true}
        case "agents-once":
            if len(f) != 5 || !hex_id(f[1],64) || !eco.valid_name(f[2]) ||
               !eco.valid_providers(f[3]) || (f[4] != "usage" && f[4] != "no-usage") { return {}, false }
            s.agent_once[f[1]] = {share = f[2], providers = f[3], no_usage = f[4] == "no-usage"}
        case "once":
            if len(f)!=3 || !hex_id(f[1],64) || !eco.valid_request(f[2]) { return {},false }
            if f[1] not_in s.once { s.once[f[1]] = make([dynamic]string, context.temp_allocator) }
            append(&s.once[f[1]], f[2])
        case "screen":
            if len(f) != 5 || !hex_id(f[1], 64) || (f[3] != "watch" && f[3] != "control") ||
               (f[4] != "once" && f[4] != "always") { return {}, false }
            append(&s.screens, Screen_Row{f[1], f[2], f[3] == "control", f[4] == "once"})
        case "session":
            if len(f) != 6 || !hex_id(f[1], 64) { return {}, false }
            s.sessions[f[1]] += 1
        case: return {}, false
        }
    }
    return s, s.mode != ""
}

chosen_agents :: proc(mask: u8) -> (providers: string) {
    for name, i in ([?]string{"codex","claude","agy"}) {
        if mask & (u8(1)<<uint(i)) == 0 { continue }
        providers = name if providers == "" else fmt.tprintf("%s,%s",providers,name)
    }
    return
}

LIMITS :: u8(1)<<3 // next to the bits of chosen_agents: also share the usage limits

Answer :: enum {Deny, Once, Always}

// What to tell the server about the request on the screen. Empty when there is nothing to say.
answer_command :: proc(s: ^Status, ticket: string, answer: Answer, agents: u8) -> string {
    lives := [Answer]string{.Deny = "", .Once = "once", .Always = "always"}
    switch {
    case ticket == "": return ""
    case ticket == s.pending.ticket:
        if answer == .Deny { return fmt.tprintf("deny\t%s@%s", s.pending.code, ticket) }
        return fmt.tprintf("approve\t%s@%s\t%s", s.pending.code, ticket, "both" if eco.return_port(s.pending.label) != 0 else "guest")
    case ticket != s.access.ticket: return ""
    case s.access.agents:
        if answer == .Deny { return fmt.tprintf("reject-agents\t%s", ticket) }
        if chosen_agents(agents) == "" { return "" }
        return fmt.tprintf("allow-agents\t%s\t%s\t%s\t%s", ticket, lives[answer], chosen_agents(agents),
                           "usage" if agents & LIMITS != 0 else "no-usage")
    case answer == .Deny: return fmt.tprintf("reject-share\t%s", ticket)
    case s.access.mask == 0: return ""
    }
    return fmt.tprintf("allow-share\t%s\t%s", ticket, lives[answer])
}

// A busy or paused server must not block SDL. Only one short owner RPC is in flight.
Control :: struct {
    path: cstring,
    fd: c.int,
    next, deadline: u64,
    tx: [128]byte,
    sent, size, used: int,
    rx: [8192]byte,
    last: string,
    action, up: bool, // up: the server answers
    mark_next: u64,
    waiting: string, // the owner's next action, while one is on its way
}
STATUS_EVERY :: 150 // ms, so that the marker follows a session at once
MARKER_EVERY :: 800

request :: proc(cn: ^Control, text: string, now: u64) -> bool {
    if cn.action || text == "" || len(text)+3 > len(cn.tx) { return false }
    eco.close_fd(&cn.fd)
    cn.fd = eco.eco_try_connect_local(cn.path)
    if cn.fd < 0 { return false }
    cn.action = text != "status" && text != "marker"
    cn.tx[2] = byte(eco.Op.Session)
    copy(cn.tx[3:], text)
    cn.size = eco.frame_local(cn.tx[:], cn.tx[2:3+len(text)])
    cn.used, cn.sent, cn.deadline = 0, 0, now+2500
    return true
}

// An action of the owner. It is never lost to one that is still on its way.
send :: proc(a: ^App, text: string) {
    if text == "" { return }
    if a.control.action { replace(&a.control.waiting, text); return }
    if request(&a.control, text, sdl.GetTicks()) { return }
    replace(&a.answered, "")
    notice(a, "Eco is starting. Try again in a moment.")
}

poll_control :: proc(a: ^App, now: u64) {
    cn := &a.control
    if cn.fd < 0 {
        if cn.waiting != "" {
            text := strings.clone(cn.waiting, context.temp_allocator)
            replace(&cn.waiting, "")
            send(a, text)
            return
        }
        if now < cn.next { return }
        cn.next = now+STATUS_EVERY
        // The server shares the screen only while Eco keeps saying that it can show who uses it.
        mark := a.marker_ok && now >= cn.mark_next
        if mark { cn.mark_next = now+MARKER_EVERY; cn.next = now }
        if !request(cn, "marker" if mark else "status", now) {
            cn.up, cn.next = false, now+STATUS_EVERY
            if cn.last != "" { replace(&cn.last, ""); a.dirty = true }
            return
        }
    }
    event := c.int(eco.POLL_WRITE if cn.sent < cn.size else eco.POLL_READ)
    _ = eco.eco_poll(&cn.fd, &event, 1, 0)
    reply: []byte
    ok := now < cn.deadline
    if ok && cn.sent < cn.size {
        n := eco.eco_write(cn.fd, &cn.tx[cn.sent], c.int(cn.size-cn.sent))
        if n > 0 { cn.sent += int(n) }
        else if n != -2 { ok = false }
    }
    if ok && cn.sent == cn.size {
        reply, ok = eco.read_frame(cn.fd, cn.rx[:], &cn.used, len(cn.rx)-2)
    }
    if ok && reply == nil { return }
    eco.close_fd(&cn.fd)
    if cn.action {
        cn.action, cn.next, a.refresh, a.dirty = false, 0, 0, true
        if string(reply) == "ok\n" { return }
        a.creating_code = false
        // The request comes back if it is still there.
        replace(&a.answered, "")
        gone := false
        for part in ([]string{"request changed", "no pending", "no matching", "access changed"}) { gone ||= strings.contains(string(reply), part) }
        notice(a, "That request is no longer there." if gone else "That did not work. Try again.")
        return
    }
    if string(cn.tx[3:cn.size]) == "marker" { return }
    status, up := parse_status(string(reply))
    cn.up = up
    if cn.up && a.trouble != "" { replace(&a.trouble, ""); a.dirty = true } // It was started elsewhere.
    next := string(reply) if cn.up else ""
    if next != cn.last { replace(&cn.last, next); a.dirty = true }
    if a.creating_code && cn.up { a.creating_code, a.dirty = false, true }
    if a.code_wanted && cn.up {
        a.code_wanted, a.dirty = false, true
        if a.page == .Pair && status.invitation == "" && status.pending.code == "" && a.task.process == nil {
            a.status = status
            dispatch(a, {kind = .Invitation, value = "create"})
        }
    }
}
