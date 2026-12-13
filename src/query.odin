package eco

import "core:fmt"
import "core:net"
import "core:strings"
import "core:time"

// Queries are read-only and can be repeated after loss without allocating a reliable stream.
QUERY_PREFIX :: 4
QUERY_MAX_ATTEMPTS :: 10

send_query_result :: proc(link: ^Link, id: []byte, op: Op, data: []byte = nil) {
    response: [256]byte
    copy(response[:QUERY_PREFIX], id)
    response[QUERY_PREFIX] = byte(op)
    n := copy(response[QUERY_PREFIX+1:], data)
    _ = send_record(link, .Query_Result, response[:QUERY_PREFIX+1+n], link.remote)
}

query_error :: proc(link: ^Link, id: []byte, message: string) {
    send_query_result(link, id, .Failure, transmute([]byte)message)
}

answer_query :: proc(link: ^Link, request: []byte) {
    if len(request) <= QUERY_PREFIX || get_u32(request) == 0 { return }
    id, op := request[:QUERY_PREFIX], Op(request[QUERY_PREFIX])
    if using_relay(link) && op != .Ping { query_error(link, id, DIRECT_REQUIRED); return }
    data := request[QUERY_PREFIX+1:]
    #partial switch op {
    case .Ping:
        if len(data) == 0 { send_query_result(link, id, .Done) }
    case .Stat:
        if link.rights & CAP_READ == 0 { query_error(link, id, "reads are disabled"); return }
        leaf: [256]byte
        parent := parent_for(link.scope, data, &leaf)
        if parent < 0 {
            query_error(link, id, path_error(parent, "invalid or inaccessible path"))
            return
        }
        defer _ = eco_close(parent)
        size, stamp: u64
        kind: u8
        status := eco_stat(parent, cstring(&leaf[0]), &size, &kind, &stamp)
        if status < 0 {
            query_error(link, id, path_error(status, "path does not exist or cannot be inspected"))
            return
        }
        metadata: [17]byte
        metadata[0] = kind
        put_u64(metadata[1:], size)
        put_u64(metadata[9:], stamp)
        send_query_result(link, id, .Info, metadata[:])
    }
}

has_pending_query :: proc(bridge: ^Bridge, link: ^Link) -> bool {
    for call in bridge.calls {
        if call != nil && call.query_id != 0 && call.query_link == link { return true }
    }
    return false
}

retry_query :: proc(bridge: ^Bridge, call: ^Local_Call) {
    now := time.tick_now()
    if call.next_query != {} && time.tick_diff(call.next_query, now) < 0 { return }
    if call.query_attempts >= QUERY_MAX_ATTEMPTS {
        // A restarted server has forgotten the old session. Only ping/stat can be repeated.
        // A synchronous handshake must not block streams on another link.
        busy := false
        for l in bridge.links {
            if l != nil && has_streams(l) { busy = true; break }
        }
        // Concurrent queries share the first redial, including a failed attempt.
        can_retry := !busy && !call.redialed && bridge.link != nil
        if !busy && bridge.link == call.query_link { bridge.link = nil }
        if !can_retry || !connect_bridge(bridge) {
            call.query_id = 0
            local_failure(call, "remote query timed out")
            return
        }
        call.query_link, call.query_attempts, call.redialed = bridge.link, 0, true
        now = time.tick_now()
    }
    data: [QUERY_PREFIX+MESSAGE_MAX]byte
    put_u32(data[:], call.query_id)
    copy(data[QUERY_PREFIX:], call.input[2:2+call.query_len])
    link := call.query_link
    if using_relay(link) && Op(data[QUERY_PREFIX]) != .Ping {
        call.query_id = 0
        local_failure(call, DIRECT_REQUIRED)
        return
    }
    _ = send_record(link, .Query, data[:QUERY_PREFIX+call.query_len], link.remote)
    delay := min(10*time.Millisecond << u32(call.query_attempts), 500*time.Millisecond)
    call.next_query = time.tick_add(now, delay)
    call.query_attempts += 1
}

receive_query_result :: proc(bridge: ^Bridge, link: ^Link, result: []byte) {
    if len(result) <= QUERY_PREFIX || len(result) > 256 { return }
    id, op := get_u32(result), Op(result[QUERY_PREFIX])
    if id == 0 || (op != .Done && op != .Failure && op != .Info) { return }
    for call in bridge.calls {
        if call == nil || call.query_id != id || call.query_link != link { continue }
        call.query_id = 0
        call.out_pos, call.out_len = 0, 0
        if op == .Done && call.route_started != {} {
            storage: [96]byte
            builder := strings.builder_from_bytes(storage[:])
            addr := net.endpoint_to_string(link.remote, &builder)
            line: [160]byte
            line[0] = byte(Op.Stdout)
            elapsed := time.tick_since(call.route_started)
            mode := "relay" if using_relay(link) else "udp"
            us := i64(elapsed/time.Microsecond)
            text := fmt.bprintf(line[1:], "%s\t%s\t%d us\n", mode, addr, us)
            call.out_len = frame_local(call.output[:], line[:1+len(text)])
        } else if op != .Done {
            call.out_len = frame_local(call.output[:], result[QUERY_PREFIX:])
        }
        if op != .Failure {
            done := [5]byte{byte(Op.Done), 0, 0, 0, 0}
            call.out_len += frame_local(call.output[call.out_len:], done[:])
        }
        call.complete = true
        return
    }
}
