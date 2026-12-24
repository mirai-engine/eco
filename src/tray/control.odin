package tray

import "core:c"
import "core:fmt"
import "core:strings"
import eco ".."

Pending :: struct {code, ticket, label, address: string}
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
    once: map[string]string,
    agent_once: map[string]eco.Agent_Grant,
}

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
    s.once = make(map[string]string, context.temp_allocator)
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
            s.pending = {f[1], f[5], f[3], f[4]}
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
            scope := f[2]
            switch scope {
            case eco.REQUEST_PC: scope = "Full access"
            case eco.REQUEST_CONTROL: scope = "Control screen"
            case eco.REQUEST_WATCH: scope = "Watch screen"
            }
            previous := s.once[f[1]]
            s.once[f[1]] = scope if previous=="" else fmt.tprintf("%s, %s",previous,scope)
        case "screen":
            if len(f) != 5 || !hex_id(f[1], 64) || (f[3] != "watch" && f[3] != "control") ||
               (f[4] != "once" && f[4] != "always") { return {}, false }
        case "session":
            if len(f) != 6 || !hex_id(f[1], 64) { return {}, false }
            s.sessions[f[1]] += 1
        case: return {}, false
        }
    }
    return s, s.mode != ""
}

agent_periods :: [?]string{"once","always"}
agent_labels :: [?]string{"Once","Always"}
agent_actions :: [?]string{"Allow once","Always allow"}

agent_choices :: proc(a: ^App, ticket: string) {
    if string(a.agent_ticket[:]) == ticket { return }
    copy(a.agent_ticket[:], ticket)
    a.agent_mask, a.agent_period = 15, 0
}

chosen_agents :: proc(mask: u8) -> (providers: string) {
    for name, i in ([?]string{"codex","claude","agy"}) {
        if mask & (u8(1)<<uint(i)) == 0 { continue }
        providers = name if providers == "" else fmt.tprintf("%s,%s",providers,name)
    }
    return
}

agent_answer :: proc(q: Share_Request, mask: u8, period: int) -> string {
    if !q.agents || !hex_id(q.ticket,32) || mask & 7 == 0 || period < 0 ||
       period >= len(agent_periods) { return "" }
    periods := agent_periods
    return fmt.tprintf("allow-agents\t%s\t%s\t%s\t%s",q.ticket,periods[period],chosen_agents(mask),
                       "usage" if mask & 8 != 0 else "no-usage")
}

decision :: proc(p: Pending, role: string) -> string {
    if p.code == "" || p.ticket == "" { return "" }
    if role == "deny" { return fmt.tprintf("deny\t%s@%s", p.code, p.ticket) }
    if role != "full" && role != "guest" && role != "both" { return "" }
    return fmt.tprintf("approve\t%s@%s\t%s", p.code, p.ticket, role)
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
    action, mark: bool,
}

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

poll_control :: proc(a: ^App, now: u64) {
    cn := &a.control
    if cn.fd < 0 {
        if now < cn.next { return }
        // The server shares the screen only while Eco keeps saying that it is open.
        cn.mark = !cn.mark
        cn.next = now + 250
        if !request(cn, "marker" if cn.mark else "status", now) {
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
        cn.action, cn.next = false, 0
        a.refresh = 0
        message := "" if string(reply) == "ok\n" else "Request changed, expired or failed"
        if strings.has_prefix(string(reply), "error\t") {
            message = strings.trim_space(string(reply[6:]))
        }
        command := string(cn.tx[3: cn.size])
        if message == "" && a.adding && strings.has_prefix(command, "approve\t") &&
           strings.has_suffix(command, "\tboth") {
            a.adding, a.focus = false, nil
            message = "Pairing approved"
        }
        notice(a, message)
    } else if string(cn.tx[3:cn.size]) == "marker" {
        return
    } else {
        _, valid := parse_status(string(reply))
        if valid { replace(&cn.last, string(reply)) }
        else { replace(&cn.last, "") }
    }
    a.dirty = true
}
