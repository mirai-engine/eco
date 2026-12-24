package eco

import "core:c"
import "core:os"
import "core:time"

// A background job may own a pseudo-terminal. Its detached worker keeps the screen model, spools the
// raw output to `stdout` and serves a control endpoint that the server relays attaches and snapshots
// through. Detaching closes only the relay; the worker and the program keep running.

// The job's program runs on a pseudo-terminal of the requested size.
RUN_TTY :: 4
JOB_TTY_TIMEOUT :: 24*60*60*1000
JOB_TERMINAL_CLIENTS :: 8
// Output a slow attach may fall behind by before it is skipped ahead to a repaint of the screen.
JOB_CLIENT_BACKLOG :: 256*1024
JOB_SCREEN :: "screen"

Job_Relay :: enum u8 { None, Waiting, Open, Screen }
// Server_Call.kind of a relay: the snapshot's metadata went out, or the attach awaits the status.
RELAY_SCREEN_SENT :: 1
RELAY_ENDED :: 2

Job_Client :: struct {
    fd: c.int,
    input: [FRAME_MAX]byte,
    used: int,
    output: [dynamic]byte,
    sent: int,
    live, stale, closing: bool,
}

Job_Terminal :: struct {
    vt: Vt,
    master: c.int,
    listener: c.int,
    clients: [JOB_TERMINAL_CLIENTS]^Job_Client,
    // Input the pseudo-terminal has not accepted yet; clients are not read until it drains.
    pending: [MESSAGE_MAX]byte,
    pending_used, pending_offset: int,
    sender: ^Job_Client,
}

job_is_terminal :: proc(path: string) -> bool {
    request := job_file(path, "request")
    defer delete(request)
    file, err := os.open(request)
    if err != nil { return false }
    defer _ = os.close(file)
    header: [5]byte
    n, read_err := os.read_full(file, header[:])
    return read_err == nil && n == len(header) && header[4] & RUN_TTY != 0
}

valid_terminal_size :: proc(data: []byte) -> (rows, cols: u16, ok: bool) {
    rows = u16(data[0]) | u16(data[1]) << 8
    cols = u16(data[2]) | u16(data[3]) << 8
    ok = rows > 0 && cols > 0 && int(rows) <= VT_MAX_ROWS && int(cols) <= VT_MAX_COLS
    return
}

queue_frame :: proc(client: ^Job_Client, op: Op, payload: []byte = nil) -> bool {
    header := [3]byte{byte(1+len(payload)), byte((1+len(payload)) >> 8), byte(op)}
    _, err := append(&client.output, ..header[:])
    if err == nil { _, err = append(&client.output, ..payload) }
    return err == nil
}

queue_output :: proc(client: ^Job_Client, op: Op, data: []byte) -> bool {
    for offset := 0; offset < len(data); offset += MESSAGE_MAX-1 {
        if !queue_frame(client, op, data[offset:min(offset+MESSAGE_MAX-1, len(data))]) { return false }
    }
    return true
}

queue_repaint :: proc(terminal: ^Job_Terminal, client: ^Job_Client) -> bool {
    screen: [dynamic]byte
    defer delete(screen)
    return vt_repaint(&terminal.vt, &screen) && queue_output(client, .Stdout, screen[:])
}

queue_snapshot :: proc(vt: ^Vt, client: ^Job_Client) -> bool {
    text: [dynamic]byte
    defer delete(text)
    info := vt_info(vt, false, 0)
    done: [4]byte
    return vt_text(vt, &text) && queue_frame(client, .Info, info[:]) &&
           queue_output(client, .Stdout, text[:]) && queue_frame(client, .Done, done[:])
}

// False when the client went away.
flush_client :: proc(terminal: ^Job_Terminal, client: ^Job_Client) -> bool {
    for client.sent < len(client.output) {
        data := client.output[client.sent:]
        n := eco_write(client.fd, raw_data(data), c.int(min(len(data), 64*1024)))
        if n == -2 { return true }
        if n <= 0 { return false }
        client.sent += int(n)
    }
    clear(&client.output)
    client.sent = 0
    if client.stale {
        client.stale = false
        if !queue_repaint(terminal, client) { return false }
    }
    return true
}

drop_client :: proc(slot: ^^Job_Client) {
    client := slot^
    if client == nil { return }
    close_fd(&client.fd)
    delete(client.output)
    free(client)
    slot^ = nil
}

broadcast_output :: proc(terminal: ^Job_Terminal, data: []byte) {
    for &client in terminal.clients {
        if client == nil || !client.live || client.stale { continue }
        if len(client.output)-client.sent+len(data) > JOB_CLIENT_BACKLOG || !queue_output(client, .Stdout, data) {
            client.stale = true
        }
    }
}

resize_terminal :: proc(terminal: ^Job_Terminal, body: []byte) {
    rows, cols, ok := valid_terminal_size(body)
    if !ok || (int(rows) == terminal.vt.rows && int(cols) == terminal.vt.cols) { return }
    if terminal.master >= 0 { _ = eco_terminal_resize(terminal.master, rows, cols) }
    _ = vt_resize(&terminal.vt, int(rows), int(cols))
}

// False drops the client.
receive_client :: proc(terminal: ^Job_Terminal, client: ^Job_Client, message: []byte) -> bool {
    body := message[1:]
    #partial switch Op(message[0]) {
    case .Attach:
        if len(body) != 4 || client.live { return false }
        resize_terminal(terminal, body)
        client.live = true
        return queue_repaint(terminal, client)
    case .Input, .Job_Send:
        single := Op(message[0]) == .Job_Send
        if client.live == single || len(body) == 0 || terminal.master < 0 { return false }
        if single { terminal.sender = client }
        terminal.pending_used = copy(terminal.pending[:], body)
        terminal.pending_offset = 0
        return true
    case .Resize:
        if !client.live || len(body) != 4 { return false }
        resize_terminal(terminal, body)
        return true
    case .Snapshot:
        if client.live || client.closing || len(body) != 0 { return false }
        client.closing = true
        return queue_snapshot(&terminal.vt, client)
    }
    return false
}

// Status published means the screen file, written first, is complete.
persist_screen :: proc(path: string, vt: ^Vt, code: u32) -> bool {
    text: [dynamic]byte
    defer delete(text)
    info := vt_info(vt, true, code)
    if _, err := append(&text, ..info[:]); err != nil || !vt_text(vt, &text) { return false }
    part := job_file(path, "screen.part")
    final := job_file(path, JOB_SCREEN)
    defer delete(part)
    defer delete(final)
    file, err := os.open(part, {.Write, .Create, .Trunc}, {.Read_User, .Write_User})
    if err != nil { return false }
    n, write_err := os.write(file, text[:])
    sync_err := os.sync(file)
    close_err := os.close(file)
    return n == len(text) && write_err == nil && sync_err == nil && close_err == nil &&
           os.rename(part, final) == nil
}

// Tell attached clients how the job ended; a client that does not read in time misses it.
farewell_clients :: proc(terminal: ^Job_Terminal, code: u32) {
    done: [4]byte
    put_u32(done[:], code)
    for &client in terminal.clients {
        if client == nil { continue }
        if client.live && (client.stale || !queue_frame(client, .Done, done[:])) { drop_client(&client) }
    }
    deadline := time.tick_now()
    for time.tick_since(deadline) < time.Second {
        fds, events: [JOB_TERMINAL_CLIENTS]c.int
        count := 0
        for &client in terminal.clients {
            if client == nil { continue }
            if !flush_client(terminal, client) || client.sent == len(client.output) {
                drop_client(&client)
                continue
            }
            fds[count], events[count] = client.fd, POLL_WRITE
            count += 1
        }
        if count == 0 { break }
        _ = eco_poll(raw_data(fds[:]), raw_data(events[:]), c.int(count), 50)
    }
    for &client in terminal.clients { drop_client(&client) }
}

run_job_terminal :: proc(path: string, call: ^Server_Call, terminal: ^Job_Terminal, outputs: [2]^os.File,
                         children: c.int, expiry: u64, binding: ^Binding) -> (code: u32) {
    terminal.master = call.output[0]
    call.output[0] = -1
    defer close_fd(&terminal.master)
    spooled := 0
    bytes: [16*1024]byte
    for {
        if eco_stopping() != 0 || job_exists(path, "cancel") { return 130 }
        if !binding_valid(binding) || time.tick_since(call.deadline) >= 0 ||
           (expiry != 0 && u64(time.to_unix_seconds(time.now())) >= expiry) {
            return 124
        }
        for {
            fd := eco_accept_local(terminal.listener)
            if fd < 0 { break }
            accepted := false
            for &slot in terminal.clients {
                if slot != nil { continue }
                slot = new(Job_Client)
                if slot == nil { break }
                slot.fd = fd
                accepted = true
                break
            }
            if !accepted { _ = eco_close(fd) }
        }

        fds, events: [3+JOB_TERMINAL_CLIENTS]c.int
        fds[0], events[0] = children, POLL_READ
        fds[1], events[1] = terminal.listener, POLL_READ
        count := 2
        if terminal.master >= 0 {
            fds[count], events[count] = terminal.master, POLL_READ
            if terminal.pending_offset < terminal.pending_used { events[count] |= POLL_WRITE }
            count += 1
        }
        for client in terminal.clients {
            if client == nil { continue }
            mask: c.int = POLL_WRITE if client.sent < len(client.output) else 0
            if terminal.pending_offset == terminal.pending_used { mask |= POLL_READ }
            if mask != 0 {
                fds[count], events[count] = client.fd, mask
                count += 1
            }
        }
        _ = eco_poll(raw_data(fds[:]), raw_data(events[:]), c.int(count), 100)
        if events[0] & POLL_READ != 0 {
            for eco_read(children, raw_data(bytes[:]), c.int(len(bytes))) > 0 {}
        }

        if terminal.pending_offset < terminal.pending_used {
            accepted := false
            if terminal.master < 0 {
                terminal.pending_offset = terminal.pending_used
            } else {
                data := terminal.pending[terminal.pending_offset:terminal.pending_used]
                n := eco_write(terminal.master, raw_data(data), c.int(len(data)))
                if n > 0 {
                    terminal.pending_offset += int(n)
                    accepted = terminal.pending_offset == terminal.pending_used
                }
                else if n != -2 { terminal.pending_offset = terminal.pending_used }
            }
            if terminal.sender != nil && terminal.pending_offset == terminal.pending_used {
                sender := terminal.sender
                terminal.sender = nil
                sender.closing = true
                if accepted {
                    done: [4]byte
                    if !queue_frame(sender, .Done, done[:]) { clear(&sender.output) }
                }
            }
        }
        for _ in 0..<8 {
            if terminal.master < 0 { break }
            n := eco_read(terminal.master, raw_data(bytes[:]), c.int(len(bytes)))
            if n == -2 { break }
            // The pseudo-terminal reports EOF or EIO once every holder of its other side is gone.
            if n <= 0 { close_fd(&terminal.master); break }
            data := bytes[:n]
            if spooled < JOB_OUTPUT_MAX {
                kept := data[:min(len(data), JOB_OUTPUT_MAX-spooled)]
                written, err := os.write(outputs[0], kept)
                if err != nil || written != len(kept) { return 125 }
                spooled += len(kept)
                if spooled == JOB_OUTPUT_MAX {
                    _, _ = os.write_string(outputs[1],
                        "eco: terminal output spool is full; attach or snapshot for the live screen\n")
                }
            }
            vt_feed(&terminal.vt, data)
            broadcast_output(terminal, data)
        }
        for &client in terminal.clients {
            if client == nil { continue }
            for terminal.pending_offset == terminal.pending_used && !client.closing {
                message, ok := read_frame(client.fd, client.input[:], &client.used)
                if !ok || (message != nil && !receive_client(terminal, client, message)) {
                    drop_client(&client)
                    break
                }
                if message == nil { break }
            }
            if client == nil { continue }
            if client == terminal.sender { continue }
            if !flush_client(terminal, client) || (client.closing && client.sent == len(client.output)) {
                drop_client(&client)
            }
        }

        if call.pid > 0 {
            result := eco_child_poll(call.pid, c.int(call.confined), &call.exit_code)
            if result < 0 { call.pid = -1; return 125 }
            if result > 0 { call.pid = -1 }
        }
        if call.pid < 0 && terminal.master < 0 { return call.exit_code }
    }
}

// Server side: relay an attach or a snapshot between the stream and the job's control endpoint.

request_relay :: proc(stream: ^Stream, call: ^Server_Call) {
    message: [5]byte
    message[0] = byte(call.op)
    size := 1
    if call.op == .Attach {
        copy(message[1:], call.terminal[:])
        size = 5
    }
    if call.op == .Job_Send {
        call.input_used = frame_local(call.input_pending[:], call.relay_in[:call.relay_used])
    } else {
        call.input_used = frame_local(call.input_pending[:], message[:size])
    }
    call.input_offset = 0
    call.relay = .Open
    call.relay_used = 0
    call.kind = 0
    if call.op == .Attach { reply(stream, .Ready) }
}

open_screen :: proc(stream: ^Stream, call: ^Server_Call, buffer: []byte) -> bool {
    path := job_file(call.job_path, JOB_SCREEN)
    defer delete(path)
    file, err := os.open(path)
    if err != nil { fail_call(stream, call, "job has no screen snapshot"); return false }
    call.job_output[0] = file
    n, read_err := os.read_full(file, buffer[:VT_INFO_SIZE])
    if read_err != nil || n != VT_INFO_SIZE { fail_call(stream, call, "invalid job screen snapshot"); return false }
    reply(stream, .Info, buffer[:VT_INFO_SIZE])
    call.relay = .Screen
    call.size = VT_INFO_SIZE
    return true
}

pump_relay :: proc(stream: ^Stream, call: ^Server_Call, buffer: []byte) -> bool {
    switch call.relay {
    case .None:
    case .Waiting:
        if code, finished := job_status(call.job_path); finished {
            if call.op == .Snapshot { return open_screen(stream, call, buffer) }
            if call.op == .Job_Send {
                fail_call(stream, call, "job has exited")
                return false
            }
            if call.kind == RELAY_ENDED {
                finish_call(stream, call, code)
                return false
            }
            // An attach after the job ended replays its output like a plain attach.
            call.relay = .None
            return true
        }
        if call.kind != RELAY_ENDED {
            if fd := job_control_connect(call.job_path); fd >= 0 {
                call.file = fd
                request_relay(stream, call)
                return true
            }
        }
        if (call.kind == RELAY_ENDED || time.tick_since(stream.began) >= 2*time.Second) &&
           (call.poll_at == {} || time.tick_since(call.poll_at) >= time.Second) {
            call.poll_at = time.tick_now()
            if !job_exists(call.job_path, "claimed") {
                fail_call(stream, call, "job worker has not claimed the request; retry start with the same id")
            } else if lock := worker_lock(call.job_path); lock >= 0 {
                _ = eco_close(lock)
                if _, finished_now := job_status(call.job_path); !finished_now {
                    fail_call(stream, call, "job worker exited without status; result is unknown")
                }
            }
        }
    case .Open:
        message, ok := read_frame(call.file, call.relay_in[:], &call.relay_used)
        if ok && message == nil { return false }
        op := Op(message[0]) if ok else .Done
        if call.op == .Job_Send && (!ok || op != .Done) {
            // A dropped acknowledgement must not replay keystrokes.
            fail_call(stream, call, "job input delivery unknown")
            return false
        }
        if !ok || (call.op == .Snapshot && call.kind == 0 && op != .Info) {
            // The job is ending: a snapshot reads the screen it publishes, an attach its status.
            close_fd(&call.file)
            call.input_used, call.input_offset = 0, 0
            if call.op == .Snapshot && call.kind != 0 {
                fail_call(stream, call, "job worker disconnected during the snapshot")
                return false
            }
            if call.op == .Attach { call.kind = RELAY_ENDED }
            call.relay = .Waiting
            return false
        }
        body := message[1:]
        #partial switch op {
        case .Done:
            if len(body) != 4 { fail_call(stream, call, "invalid job status"); return false }
            finish_call(stream, call, get_u32(body))
            return false
        case .Info:
            if call.op != .Snapshot || call.kind != 0 || len(body) != VT_INFO_SIZE {
                fail_call(stream, call, "invalid job screen")
                return false
            }
            call.kind = RELAY_SCREEN_SENT
        case .Stdout:
        case:
            fail_call(stream, call, "invalid job terminal message")
            return false
        }
        reply(stream, op, body)
        return true
    case .Screen:
        n, err := os.read_at(call.job_output[0], buffer, i64(call.size))
        if err != nil && err != .EOF { fail_call(stream, call, "cannot read job screen"); return false }
        if n == 0 { finish_call(stream, call, 0); return false }
        call.size += u64(n)
        reply(stream, .Stdout, buffer[:n])
        return true
    }
    return false
}

// Input and resizes from an interactive attach, one message at a time.
receive_relay :: proc(call: ^Server_Call, message: []byte) {
    op := Op(message[0])
    if call.relay != .Open || call.op != .Attach { return }
    if (op == .Input && len(message) > 1) || (op == .Resize && len(message) == 5) {
        call.input_used = frame_local(call.input_pending[:], message)
        call.input_offset = 0
    }
}
