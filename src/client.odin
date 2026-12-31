package eco

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:net"
import "core:strings"
import "core:time"
import tp "transport"

when ODIN_OS == .Windows {
    foreign import platform "../.eco-deps/eco_platform.lib"
} else {
    foreign import platform "../.eco-deps/libeco_platform.a"
}

@(default_calling_convention="c")
foreign platform {
    eco_lock_local :: proc(name: cstring) -> c.int ---
    eco_check_private_dir :: proc(name: cstring) -> c.int ---
    eco_prepare_socket :: proc(name: cstring) -> c.int ---
    eco_safe_private_file :: proc(name: cstring) -> c.int ---
    eco_start_daemon :: proc(args: [^]cstring) -> c.int ---
}

IDLE_LIFETIME :: 2*time.Minute
CALL_QUEUE :: 8 // messages a call passes before the others have their turn

Local_Call :: struct {
    fd: c.int,
    stream: ^Stream,
    // The first message waits in input for a connection, or to go once more on the next one.
    waiting: int,
    input, output: [FRAME_MAX]byte,
    used, out_len, out_pos: int,
    complete, batch, repeated, video: bool,
    replayable: bool, // determined by the initial request, before any argument frames
    refused: bool, // it needs a direct path
    frame_left: int, // of the video frame that is passing
    route_started, opened: time.Tick,
}

Bridge :: struct {
    net: Net,
    address, last: tp.Address, // as configured, and where it answered from last
    peer: tp.Key,
    claim: []byte,
    relay: Relay_Config,
    mapping: Mapping,
    // One connection serves every call. While there is none two are tried: to the address, and to where the
    // coordinator says the peer is. The first that answers is taken. The one to the coordinator stays as long
    // as a link that needed it, which finds the peer through it when either moves.
    link: Link,
    direct, introduced, hub: tp.Connection,
    coordinated, hub_ready: bool,
    dialed, hub_tried: time.Tick,
    second: time.Tick, // when direct connected beside a link that is silent
    failure: tp.Disconnect_Reason,
    sent_before: u64,
    broadcast_failed: bool,
    received: u64, // datagrams
    heard: time.Tick,
    calls: [STREAM_MAX]^Local_Call,
    idle: time.Tick,
}

frame_local :: proc(packet: []byte, data: []byte) -> int {
    packet[0], packet[1] = byte(len(data)), byte(len(data) >> 8)
    copy(packet[2:], data)
    return 2+len(data)
}

local_size :: proc(packet: []byte) -> int {
    return int(packet[0]) | int(packet[1]) << 8
}

send_local :: proc(fd: c.int, op: Op, payload: []byte = nil) -> bool {
    if len(payload) >= MESSAGE_MAX { return false }
    packet: [FRAME_MAX]byte
    size := 1+len(payload)
    packet[0], packet[1], packet[2] = byte(size), byte(size >> 8), byte(op)
    copy(packet[3:], payload)
    return write_fd(fd, packet[:2+size])
}

read_fully :: proc(fd: c.int, buffer: []byte) -> bool {
    left := buffer
    for len(left) > 0 {
        size := eco_read(fd, raw_data(left), c.int(len(left)))
        if size <= 0 { return false }
        left = left[size:]
    }
    return true
}

read_local :: proc(fd: c.int, buffer: []byte) -> []byte {
    header: [2]byte
    if !read_fully(fd, header[:]) { return nil }
    size := local_size(header[:])
    if size == 0 || size > len(buffer) || !read_fully(fd, buffer[:size]) { return nil }
    return buffer[:size]
}

// Only persistent requests with replayable input may reconnect. In particular a
// terminal keystroke, a foreground command and an upload are never replayed.
replayable_job :: proc(op: Op, size: int) -> bool {
    return op == .Start || op == .Job_Wait || op == .Jobs || op == .Attach && size == JOB_ID+16
}

resume_job :: proc(fd: ^c.int, op: Op, payload: []byte, offsets: [2]int) -> bool {
    if !replayable_job(op, len(payload)) { return false }
    if op == .Attach {
        for value, i in offsets { put_u64(payload[JOB_ID+8*i:], u64(value)) }
    }
    close_fd(fd)
    fd^ = dial_local()
    if fd^ < 0 { return false }
    if op == .Start { return send_command(fd^, op, payload) == "" }
    return send_local(fd^, op, payload)
}

// Reserved local IPC status. Ordinary failures, including all peer errors, are final.
LOCAL_INTERRUPTED :: u8(0)

local_failure :: proc(call: ^Local_Call, message: string, interrupted := false) {
    packet: [MESSAGE_MAX]byte
    packet[0] = LOCAL_INTERRUPTED if interrupted && call.replayable else byte(Op.Failure)
    copy(packet[1:], message)
    call.out_len = frame_local(call.output[:], packet[:1+len(message)])
    call.out_pos = 0
    call.complete = true
}

close_local :: proc(slot: ^^Local_Call) {
    if slot^ == nil { return }
    call := slot^
    close_fd(&call.fd)
    detach_local_stream(call)
    free(call)
    slot^ = nil
}

detach_local_stream :: proc(call: ^Local_Call) {
    if call.stream != nil { free_stream(call.stream); call.stream = nil }
}

// Tries the address at once, and the coordinator when that brings nothing soon.
dial :: proc(b: ^Bridge) {
    if b.dialed != {} { return }
    b.sent_before = b.net.udp.sent
    b.dialed, b.failure = time.tick_now(), .None
    b.direct, _ = tp.endpoint_connect(&b.net.endpoint, {peer = b.peer, claim = b.claim, addresses = {b.address, b.last}, nearby = b.net.lan_port})
}

dial_hub :: proc(b: ^Bridge) {
    addresses: [2]tp.Address
    b.hub, _ = tp.endpoint_connect(&b.net.endpoint, {peer = b.relay.key, addresses = relay_addresses(b.relay, &addresses)})
    b.hub_tried = time.tick_now()
    if b.relay.mapped { mapping_begin(&b.mapping, &b.net.udp) }
}

end_dial :: proc(b: ^Bridge) {
    for id in ([2]tp.Connection{b.direct, b.introduced}) { _ = tp.endpoint_abort(&b.net.endpoint, id) }
    b.direct, b.introduced, b.dialed = 0, 0, {}
    if !b.coordinated { drop_hub(b) }
}

drop_hub :: proc(b: ^Bridge) {
    _ = tp.endpoint_abort(&b.net.endpoint, b.hub)
    b.hub, b.hub_ready, b.coordinated = 0, false, false
}

// Of two attempts, the reason that says most.
failure_rank :: proc(reason: tp.Disconnect_Reason) -> int {
    #partial switch reason {
    case .No_Path: return 2
    case .Absent: return 1
    }
    return 0
}

// Who is refused hears nothing, like who asks where nobody is.
connect_failure :: proc(reason: tp.Disconnect_Reason, sent := true, broadcast_failed := false) -> string {
    detail := "The computer may be off, unreachable, or not running this version of Eco, its key may have changed, or it does not allow this device or not this folder"
    #partial switch reason {
    case .No_Path: detail = "The coordinator reached that computer, and nothing gets through between the two networks, or it does not allow this folder"
    case .Absent: detail = "That computer does not answer at its address, and at the coordinator it is not there or does not know this device"
    }
    if sent { detail = fmt.tprintf("no response establishing a session. %s.", detail) }
    else { detail = "local UDP send failed. Check the network interface and route." }
    if broadcast_failed { detail = fmt.tprintf("Cannot enable local UDP broadcast. %s", detail) }
    return fmt.tprintf("cannot establish Noise session: no authenticated direct path (%s). %s %s", VERSION_TEXT, detail, DIRECT_HINT)
}

SILENCE :: 3*time.Second // on a link with an open stream, which brings something every two seconds

// A computer that restarted does not say that it forgot the link. When the link is silent a second one is tried
// beside it: once that has been there for a while and the first still says nothing, it takes its place.
tick_silence :: proc(b: ^Bridge, now: time.Tick) {
    e := &b.net.endpoint
    if time.tick_diff(b.heard, now) < SILENCE {
        if b.direct != 0 { _ = tp.endpoint_abort(e, b.direct); b.direct, b.second = 0, {} }
        return
    }
    if b.direct == 0 {
        b.direct, _ = tp.endpoint_connect(e, {peer = b.peer, claim = b.claim, addresses = {b.address, tp.address_from_endpoint(link_remote(&b.link))},
                                          nearby = b.net.lan_port})
        b.second = {}
    } else if b.second != {} && time.tick_diff(b.second, now) >= time.Second {
        next := b.direct
        b.direct, b.second = 0, {}
        lose_link(b, .Closed)
        b.link = {net = &b.net, id = next}
        b.received, b.heard = 0, now
    }
}

tick_dial :: proc(b: ^Bridge, now: time.Tick) {
    e := &b.net.endpoint
    if b.link.id != 0 {
        // After a silence the peer, or the way to it, has moved, and the coordinator says where it is.
        stats, _ := tp.connection_stats(e, b.link.id)
        if stats.packets_received != b.received || !bridge_busy(b) {
            b.received, b.heard = stats.packets_received, now
        }
        b.coordinated ||= time.tick_diff(b.heard, now) >= SILENCE
        if b.relay.address.kind != .None && b.coordinated && b.hub == 0 && time.tick_diff(b.hub_tried, now) >= time.Second {
            dial_hub(b)
            _ = tp.connection_coordinator(e, b.link.id, b.hub)
        }
        if b.hub_ready && mapping_external(&b.mapping) != b.mapping.told { mapping_advertise(&b.mapping, e, b.hub, true) }
        tick_silence(b, now)
        return
    }
    if b.dialed == {} { return }
    if b.relay.address.kind != .None && b.introduced == 0 && b.hub == 0 {
        if time.tick_diff(b.dialed, now) < 500*time.Millisecond && b.direct != 0 { return }
        if time.tick_diff(b.dialed, now) < CONNECT_SECONDS*time.Second {
            dial_hub(b)
            b.introduced, _ = tp.endpoint_connect(e, {peer = b.peer, claim = b.claim, coordinator = b.hub})
            return
        }
    }
    if b.direct == 0 && b.introduced == 0 {
        text := connect_failure(b.failure, b.net.udp.sent != b.sent_before, b.broadcast_failed)
        end_dial(b)
        for call in b.calls { if call != nil && call.waiting > 0 { call.waiting = 0; local_failure(call, text) } }
    }
}

bridge_busy :: proc(b: ^Bridge) -> bool {
    for call in b.calls { if call != nil && call.stream != nil { return true } }
    return false
}

bridge_event :: proc(b: ^Bridge, event: tp.Event) {
    e := &b.net.endpoint
    #partial switch event.kind {
    case .Connected:
        if event.connection == b.hub {
            b.hub_ready = true
            mapping_advertise(&b.mapping, e, b.hub)
            if b.link.id != 0 { tp.endpoint_network_changed(e) } // it is here because the link is silent
            return
        }
        if event.connection != b.direct && event.connection != b.introduced { return }
        if b.link.id != 0 { b.second = time.tick_now(); return }
        b.coordinated = event.connection == b.introduced
        if b.coordinated { b.introduced = 0 } else { b.direct = 0 }
        b.link = {net = &b.net, id = event.connection}
        b.received, b.heard = 0, time.tick_now()
        end_dial(b)
    case .Disconnected:
        switch event.connection {
        case b.link.id: lose_link(b, event.reason)
        case b.hub: b.hub, b.hub_ready = 0, false
        case b.direct, b.introduced:
            if event.connection == b.direct { b.direct = 0 } else { b.introduced = 0 }
            if b.failure == .None || failure_rank(event.reason) > failure_rank(b.failure) { b.failure = event.reason }
        }
    // This end serves nobody, whoever asks.
    case .Opened: _ = tp.stream_reset(e, event.stream)
    case .Reset:
        for call in b.calls { if call != nil && call.stream != nil && call.stream.id == event.stream { call.refused = event.code == RELAY_CODE } }
    }
}

// A call that only asked something asks the next connection. Of any other nobody knows what it did.
lose_link :: proc(b: ^Bridge, reason: tp.Disconnect_Reason) {
    why := "no answer from the other computer" if reason == .Timeout else "the other computer ended the session or restarted"
    text := fmt.tprintf("connection lost: %s; remote outcome may be unknown", why)
    for call in b.calls {
        if call == nil || call.stream == nil { continue }
        op := Op(call.input[2])
        again := !call.repeated && !call.complete && call.waiting > 0 && (op == .Ping || op == .Stat)
        detach_local_stream(call)
        if again { call.repeated = true }
        else if !call.complete {
            call.waiting = 0
            if call.out_pos > 0 && call.out_pos < call.out_len { close_fd(&call.fd) }
            local_failure(call, text, interrupted = true)
        }
    }
    b.last = {} if link_relayed(&b.link) else tp.address_from_endpoint(link_remote(&b.link))
    b.link = {}
    _ = tp.endpoint_abort(&b.net.endpoint, b.direct)
    b.direct, b.second = 0, {}
    drop_hub(b)
}

read_call_input :: proc(call: ^Local_Call) -> ([]byte, bool) {
    return read_frame(call.fd, call.input[:], &call.used)
}

// Reads one length-prefixed message from a nonblocking descriptor into a buffer of FRAME_MAX bytes.
// Returns nil until the message is complete, and false at end of stream or on a malformed length.
read_frame :: proc(fd: c.int, buffer: []byte, used: ^int, limit := MESSAGE_MAX) -> ([]byte, bool) {
    for _ in 0..<2 {
        needed := 2
        if used^ >= 2 {
            size := local_size(buffer[:2])
            if size <= 0 || size > min(limit, len(buffer)-2) { return nil, false }
            needed += size
        }
        n := eco_read(fd, &buffer[used^], c.int(needed-used^))
        if n <= 0 { return nil, n == -2 }
        used^ += int(n)
        if used^ == needed && needed > 2 {
            used^ = 0
            return buffer[2:needed], true
        }
    }
    return nil, true
}

// The first message of a call names the operation and opens its stream.
open_local :: proc(bridge: ^Bridge, call: ^Local_Call) {
    if bridge.link.id == 0 { dial(bridge); return }
    id, err := tp.stream_open(&bridge.net.endpoint, bridge.link.id)
    if err == .Gone { return } // its end is being told
    if err != nil {
        call.waiting = 0
        local_failure(call, "no remote stream available")
        return
    }
    call.stream = new_stream(&bridge.link, id)
    message := call.input[2:2+call.waiting]
    op := Op(message[0])
    call.replayable = replayable_job(op, len(message)-1) ||
                      op == .Command_Spec && len(message) == 6 && Op(message[1]) == .Start
    call.video = op == .Desktop_Stream
    _ = send_message(call.stream, message[0], message[1:])
    if op != .Ping && op != .Stat { call.waiting = 0 }
}

// The peer cannot signal a local interruption.
relay_reply :: proc(call: ^Local_Call, message: []byte) {
    if message[0] == LOCAL_INTERRUPTED {
        local_failure(call, "invalid remote reply")
        return
    }
    op := Op(message[0])
    call.complete = op == .Done || op == .Failure
    call.waiting = 0
    if call.route_started != {} && op == .Done {
        text := fmt.tprintf("%s\t%s\t%d us\n", "relay" if link_relayed(call.stream.link) else "udp", net.endpoint_to_string(link_remote(call.stream.link), context.temp_allocator),
                            i64(time.tick_since(call.route_started)/time.Microsecond))
        line := make([]byte, 1+len(text), context.temp_allocator)
        line[0] = byte(Op.Stdout)
        copy(line[1:], text)
        call.out_len = frame_local(call.output[:], line)
        call.out_len += frame_local(call.output[call.out_len:], message)
        call.route_started = {}
    } else {
        call.out_len = frame_local(call.output[:], message)
    }
    call.out_pos = 0
    if call.video {
        // A frame that arrived here makes room for another. The server takes no picture before.
        if op == .Info && len(message) == 6 { call.frame_left = int(get_u32(message[1:])) }
        if op == .Stdout {
            call.frame_left -= len(message)-1
            if call.frame_left == 0 { reply(call.stream, .Touch) }
        }
    }
}

// False when the call is over, also because its caller left. Its stream is then reset, which drops what still
// waits to go either way and ends what runs for it on the other computer.
forward_local :: proc(bridge: ^Bridge, call: ^Local_Call) -> bool {
    if call.fd < 0 { return false }
    if call.out_pos < call.out_len {
        body := call.output[call.out_pos:call.out_len]
        n := eco_write(call.fd, raw_data(body), c.int(len(body)))
        if n > 0 { call.out_pos += int(n) }
        if n == 0 || n == -1 { return false }
    }
    if call.complete && call.out_pos == call.out_len {
        if !call.batch { return false }
        detach_local_stream(call)
        call.complete, call.repeated = false, false
        call.opened = time.tick_now()
    }
    if call.stream == nil && call.waiting > 0 {
        open_local(bridge, call)
        return true
    }
    if call.stream == nil && !call.batch && time.tick_since(call.opened) >= 10*time.Second { return false }
    if !call.complete && call.waiting == 0 && (call.stream == nil || stream_ready(call.stream)) {
        // Header and body may arrive separately, even for localhost writes.
        for _ in 0..<CALL_QUEUE {
            message, ok := read_call_input(call)
            if !ok { return false }
            if message == nil { break }
            if call.stream != nil {
                if !send_message(call.stream, message[0], message[1:]) || !stream_ready(call.stream) { break }
                continue
            }
            op := Op(message[0])
            if op == .Session && !call.batch && len(message) == 1 {
                call.batch = true
                call.out_len, call.out_pos = frame_local(call.output[:], []byte{byte(Op.Ready)}), 0
                return true
            }
            if call.batch && op != .Ping && op != .Stat {
                local_failure(call, "local session accepts ping and stat")
                return true
            }
            if op == .Route {
                if len(message) != 1 { local_failure(call, "invalid route request"); return true }
                // Route diagnostics stay local. Only a standard ping crosses the wire.
                call.route_started = time.tick_now()
                message[0] = byte(Op.Ping)
            }
            call.waiting = len(message)
            open_local(bridge, call)
            return true
        }
    }
    if call.stream == nil { return true }
    _ = stream_ready(call.stream)
    for call.out_pos == call.out_len && !call.complete {
        packet: [MESSAGE_MAX]byte = ---
        message := read_message(call.stream, packet[:])
        if message == nil { break }
        relay_reply(call, message)
    }
    if call.stream.ended && !call.complete && bridge.link.id != 0 && call.out_pos == call.out_len {
        if call.refused { local_failure(call, RELAY_SCREEN if call.video else RELAY_REFUSED) }
        else { local_failure(call, "the other computer ended this request; its outcome may be unknown", interrupted = true) }
    }
    return true
}

client_daemon :: proc(path: string, endpoint: net.Endpoint, own: tp.Key_Pair, peer: tp.Key, claim: []byte) -> int {
    if !valid_local_path(path) { return error_exit("invalid or non-private IPC endpoint") }
    lock: c.int = -1
    when ODIN_OS != .Windows {
        lock_path := strings.concatenate({path, ".lock"}, context.temp_allocator)
        lock_name := strings.clone_to_cstring(lock_path, context.temp_allocator)
        lock = eco_lock_local(lock_name)
        if lock < 0 { return error_exit("another client daemon owns the socket") }
    }
    defer close_fd(&lock)
    name := strings.clone_to_cstring(path)
    defer delete(name)
    if eco_prepare_socket(name) < 0 { return error_exit("cannot prepare IPC endpoint") }
    listener := eco_listen_local(name)
    if listener < 0 { return error_exit("cannot listen on the local socket") }
    defer _ = eco_unlink(name)
    defer _ = eco_close(listener)
    bridge := new(Bridge)
    defer free(bridge)
    bridge.address, bridge.peer, bridge.claim = tp.address_from_endpoint(endpoint), peer, claim
    bridge.idle = time.tick_now()
    valid_relay: bool
    bridge.relay, valid_relay = relay_for_endpoint(endpoint)
    if !valid_relay { return error_exit("invalid IPv4 relay configuration") }
    any := net.Endpoint{address = net.IP4_Any}
    if family(endpoint) == .IP6 { any.address = net.IP6_Any }
    if !net_open(&bridge.net, any, {identity = own}) { return error_exit("cannot open UDP") }
    defer net_close(&bridge.net)
    defer mapping_end(&bridge.mapping)
    defer for &call in bridge.calls { close_local(&call) }
    if env("ECO_HOST") != "" && env("ECO_LAN") != "0" && lan_destination(endpoint).port != 0 {
        bridge.broadcast_failed = net.set_option(bridge.net.udp.socket, .Broadcast, true) != nil
        if !bridge.broadcast_failed { bridge.net.lan_port = u16(endpoint.port) }
    }

    _ = eco_ring_setup()
    defer eco_ring_close()
    for eco_stopping() == 0 {
        _, _ = runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
        for event in tp.endpoint_update(&bridge.net.endpoint, seconds()) { bridge_event(bridge, event) }
        now := time.tick_now()
        if net_changed(&bridge.net) { tp.endpoint_network_changed(&bridge.net.endpoint, &bridge.mapping.port) }
        tick_dial(bridge, now)
        for &call in bridge.calls {
            if call != nil { continue }
            fd := eco_accept_local(listener)
            if fd < 0 { break }
            call = new(Local_Call)
            call.fd, call.opened = fd, now
        }

        fds, events: [66]c.int
        fds[0], events[0] = bridge.net.fd, POLL_READ
        fds[1], events[1] = listener, POLL_READ
        count := 2
        active := false
        deadline: c.int = 1000 if bridge.dialed == {} else 50
        for &call in bridge.calls {
            if call == nil { continue }
            if !forward_local(bridge, call) {
                close_local(&call)
                continue
            }
            if call.stream != nil || call.waiting > 0 || !call.batch || call.out_pos < call.out_len { active = true }
            mask: c.int
            if !call.complete && call.waiting == 0 && (call.stream == nil || stream_ready(call.stream)) { mask |= POLL_READ }
            if call.out_pos < call.out_len { mask |= POLL_WRITE }
            if mask != 0 {
                fds[count], events[count] = call.fd, mask
                count += 1
            }
        }
        if active { bridge.idle = now }
        if !active && time.tick_since(bridge.idle) >= IDLE_LIFETIME { break }
        _ = eco_poll(raw_data(fds[:]), raw_data(events[:]), c.int(count), net_wait(&bridge.net, deadline))
    }
    return 0
}

valid_local_path :: proc(path: string) -> bool {
    when ODIN_OS == .Windows {
        return strings.has_prefix(path, `\\.\pipe\`) && len(path) > len(`\\.\pipe\`) &&
               len(path) <= 240 && strings.index_byte(path, 0) < 0
    } else {
        end := strings.last_index_byte(path, '/')
        if len(path) == 0 || path[0] != '/' || end <= 0 || end == len(path)-1 { return false }
        dir := strings.clone_to_cstring(path[:end], context.temp_allocator)
        return eco_check_private_dir(dir) == 1
    }
}
