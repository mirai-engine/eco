package eco

import "base:runtime"
import "core:c"
import "core:crypto/ecdh"
import "core:encoding/hex"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import "core:time"
import "deps:blake3"

Op :: enum u8 {
    Ping = 1, Stat, List, Read, Write, Hash, Watch, Run, Tty, Tcp, Udp, Start, Attach, Jobs, Kill,
    Upload = 16, Commit, Cancel, Touch, Input, Input_End, Resize, Session,
    Desktop_Capture = 24, Desktop_Stream, Desktop_Input, Command_Spec, Arguments, Snapshot,
    Desktop_Query = 30, Desktop_Control,
    Stdout = 32, Stderr, Entry, Info, Digest, Done, Failure, Ready, Output_End,
    Shares = 41, Request_Share, Route, Job_Send, Job_Wait, Agent, Request_Agents,
}

Access :: enum { Read, Write, Run, Tunnel }

// Flags of a command request.
RUN_STDIN :: 1
// The first argument is a script for the POSIX shell, the rest its positional parameters.
RUN_SHELL :: 2
SHELL_PATH_MAX :: 1024
SHELL_MISSING :: "Git Bash is required on Windows: install Git for Windows " +
                 "(https://git-scm.com/download/win) and keep git.exe on PATH"

Server :: struct {
    udp: net.UDP_Socket,
    listen: net.Endpoint,
    invite: Invitation,
    relay: net.Endpoint,
    own: ecdh.Private_Key,
    // Trust store of client keys, read on every handshake so a revocation applies at once.
    clients: string,
    pairing: ^Pairing,
    access: Access,
    policy: Policy,
    policy_file: string,
    policy_required, controlled: bool,
    root: c.int,
    root_path, jobs: string,
    desktop_socket: cstring,
    desktop_stream: ^Stream,
    links: [16]^Link,
    rate_at: time.Tick,
    handshakes: int,
}

Server_Call :: struct {
    op: Op,
    request: Share_Request,
    file, parent, pid: c.int,
    output: [2]c.int,
    input: c.int,
    input_used, input_offset: int,
    // Room for a framed message when the call relays to a job's control endpoint.
    input_pending: [FRAME_MAX]byte,
    directory: rawptr,
    leaf, temp: [256]byte,
    hashing: blake3.Hasher,
    done, committed, connecting, input_end, output_end: bool,
    deadline, poll_at: time.Tick,
    size, stamp: u64,
    kind: u8,
    exit_code: u32,
    command_data: []byte,
    command_used: int,
    desktop: ^Desktop_Call,
    job_path: string,
    job_output: [2]^os.File,
    relay: Job_Relay,
    relay_in: [FRAME_MAX]byte,
    relay_used: int,
    terminal: [4]byte,
    agent: [32]byte, // The permission an agent worker started with.
}

CALL_QUEUE :: 8
PATH_OUTSIDE_ROOT :: -2
PATH_LINK_BLOCKED :: -3

reply :: proc(stream: ^Stream, op: Op, body: []byte = nil) {
    _ = send_message(stream, u8(op), body)
}

finish_call :: proc(stream: ^Stream, call: ^Server_Call, code: u32) {
    value: [4]byte
    put_u32(value[:], code)
    reply(stream, .Done, value[:])
    call.done = true
}

fail_call :: proc(stream: ^Stream, call: ^Server_Call, message: string) {
    reply(stream, .Failure, transmute([]byte)message)
    call.done = true
}

close_fd :: proc(fd: ^c.int) {
    if fd^ >= 0 {
        _ = eco_close(fd^)
        fd^ = -1
    }
}

dispose_call :: proc(call: ^Server_Call) {
    if call == nil { return }
    if call.pid > 0 { eco_child_kill(call.pid) }
    if call.directory != nil { eco_dir_close(call.directory) }
    if call.desktop != nil { dispose_desktop(call.desktop) }
    for file in call.job_output { if file != nil { _ = os.close(file) } }
    if call.job_path != "" { delete(call.job_path) }
    if call.command_data != nil { delete(call.command_data) }
    close_fd(&call.input)
    close_fd(&call.output[0])
    close_fd(&call.output[1])
    close_fd(&call.file)
    if call.parent >= 0 && call.temp[0] != 0 && !call.committed {
        _ = eco_remove(call.parent, cstring(&call.temp[0]))
    }
    close_fd(&call.parent)
    free(call)
}

close_server_stream :: proc(slot: ^^Stream) {
    dispose_call(cast(^Server_Call)slot^.application)
    free_stream(slot)
}

close_link :: proc(slot: ^^Link) {
    for &stream in slot^.streams {
        if stream != nil { close_server_stream(&stream) }
    }
    close_fd(&slot^.scope)
    free_link(slot)
}

free_link :: proc(slot: ^^Link) {
    reset_link(slot^)
    free(slot^)
    slot^ = nil
}

parent_for :: proc(root: c.int, path: []byte, leaf: ^[256]byte) -> c.int {
    if len(path) == 0 || len(path) >= MESSAGE_MAX || strings.index_byte(string(path), 0) >= 0 {
        return -1
    }
    if path[0] == '/' { return PATH_OUTSIDE_ROOT }
    when ODIN_OS == .Windows {
        if path[0] == '\\' || (len(path) > 1 && path[1] == ':') { return PATH_OUTSIDE_ROOT }
    }
    start := 0
    for i in 0..=len(path) {
        if i < len(path) {
            separator := path[i] == '/'
            when ODIN_OS == .Windows { separator = separator || path[i] == '\\' }
            if !separator { continue }
        }
        if string(path[start:i]) == ".." { return PATH_OUTSIDE_ROOT }
        start = i+1
    }
    name: [MESSAGE_MAX]byte
    copy(name[:], path)
    return eco_parent(root, cstring(&name[0]), raw_data(leaf[:]), c.int(len(leaf)))
}

path_error :: proc(status: c.int, fallback: string) -> string {
    switch status {
    case PATH_OUTSIDE_ROOT:
        return "path escapes the server root or granted directory. Use a relative path without '..'."
    case PATH_LINK_BLOCKED:
        return "path uses a symlink or reparse point. Use a direct path inside the server root."
    }
    return fallback
}

stat_call :: proc(stream: ^Stream, call: ^Server_Call, first: bool) -> bool {
    size, stamp: u64
    kind: u8
    status := eco_stat(call.parent, cstring(&call.leaf[0]), &size, &kind, &stamp)
    if status < 0 && first {
        fail_call(stream, call, path_error(status, "path does not exist or cannot be inspected"))
        return false
    }
    if first || size != call.size || stamp != call.stamp || kind != call.kind {
        call.size, call.stamp, call.kind = size, stamp, kind
        data: [17]byte
        data[0] = kind
        put_u64(data[1:], size)
        put_u64(data[9:], stamp)
        reply(stream, .Info, data[:])
    }
    return true
}

// A job's program may run on a pseudo-terminal of its own; an interactive one always reads input.
start_process :: proc(root: c.int, call: ^Server_Call, data: []byte, confined := false, job := false, rights := CAP_WRITE) -> string {
    if len(data) < 13 || len(data) > COMMAND_SPEC_MAX || data[len(data)-1] != 0 {
        return "invalid run arguments"
    }
    timeout := get_u32(data)
    flags := data[4]
    rows := u16(data[5]) | u16(data[6]) << 8
    cols := u16(data[7]) | u16(data[8]) << 8
    job_tty := job && flags & RUN_TTY != 0
    if job_tty { call.op = .Tty }
    tty := call.op == .Tty
    if flags & ~u8(RUN_STDIN|RUN_SHELL|RUN_TTY) != 0 || (flags & RUN_TTY != 0 && !job) ||
       (tty && (rows == 0 || cols == 0 || (flags & RUN_STDIN != 0) == job_tty)) {
        return "invalid terminal options"
    }
    body := data[9:]
    cwd_end := strings.index_byte(string(body), 0)
    if timeout == 0 || timeout > 24*60*60*1000 || cwd_end <= 0 || cwd_end == len(body)-1 {
        return "invalid work directory or timeout"
    }

    parent := parent_for(root, body[:cwd_end], &call.leaf)
    if parent < 0 {
        return path_error(parent, "invalid or inaccessible working directory")
    }
    defer _ = eco_close(parent)
    dir := eco_open(parent, cstring(&call.leaf[0]), 1)
    if dir < 0 {
        return path_error(dir, "cannot open working directory")
    }
    defer _ = eco_close(dir)

    words: [65]cstring
    // NUL termini are already present in the wire buffer.
    offset := cwd_end+1
    count := 0
    for offset < len(body) {
        if count == len(words)-1 || (count == 0 && body[offset] == 0) {
            return "invalid executable or too many arguments"
        }
        words[count] = cstring(&body[offset])
        count += 1
        offset += strings.index_byte(string(body[offset:]), 0)+1
    }
    // The shell, -c, a script, $0 and up to 64 words, then the terminator.
    shell_args: [69]cstring
    shell_path: [SHELL_PATH_MAX]byte
    encoded: []byte
    defer delete(encoded)
    args := words[:]
    if flags & RUN_SHELL != 0 {
        if eco_posix_shell(&shell_path[0], SHELL_PATH_MAX) <= 0 { return SHELL_MISSING }
        ok: bool
        encoded, ok = shell_arguments(shell_args[:], cstring(&shell_path[0]), words[:count])
        if !ok { return "out of memory" }
        args = shell_args[:]
    }
    scope := root if confined else -1
    if confined && eco_scope_supported() != 1 { return "OS cannot enforce the execution scope" }
    gpu, writable := c.int(rights & CAP_GPU != 0), c.int(rights & CAP_WRITE != 0)
    if tty {
        call.pid = eco_spawn_pty(raw_data(args[:]), &call.output[0], dir, rows, cols, scope, gpu, writable)
    } else {
        input := &call.input if flags & RUN_STDIN != 0 else nil
        call.pid = eco_spawn(raw_data(args[:]), raw_data(call.output[:]), dir, input, scope, gpu, writable)
    }
    if call.pid < 0 {
        return "cannot start executable"
    }
    call.deadline = time.tick_add(time.tick_now(), time.Duration(timeout)*time.Millisecond)
    return ""
}

open_run :: proc(stream: ^Stream, call: ^Server_Call, body: []byte) {
    if error := start_process(stream.link.scope, call, body, stream.link.confined, false, execution_rights(stream.link)); error != "" {
        fail_call(stream, call, error)
    }
}

open_call :: proc(server: ^Server, stream: ^Stream, call: ^Server_Call, message: []byte) {
    if !binding_valid(&stream.link.binding, true) {
        fail_call(stream, call, "access changed, reconnect")
        stream.link.binding.checked = {}
        return
    }
    if !relay_allows(message) {
        if using_relay(stream.link) {
            fail_call(stream, call, DIRECT_REQUIRED)
            return
        }
        stream.direct_only = true
    }
    call.op = Op(message[0])
    body := message[1:]
    if call.op != .Command_Spec {
        open_operation(server, stream, call, body)
        return
    }

    if len(body) != 5 {
        fail_call(stream, call, "invalid command header")
        return
    }
    call.op = Op(body[0])
    size := int(get_u32(body[1:]))
    if (call.op != .Run && call.op != .Tty && call.op != .Start && call.op != .Desktop_Input) ||
       size < MESSAGE_MAX || size > COMMAND_SPEC_MAX {
        fail_call(stream, call, "invalid command type or argument size")
        return
    }
    if call.op == .Desktop_Input {
        // Long `type` text and clipboard contents arrive like long command lines.
        if !allow_desktop(server, stream, call) { return }
    } else if !allow_command(server, stream, call) { return }
    call.command_data = make([]byte, size)
    reply(stream, .Ready)
}

job_op :: proc(op: Op) -> bool {
    return (op >= .Start && op <= .Kill) || op == .Snapshot || op == .Job_Send || op == .Job_Wait
}

allow_command :: proc(server: ^Server, stream: ^Stream, call: ^Server_Call) -> bool {
    job := job_op(call.op)
    error: string
    if server.access != .Run || stream.link.rights & CAP_RUN == 0 {
        error = "persistent jobs are disabled" if job else "execution is disabled"
    } else if job {
        if stream.link.binding.once != 0 && call.op == .Start {
            error = "allow once requires a foreground terminal"
        } else if server.jobs == "" {
            error = "background job storage is not configured. Set ECO_JOBS on the server."
        } else if stream.link.confined && eco_scope_supported() != 1 {
            error = "OS cannot enforce the execution scope"
        }
    }
    if error != "" { fail_call(stream, call, error) }
    return error == ""
}

open_operation :: proc(server: ^Server, stream: ^Stream, call: ^Server_Call, body: []byte) {
    stream.bulk = call.op == .Read || call.op == .Write
    if call.op == .Agent { open_agent(server, stream, call, body); return }
    if call.op == .Request_Agents { request_agents(server, stream, call, string(body)); return }
    if call.op == .Shares { list_shares(server, stream, call, body); return }
    if call.op == .Request_Share { request_share(server, stream, call, string(body)); return }
    if call.op == .Ping {
        if len(body) != 0 { fail_call(stream, call, "invalid ping"); return }
        finish_call(stream, call, 0)
        return
    }
    if job_op(call.op) {
        if allow_command(server, stream, call) { open_job(server, stream, call, body) }
        return
    }
    if call.op == .Tcp || call.op == .Udp {
        if (server.access != .Run && server.access != .Tunnel) || stream.link.rights & CAP_TUNNEL == 0 {
            fail_call(stream, call, "forwarding is disabled")
            return
        }
        open_tunnel(stream, call, body)
        return
    }
    if call.op == .Run || call.op == .Tty {
        if allow_command(server, stream, call) { open_run(stream, call, body) }
        return
    }
    if desktop_op(call.op) {
        open_desktop(server, stream, call, body)
        return
    }
    if call.op < .Stat || call.op > .Watch {
        fail_call(stream, call, "unsupported request")
        return
    }
    if call.op == .Write && ((server.access != .Write && server.access != .Run) || stream.link.rights & CAP_WRITE == 0) {
        fail_call(stream, call, "writes are disabled")
        return
    }

    if call.op != .Write && stream.link.rights & CAP_READ == 0 {
        fail_call(stream, call, "reads are disabled")
        return
    }
    call.parent = parent_for(stream.link.scope, body, &call.leaf)
    if call.parent < 0 {
        fail_call(stream, call, path_error(call.parent, "invalid or inaccessible path"))
        return
    }
    leaf := cstring(&call.leaf[0])
    #partial switch call.op {
    case .Stat, .Watch:
        if stat_call(stream, call, true) && call.op == .Stat { finish_call(stream, call, 0) }
    case .List:
        dir := eco_open(call.parent, leaf, 1)
        if dir < 0 {
            fail_call(stream, call, path_error(dir, "cannot open directory"))
            return
        }
        call.directory = eco_directory(dir)
        if call.directory == nil {
            _ = eco_close(dir)
            fail_call(stream, call, "cannot open directory")
        }
    case .Read, .Hash:
        call.file = eco_open(call.parent, leaf, 0)
        if call.file < 0 {
            fail_call(stream, call, path_error(call.file, "cannot open regular file"))
            return
        }
        blake3.init(&call.hashing)
    case .Write:
        ticket: [16]byte
        random_bytes(ticket[:])
        copy(call.temp[:], ".eco-part-")
        name := hex.encode(ticket[:])
        copy(call.temp[10:], name)
        delete(name)
        call.file = eco_file_create(call.parent, cstring(&call.temp[0]))
        if call.file < 0 {
            call.temp[0] = 0
            fail_call(stream, call, "cannot create temporary file")
            return
        }
        blake3.init(&call.hashing)
        reply(stream, .Ready)
    }
}

write_fd :: proc(fd: c.int, data: []byte) -> bool {
    left := data
    for len(left) > 0 {
        n := eco_write(fd, raw_data(left), c.int(len(left)))
        if n <= 0 { return false }
        left = left[n:]
    }
    return true
}

// A slow sync can cross the grant deadline. Check it at the final rename on both transports.
commit_upload :: proc(file, parent: c.int, temporary, target: cstring, expiry: u64) -> bool {
    return eco_sync(file) == 0 &&
           (expiry == 0 || u64(time.to_unix_seconds(time.now())) < expiry) &&
           eco_rename(parent, temporary, target) == 0
}

receive_call :: proc(server: ^Server, stream: ^Stream, call: ^Server_Call, message: []byte) {
    op := Op(message[0])
    body := message[1:]
    if op == .Touch && len(body) == 0 {
        id: [4]byte
        put_u32(id[:], stream.id)
        _ = send_record(stream.link, .Stream_Alive, id[:], stream.link.remote)
        return
    }
    if op == .Cancel && len(body) == 0 {
        finish_call(stream, call, 130)
        return
    }
    if call.op == .Desktop_Control { receive_control(stream, call, op, body); return }
    if call.command_data != nil {
        pending := call.command_data[call.command_used:]
        if op != .Arguments || len(body) == 0 || len(body) > len(pending) {
            fail_call(stream, call, "invalid command arguments")
            return
        }
        call.command_used += copy(pending, body)
        if call.command_used == len(call.command_data) {
            open_operation(server, stream, call, call.command_data)
            delete(call.command_data)
            call.command_data = nil
        }
        return
    }
    if call.op == .Attach && call.relay != .None {
        receive_relay(call, message)
        return
    }
    if call.op == .Tcp || call.op == .Udp {
        if op == .Input && !call.input_end && (len(body) > 0 || call.op == .Udp) {
            call.input_used = copy(call.input_pending[:], body)
            call.input_offset = 0
            if len(body) == 0 && eco_write(call.file, raw_data(body), 0) != 0 {
                fail_call(stream, call, "cannot forward empty datagram")
            }
        } else if op == .Input_End && len(body) == 0 && call.op == .Tcp {
            _ = eco_net_fin(call.file)
            call.input_end = true
        } else {
            fail_call(stream, call, "unexpected tunnel message")
        }
        return
    }
    if call.op == .Run || call.op == .Tty {
        tty := call.op == .Tty
        if op == .Input && len(body) > 0 {
            if call.input >= 0 || (tty && call.output[0] >= 0) {
                call.input_used = copy(call.input_pending[:], body)
                call.input_offset = 0
            }
            return
        }
        if op == .Input_End && len(body) == 0 && !tty {
            close_fd(&call.input)
            return
        }
        if op == .Resize && len(body) == 4 && tty && call.output[0] >= 0 {
            rows := u16(body[0]) | u16(body[1]) << 8
            cols := u16(body[2]) | u16(body[3]) << 8
            if rows > 0 && cols > 0 { _ = eco_terminal_resize(call.output[0], rows, cols) }
            return
        }
    }
    if call.op != .Write {
        fail_call(stream, call, "unexpected request data")
        return
    }
    #partial switch op {
    case .Upload:
        if len(body) == 0 || !write_fd(call.file, body) {
            fail_call(stream, call, "failed to write file")
            return
        }
        blake3.update(&call.hashing, body)
    case .Commit:
        digest := blake3.final(&call.hashing)
        if len(body) != len(digest) || string(body) != string(digest[:]) {
            fail_call(stream, call, "BLAKE3 verification failed")
            return
        }
        if !binding_valid(&stream.link.binding, true) ||
           !commit_upload(call.file, call.parent, cstring(&call.temp[0]), cstring(&call.leaf[0]),
                          stream.link.grant_expiry) {
            fail_call(stream, call, "cannot replace file")
            return
        }
        call.committed = true
        finish_call(stream, call, 0)
    case:
        fail_call(stream, call, "unexpected upload message")
    }
}

pump_run :: proc(stream: ^Stream, call: ^Server_Call, buffer: []byte) -> bool {
    progressed := false
    for &fd, i in call.output {
        if fd < 0 { continue }
        n := eco_read(fd, raw_data(buffer), c.int(len(buffer)))
        if n == 0 {
            close_fd(&fd)
        } else if n > 0 {
            reply(stream, .Stdout if i == 0 else .Stderr, buffer[:n])
            progressed = true
        } else if n != -2 && call.op == .Tty {
            close_fd(&fd)
        } else if n != -2 {
            fail_call(stream, call, "failed to read child output")
            return false
        }
    }
    if call.pid > 0 {
        result := eco_child_poll(call.pid, &call.exit_code)
        if result < 0 {
            call.pid = -1
            fail_call(stream, call, "cannot reap process")
            return false
        }
        if result > 0 { call.pid = -1 }
    }
    if call.pid < 0 && call.output == {-1, -1} {
        finish_call(stream, call, call.exit_code)
    }
    return progressed
}

pump_call :: proc(stream: ^Stream, call: ^Server_Call, buffer: []byte) -> bool {
    #partial switch call.op {
    case .Request_Share, .Request_Agents:
        if time.tick_since(call.deadline) >= 0 { fail_call(stream, call, "access request expired") }
    case .Desktop_Capture, .Desktop_Stream, .Desktop_Input, .Desktop_Query, .Desktop_Control:
        return pump_desktop(stream, call)
    case .Attach, .Snapshot, .Job_Send, .Job_Wait:
        if call.relay != .None { return pump_relay(stream, call, buffer) }
        return pump_job(stream, call, buffer)
    case .Jobs:
        return pump_job_list(stream, call, buffer)
    case .Read, .Hash:
        n := eco_read(call.file, raw_data(buffer), c.int(len(buffer)))
        if n < 0 { fail_call(stream, call, "failed to read file"); return false }
        if n == 0 {
            digest := blake3.final(&call.hashing)
            reply(stream, .Digest, digest[:])
            finish_call(stream, call, 0)
            return false
        }
        blake3.update(&call.hashing, buffer[:n])
        if call.op == .Read { reply(stream, .Stdout, buffer[:n]) }
        return true
    case .List:
        n := eco_dir_next(call.directory, raw_data(buffer), c.int(len(buffer)))
        if n < 0 { fail_call(stream, call, "failed to read directory"); return false }
        if n == 0 { finish_call(stream, call, 0); return false }
        reply(stream, .Entry, buffer[:n])
        return true
    case .Watch:
        if call.poll_at == {} || time.tick_since(call.poll_at) >= 250*time.Millisecond {
            _ = stat_call(stream, call, false)
            call.poll_at = time.tick_now()
        }
    case .Run, .Tty:
        return pump_run(stream, call, buffer)
    case .Tcp, .Udp:
        return pump_tunnel(stream, call, buffer)
    }
    return false
}

process_stream :: proc(server: ^Server, slot: ^^Stream) -> bool {
    stream := slot^
    if (stream.direct_only && using_relay(stream.link)) ||
       time.tick_since(stream.last_seen) >= ACTIVE_TIMEOUT {
        close_server_stream(slot)
        return false
    }
    buffer: [MESSAGE_MAX]byte
    call := cast(^Server_Call)stream.application
    if call == nil && !stream.finished {
        message := read_message(stream, buffer[:])
        if message != nil {
            call = new(Server_Call)
            call.file, call.parent, call.pid = -1, -1, -1
            call.output = {-1, -1}
            call.input = -1
            stream.application = call
            open_call(server, stream, call, message)
        }
    }

    progressed := false
    if call != nil {
        if (call.op == .Run || call.op == .Tty) && !call.done &&
           call.deadline != {} && time.tick_since(call.deadline) >= 0 {
            if call.pid > 0 { eco_child_kill(call.pid) }
            call.pid = -1
            fail_call(stream, call, "execution timed out")
        }
        if call.agent != {} && !call.done && !agent_call_valid(server, stream.link, call) {
            if call.pid > 0 { eco_child_kill(call.pid) }
            call.pid = -1
            fail_call(stream, call, "agent access ended")
        }
        for i in 0..<window_for(stream) {
            if call.done { break }
            if call.op == .Desktop_Control && call.desktop.phase != .Waiting { break }
            if call.input_offset < call.input_used {
                if !pump_input(call) { break }
            }
            message := read_message(stream, buffer[:])
            if message == nil { break }
            receive_call(server, stream, call, message)
        }
        for i in 0..<window_for(stream) {
            if call.done || call.command_data != nil || ikcp_waitsnd(stream.kcp) >= c.int(window_for(stream)) { break }
            if !pump_call(stream, call, buffer[:MESSAGE_MAX-1]) { break }
            progressed = true
        }
        if call.done {
            // Release filesystem handles and kill a canceled child without waiting for delivery.
            dispose_call(call)
            stream.application = nil
            stream.finished = true
        }
    }
    flush_stream(stream)
    if stream.finished && ikcp_waitsnd(stream.kcp) == 0 { close_server_stream(slot) }
    return progressed
}

receive_server :: proc(server: ^Server, udp: net.UDP_Socket, packet, scratch: []byte,
                       from: net.Endpoint) {
    header, ok := parse_header(packet)
    if !ok { return }
    if header.kind == .Find_Code {
        if udp == server.udp { lan_invite(server, packet, header, from) }
        return
    }
    if header.kind == .Found_Code { return }
    if header.kind == .Pair || header.kind == .Code_Pair {
        p := server.pairing
        if header.kind == .Code_Pair {
            // After consuming the code only the original final packet may
            // retrieve the pending or resolved decision.
            retry := p.active && p.invited && p.completed && header.nonce == 1 &&
                     p.id == header.id && udp == p.socket && same_endpoint(p.remote, from)
            if !retry && !invite_route(&server.invite, header.id, from, udp != server.udp) { return }
        } else if udp != server.udp || invite_live(&server.invite) { return }
        receive_pair(server, udp, packet, header, from)
        return
    }
    for link in server.links {
        if link == nil || link.id != header.id { continue }
        if header.kind == .Hello {
            known := same_endpoint(from, link.remote) || same_endpoint(from, server.relay)
            if !link.verified && known &&
               string(link.client_hello[:link.hello_len]) == string(packet) {
                // The direct request may have arrived over a one-way path. Only a valid
                // post-handshake record may select this alternate return address.
                if !same_endpoint(from, link.remote) { link.path = from }
                _, _ = net.send_udp(udp, link.server_hello[:link.welcome_len], from)
            }
        } else {
            if link.closing || (link.grant_expiry != 0 && u64(time.to_unix_seconds(time.now())) >= link.grant_expiry) {
                return
            }
            if query := receive_record(link, header, from, packet, scratch, true, udp);
               query != nil {
                if !binding_valid(&link.binding, true) {
                    _ = send_record(link, .Close, []byte{0}, link.remote)
                    link.closing = true
                    return
                }
                if header.kind == .Desktop_IDR { request_idr(server.desktop_stream, link, query) } else { answer_query(link, query) }
            }
        }
        return
    }
    if header.kind != .Hello || len(packet) < HELLO_MIN || len(packet) > HELLO_MAX { return }
    if server.rate_at == {} || time.tick_since(server.rate_at) >= time.Second {
        server.rate_at = time.tick_now()
        server.handshakes = 0
    }
    if server.handshakes >= 128 { return }
    for &slot in server.links {
        if slot != nil { continue }
        server.handshakes += 1
        slot = accept_link(server, udp, from, packet, header)
        return
    }
}

EXIT_ADDRESS_IN_USE :: 98
EXIT_SERVER_LOCKED :: 99

server_lock :: proc() -> c.int {
    home := eco_home()
    if home == "" { return -1 }
    return config_lock(fmt.tprintf("%s/server", home))
}

serve :: proc(endpoint: net.Endpoint, own: ^ecdh.Private_Key, clients: string,
              root: string, access: Access, policy: Policy, jobs: string) -> int {
    lock := server_lock()
    if lock < 0 {
        fmt.eprintln("eco: server already running or server.lock unavailable in ECO_HOME")
        return EXIT_SERVER_LOCKED
    }
    defer close_fd(&lock)
    root_c := strings.clone_to_cstring(root)
    defer delete(root_c)
    fd := eco_root(root_c)
    if fd < 0 { return error_exit("cannot open the server root") }
    defer _ = eco_close(fd)
    shell_path: [SHELL_PATH_MAX]byte
    if access == .Run && eco_posix_shell(&shell_path[0], SHELL_PATH_MAX) <= 0 { return error_exit(SHELL_MISSING) }
    udp, err := net.make_bound_udp_socket(endpoint.address, endpoint.port)
    if err != nil {
        exit := error_exit("cannot listen on UDP", err)
        return EXIT_ADDRESS_IN_USE if err == net.Bind_Error.Address_In_Use else exit
    }
    udp_fd := eco_socket_fd(uintptr(udp))
    if udp_fd < 0 { net.close(udp); return error_exit("cannot register UDP socket") }
    defer _ = eco_close(udp_fd)
    if eco_fd_setup(udp_fd, 1) < 0 { return error_exit("cannot configure UDP socket") }
    relay, configured := relay_for_endpoint(endpoint)
    if !configured {
        return error_exit("invalid IPv4 relay configuration")
    }
    // Keep LAN replies off the outbound mapping. On macOS a local exchange can make
    // subsequent sends to the public relay on the same socket fail with EHOSTUNREACH.
    sockets := [2]net.UDP_Socket{udp, 0}
    socket_count := 1
    wan_fd: c.int = -1
    defer close_fd(&wan_fd)
    if relay.endpoint.port != 0 {
        wan, wan_err := net.make_bound_udp_socket(endpoint.address, 0)
        if wan_err != nil { return error_exit("cannot bind relay socket", wan_err) }
        wan_fd = eco_socket_fd(uintptr(wan))
        if wan_fd < 0 { net.close(wan); return error_exit("cannot register relay socket") }
        if eco_fd_setup(wan_fd, 1) < 0 { return error_exit("cannot configure relay socket") }
        sockets[1], socket_count = wan, 2
    }
    mapping: Port_Map
    if env("ECO_PORTMAP") == "1" { relay.mapping = &mapping }
    defer portmap_close(&mapping)
    registration: Relay_Dial
    last_direct: time.Tick
    defer relay_clear(&registration)
    server := Server{udp = udp, own = own^, clients = clients, root = fd, access = access, policy = policy, root_path = root, jobs = jobs}
    server.policy_file = policy_path()
    server.listen = endpoint
    server.relay = relay.endpoint
    server.policy_required = env("ECO_POLICY") != ""
    if _, valid := server_policy(&server); !valid { return error_exit("invalid or missing policy") }
    if path := os.get_env("ECO_DESKTOP_SOCKET", context.temp_allocator); path != "" {
        if !valid_local_path(path) { return error_exit("invalid or non-private desktop IPC endpoint") }
        server.desktop_socket = strings.clone_to_cstring(path)
    }
    defer if server.desktop_socket != nil { delete(server.desktop_socket) }
    // Not freed: approval threads may still post answers into it until the process exits.
    server.pairing = new(Pairing)
    if server.pairing == nil { return error_exit("out of memory") }
    server.pairing.name_len = clean_label(transmute([]byte)machine_name(), server.pairing.name[:], "server")
    defer reset_pairing(server.pairing)
    control: Control
    defer stop_control(&control)
    if !start_control(&control, env("ECO_CONTROL_SOCKET")) { return error_exit("cannot open private control endpoint") }
    server.controlled = control.listener >= 0
    when ODIN_OS == .Linux {
        if !server.controlled && !start_pair_console(server.pairing) { return error_exit("cannot read pairing answers from the console") }
    }
    bulk: Bulk_Server
    if bulk_enabled() && !enable_bulk(endpoint, &bulk) { return error_exit("cannot listen for bulk TCP") }
    defer clear_bulk(&bulk)
    defer ecdh.private_key_clear(&server.own)
    defer for &link in server.links {
        if link == nil { continue }
        // Let warm clients reconnect immediately after a managed listener restart.
        if link.verified { _ = send_record(link, .Close, []byte{0}, link.remote) }
        close_link(&link)
    }

    children := eco_child_events()
    if children < 0 { return error_exit("cannot subscribe to child exit") }
    defer _ = eco_close(children)
    eco_listening(c.int(endpoint.port))
    if ODIN_OS == .Linux && eco_ring_setup() == 1 { eco_ring_ready() }
    defer eco_ring_close()
    buffer: [MAX_PACKET+1]byte
    scratch: [KCP_MTU]byte
    for eco_stopping() == 0 {
        _ , _ = runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
        if server.invite.code != {} && !invite_live(&server.invite) { server.invite = {} }
        if relay.endpoint.port != 0 {
            if registration.link.id == 0 ||
               time.tick_since(registration.link.born) >= 15*time.Second {
                if !relay_begin(&registration, &relay, sockets[1], own) {
                    return error_exit("cannot initialize relay registration")
                }
            }
            // After direct traffic some hosts stop receiving invitations until they
            // send to the relay again. Refresh within the four-second dial window.
            recent := last_direct != {} && time.tick_since(last_direct) < 4*time.Second
            slow := registration.link.verified && !recent
            relay_send(&registration, 5*time.Second if slow else time.Second)
            publish_invite(&registration, &server.invite)
        }
        for eco_read(children, raw_data(buffer[:]), c.int(len(buffer))) > 0 {}
        for sock in sockets[:socket_count] {
            for _ in 0..<64 {
                n, from, read_err := net.recv_udp(sock, buffer[:])
                if read_err != nil { break }
                if sock != udp && same_endpoint(from, relay.endpoint) &&
                   n >= HEADER_SIZE && buffer[4] >= 128 {
                    relay_input(&registration, buffer[:n], clients, &server.invite)
                    continue
                }
                if !TERMINAL_RELAY && same_endpoint(from, relay.endpoint) { continue }
                receive_server(&server, sock, buffer[:n], scratch[:], from)
            }
        }
        timeout: c.int = 1000
        if server.pairing.active {
            tick_pair(&server)
            timeout = 100
        }
        fds, events: [66]c.int
        fds[0], events[0] = udp_fd, POLL_READ
        fds[1], events[1] = children, POLL_READ
        count := 2
        if wan_fd >= 0 {
            fds[count], events[count] = wan_fd, POLL_READ
            count += 1
        }
        if server.controlled {
            poll_control(&server, &control, &fds[count], &events[count], &timeout)
            count += 1
        }
        poll_bulk(&bulk, &server, fds[:], events[:], &count, &timeout)
        for &link in server.links {
            if link == nil { continue }
            if relay.endpoint.port != 0 && link.verified &&
               !using_relay(link) &&
               (last_direct == {} || time.tick_diff(last_direct, link.seen) > 0) {
                last_direct = link.seen
            }
            timeout = min(timeout, 200)
            if (link.grant_expiry != 0 && unix_now() >= link.grant_expiry) || !binding_valid(&link.binding) {
                _ = send_record(link, .Close, []byte{0}, link.remote)
                link.closing = true
            }
            if link.closing ||
               (time.tick_since(link.born) >= SESSION_LIFETIME && !has_streams(link)) ||
               time.tick_since(link.seen) >= IDLE_LIFETIME ||
               (!link.verified && time.tick_since(link.born) >= 4*time.Second) {
                close_link(&link)
                continue
            }
            if drain_pacer(link) { timeout = min(timeout, 1) }
            for &stream in link.streams {
                if stream == nil { continue }
                progressed := process_stream(&server, &stream)
                timeout = min(timeout, 10)
                if progressed && stream != nil && ikcp_waitsnd(stream.kcp) < c.int(window_for(stream)) { timeout = 0 }
                if stream == nil || stream.application == nil || count+2 > len(fds) { continue }
                call := cast(^Server_Call)stream.application
                if call.desktop != nil && call.file >= 0 {
                    mask := desktop_poll_mask(call.desktop)
                    if mask != 0 {
                        fds[count], events[count] = call.file, mask
                        count += 1
                    }
                }
                if call.op == .Tcp || call.op == .Udp {
                    mask: c.int
                    if !call.output_end && ikcp_waitsnd(stream.kcp) < c.int(window_for(stream)) { mask |= POLL_READ }
                    if call.connecting || call.input_offset < call.input_used { mask |= POLL_WRITE }
                    fds[count], events[count] = call.file, mask
                    count += 1
                }
                if call.relay == .Open && call.file >= 0 {
                    mask: c.int
                    if ikcp_waitsnd(stream.kcp) < c.int(window_for(stream)) { mask |= POLL_READ }
                    if call.input_offset < call.input_used { mask |= POLL_WRITE }
                    fds[count], events[count] = call.file, mask
                    count += 1
                }
                if (call.op == .Run || call.op == .Tty) && ikcp_waitsnd(stream.kcp) < c.int(window_for(stream)) {
                    for file in call.output {
                        if file >= 0 {
                            fds[count], events[count] = file, POLL_READ
                            count += 1
                        }
                    }
                }
            }
        }
        // Flush reliable traffic before sending the next paced video burst.
        if video := server.desktop_stream; video != nil {
            desktop := cast(^Server_Call)video.application
            d := desktop.desktop
            if d.phase == .Send_Frame { pump_video_frame(video, d) }
            if d.phase == .Send_Frame { timeout = 0 }
            if d.phase == .Waiting {
                remaining := -time.tick_since(d.next_capture)
                timeout = min(timeout, c.int(max(0, (remaining+time.Millisecond-1)/time.Millisecond)))
            }
        }
        _ = eco_poll(raw_data(fds[:]), raw_data(events[:]), c.int(count), timeout)
    }
    return 0
}

// Keep at most one forwarded message pending at the OS pipe or PTY.
pump_input :: proc(call: ^Server_Call) -> bool {
    network := call.op == .Tcp || call.op == .Udp
    fd := call.file if network || call.relay == .Open else (call.output[0] if call.op == .Tty else call.input)
    if fd < 0 {
        call.input_offset = call.input_used
        return true
    }
    data := call.input_pending[call.input_offset:call.input_used]
    n := eco_write(fd, raw_data(data), c.int(len(data)))
    if n > 0 { call.input_offset += int(n) }
    if n == -2 { return false }
    if n <= 0 {
        if network { call.input_end = true }
        else if call.op != .Tty { close_fd(&call.input) }
        call.input_offset = call.input_used
    }
    return call.input_offset == call.input_used
}
