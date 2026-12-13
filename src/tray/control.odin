package tray

import "core:c"
import "core:fmt"
import "core:strings"
import eco ".."

Pending :: struct {code, ticket, label, address: string}
Share_Request :: struct {
    ticket, key, label, name, folder: string,
    mask: u8,
    ttl: u64,
}
Status :: struct {
    mode: string,
    pending: Pending,
    access: Share_Request,
    sessions: map[string]int,
    once: map[string]string,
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
        case "pending":
            if len(f) != 6 || !hex_id(f[2], 64) || !hex_id(f[5], 32) ||
               len(f[1]) != 9 || f[1][4] != '-' || s.pending.code != "" { return {}, false }
            for b, i in transmute([]byte)f[1] {
                if i != 4 && (b < '0' || b > '9') { return {}, false }
            }
            s.pending = {f[1], f[5], f[3], f[4]}
        case "request":
            if len(f) != 8 || !hex_id(f[1],32) || !hex_id(f[2],64) || s.access.ticket != "" ||
               !eco.valid_request(f[4]) || !eco.valid_field(f[3]) || !eco.valid_field(f[7]) { return {}, false }
            ttl, ok := eco.decimal_seconds(f[6])
            mask := eco.parse_rights(f[5])
            if !ok || (f[7] != "" && mask == 0) || (f[7] == "" && f[5] != "") { return {}, false }
            s.access = {f[1],f[2],f[3],f[4],f[7],mask,ttl}
        case "once":
            if len(f)!=3 || !hex_id(f[1],64) || !eco.valid_request(f[2]) { return {},false }
            scope := "Full PC" if f[2]==eco.REQUEST_PC else ("View only" if f[2]==eco.REQUEST_VIEW else f[2])
            previous := s.once[f[1]]
            s.once[f[1]] = scope if previous=="" else fmt.tprintf("%s, %s",previous,scope)
        case "session":
            if len(f) != 6 || !hex_id(f[1], 64) { return {}, false }
            s.sessions[f[1]] += 1
        case: return {}, false
        }
    }
    return s, s.mode != ""
}

decision :: proc(p: Pending, role: string) -> string {
    if p.code == "" || p.ticket == "" { return "" }
    if role == "deny" { return fmt.tprintf("deny\t%s@%s", p.code, p.ticket) }
    if role != "trusted" && role != "guest" && role != "both" { return "" }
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
    action: bool,
}

request :: proc(cn: ^Control, text: string, now: u64) -> bool {
    if cn.action || text == "" || len(text)+3 > len(cn.tx) { return false }
    eco.close_fd(&cn.fd)
    cn.fd = eco.eco_try_connect_local(cn.path)
    if cn.fd < 0 { return false }
    cn.action = text != "status"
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
        cn.next = now + 500
        if !request(cn, "status", now) {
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
        notice(a, "" if string(reply) == "ok\n" else "Request changed, expired or failed")
    } else {
        _, valid := parse_status(string(reply))
        if valid { replace(&cn.last, string(reply)) }
        else { replace(&cn.last, "") }
    }
    a.dirty = true
}
