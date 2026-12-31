package eco

import "core:c"
import "core:encoding/hex"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:strconv"
import "core:time"
import "deps:blake3"

when ODIN_OS == .Windows {
    foreign import platform "../.eco-deps/eco_platform.lib"
} else {
    foreign import platform "../.eco-deps/libeco_platform.a"
}

@(default_calling_convention="c")
foreign platform {
    eco_start_worker :: proc(args: [^]cstring, scope: c.int) -> c.int ---
    eco_install_file :: proc(part, final: cstring) -> c.int ---
    eco_sync_dir :: proc(path: cstring) -> c.int ---
}

JOB_ID :: 16
JOB_HEADER :: JOB_ID
JOB_DETAILS :: "--status"
LOCK_BUSY :: -2 // eco_lock_local distinguishes contention from failure to inspect the lock
JOB_OUTPUT_MAX :: 64*1024*1024
JOB_SEND_MAX :: 1119 // what a job that an earlier Eco started still takes

scope_key :: proc(path: string) -> [32]byte {
    return blake3.hash(transmute([]byte)path)
}

ensure_job_namespace :: proc(server: ^Server, link: ^Link) -> string {
    name := hex.encode(link.client_key[:])
    defer delete(name)
    directory: string
    if link.confined {
        scope := hex.encode(link.scope_key[:])
        directory = fmt.aprintf("%s/%s-%s", server.jobs, string(name), string(scope))
        delete(scope)
    } else {
        directory = fmt.aprintf("%s/%s", server.jobs, string(name))
    }
    // Created private rather than inheriting: on Windows a plain mkdir under a directory without
    // inheritable entries gets the token's default DACL, which the privacy check rejects.
    cdir := strings.clone_to_cstring(directory)
    defer delete(cdir)
    if eco_ensure_private_dir(cdir) != 1 {
        delete(directory)
        return ""
    }
    return directory
}

job_file :: proc(path, part: string) -> string {
    return fmt.aprintf("%s/%s", path, part)
}

execution_rights :: proc(link: ^Link) -> u8 {
    // Version 1 signed execution grants include build output in the granted directory.
    return link.rights if link.binding.length != 0 else CAP_WRITE | link.rights & CAP_NET
}

launch_worker :: proc(path, root: string, link: ^Link) -> bool {
    executable, err := os.get_executable_path(context.allocator)
    if err != nil { return false }
    defer delete(executable)
    expiry := fmt.aprintf("%d", link.grant_expiry)
    defer delete(expiry)
    mode := "scope" if link.confined else "path"
    b := &link.binding
    rights := fmt.tprintf("%d", execution_rights(link))
    arguments := []string{executable, "job-worker", path, mode, root, expiry, rights, b.policy,
                          b.clients, hex_key(b.key), binding_name(b), hex_key(b.fingerprint)}
    args: [13]cstring
    defer for arg in args { if arg != nil { delete(arg) } }
    for arg, i in arguments { args[i] = strings.clone_to_cstring(arg) }
    return eco_start_worker(raw_data(args[:]), link.scope if link.confined else -1) == 0
}

job_spec :: proc(path: string, spec: []byte) -> bool {
    cfg := job_file(path, "request")
    defer delete(cfg)
    if !os.exists(cfg) {
        tag: [8]byte
        random_bytes(tag[:])
        id := hex.encode(tag[:])
        defer delete(id)
        part := fmt.aprintf("%s/%s.part", path, string(id))
        defer delete(part)
        file, open_err := os.open(part, {.Write, .Create, .Excl}, {.Read_User, .Write_User})
        if open_err != nil { return false }
        defer _ = os.remove(part)
        n, write_err := os.write(file, spec)
        sync_err := os.sync(file)
        close_err := os.close(file)
        if n != len(spec) || write_err != nil || sync_err != nil || close_err != nil { return false }
        part_c := strings.clone_to_cstring(part)
        cfg_c := strings.clone_to_cstring(cfg)
        dir_c := strings.clone_to_cstring(path)
        defer delete(part_c)
        defer delete(cfg_c)
        defer delete(dir_c)
        result := eco_install_file(part_c, cfg_c)
        if result < 0 { return false }
        if result == 0 { return eco_sync_dir(dir_c) == 0 }
    }
    existing, err := os.open(cfg)
    if err != nil { return false }
    defer _ = os.close(existing)
    data := make([]byte, len(spec)+1)
    defer delete(data)
    n, read_err := os.read_at_least(existing, data, len(data))
    return (read_err == nil || read_err == .EOF || read_err == .Unexpected_EOF) &&
           n == len(spec) && string(data[:n]) == string(spec)
}

job_exists :: proc(path, part: string) -> bool {
    file := job_file(path, part)
    defer delete(file)
    return os.exists(file)
}

open_job :: proc(server: ^Server, stream: ^Stream, call: ^Server_Call, body: []byte) {
    namespace := ensure_job_namespace(server, stream.link)
    if namespace == "" { fail_call(stream, call, "cannot access the configured background job storage"); return }
    defer delete(namespace)

    if call.op == .Jobs {
        if len(body) != 0 && string(body) != JOB_DETAILS {
            fail_call(stream, call, "invalid jobs option")
            return
        }
        if len(body) != 0 { call.job_path = strings.clone(namespace) }
        name := strings.clone_to_cstring(namespace)
        defer delete(name)
        fd := eco_root(name)
        if fd >= 0 {
            call.directory = eco_directory(fd)
            if call.directory == nil { _ = eco_close(fd) }
        }
        if call.directory == nil { fail_call(stream, call, "cannot list jobs") }
        return
    }
    if len(body) < JOB_HEADER {
        fail_call(stream, call, "invalid job id")
        return
    }

    encoded := hex.encode(body[:JOB_ID])
    defer delete(encoded)
    call.job_path = job_file(namespace, string(encoded))
    body := body[JOB_HEADER:]

    #partial switch call.op {
    case .Start:
        if len(body) < 13 || body[4] & RUN_STDIN != 0 {
            fail_call(stream, call, "background jobs require a command without stdin")
            return
        }
        if _, _, sized := valid_terminal_size(body[5:9]); body[4] & RUN_TTY != 0 && !sized {
            fail_call(stream, call, "invalid job terminal size")
            return
        }
        _ = os.mkdir(call.job_path, {.Read_User, .Write_User, .Execute_User})
        if !job_spec(call.job_path, body) {
            fail_call(stream, call, "cannot save job or id already has different arguments")
            return
        }
        if !job_exists(call.job_path, "claimed") && !job_exists(call.job_path, "status") &&
           !launch_worker(call.job_path, server.root_path, stream.link) {
            fail_call(stream, call, "cannot start job worker; retry with the same id")
            return
        }
        reply(stream, .Entry, encoded)
        finish_call(stream, call, 0)
    case .Attach:
        // Four more bytes ask for an interactive attach of this terminal size when the job has one.
        if (len(body) != 16 && len(body) != 20) || !job_exists(call.job_path, "request") {
            fail_call(stream, call, "job does not exist")
            return
        }
        call.size, call.stamp = get_u64(body[:8]), get_u64(body[8:])
        if call.size > JOB_OUTPUT_MAX || call.stamp > JOB_OUTPUT_MAX {
            fail_call(stream, call, "job offset out of range")
            return
        }
        if len(body) == 20 && job_is_terminal(call.job_path) {
            if _, _, sized := valid_terminal_size(body[16:]); !sized {
                fail_call(stream, call, "invalid terminal size")
                return
            }
            copy(call.terminal[:], body[16:])
            call.relay = .Waiting
        }
    case .Snapshot, .Job_Send, .Job_Wait:
        if (call.op == .Job_Send) != (len(body) > 0) || !job_exists(call.job_path, "request") {
            fail_call(stream, call, "job does not exist")
            return
        }
        if call.op == .Job_Wait { return }
        if !job_is_terminal(call.job_path) {
            fail_call(stream, call, "job has no terminal; start it with --tty")
            return
        }
        if call.op == .Job_Send {
            // Keep the request here until the worker connects. No response can arrive yet.
            call.relay_in[0] = byte(call.op)
            call.relay_used = 1 + copy(call.relay_in[1:], body)
        }
        call.relay = .Waiting
    case .Kill:
        if len(body) != 0 || !job_exists(call.job_path, "request") {
            fail_call(stream, call, "job does not exist")
            return
        }
        path := job_file(call.job_path, "cancel")
        defer delete(path)
        err := os.write_entire_file(path, "", {.Read_User, .Write_User})
        if err != nil { fail_call(stream, call, "cannot request job cancellation"); return }
        finish_call(stream, call, 0)
    case:
        fail_call(stream, call, "invalid job request")
    }
}

pump_job_list :: proc(stream: ^Stream, call: ^Server_Call, buffer: []byte) -> bool {
    n := eco_dir_next(call.directory, raw_data(buffer), c.int(len(buffer)))
    if n == 0 { finish_call(stream, call, 0); return false }
    if n < 0 { fail_call(stream, call, "cannot read job directory"); return false }
    id: [JOB_ID]byte
    if !decode_key(string(buffer[:n]), id[:]) { return true }
    if call.job_path == "" {
        reply(stream, .Entry, buffer[:n])
    } else {
        path := job_file(call.job_path, string(buffer[:n]))
        defer delete(path)
        if !job_exists(path, "request") { return true }
        line := fmt.tprintf("%s\t%s", string(buffer[:n]), job_state(path))
        reply(stream, .Entry, transmute([]byte)line)
    }
    return true
}

job_status :: proc(path: string) -> (u32, bool) {
    status := job_file(path, "status")
    defer delete(status)
    file, err := os.open(status)
    if err != nil { return 0, false }
    defer _ = os.close(file)
    value: [4]byte
    n, result := os.read_full(file, value[:])
    return get_u32(value[:]), n == len(value) && result == nil
}

// Never contend with a worker that has yet to claim its request. A worker
// publishes status before unlocking, so check again after acquiring the lock.
job_state :: proc(path: string) -> string {
    if code, ok := job_status(path); ok { return fmt.tprintf("completed\t%d", code) }
    if !job_exists(path, "claimed") { return "pending" }
    lock := worker_lock(path)
    if lock == LOCK_BUSY { return "running" }
    close_fd(&lock)
    if code, ok := job_status(path); ok { return fmt.tprintf("completed\t%d", code) }
    return "unknown"
}

check_job_worker :: proc(stream: ^Stream, call: ^Server_Call) {
    switch job_state(call.job_path) {
    case "pending": fail_call(stream, call, "job worker has not claimed the request; retry start with the same id")
    case "unknown": fail_call(stream, call, "job has no confirmed worker or exit status; result is unknown")
    }
}

pump_job :: proc(stream: ^Stream, call: ^Server_Call, buffer: []byte) -> bool {
    // Read status before touching output so a published exit implies both files are complete.
    code, finished := job_status(call.job_path)
    progress := false
    for name, i in JOB_CHANNELS {
        if call.op == .Job_Wait { break }
        if call.job_output[i] == nil {
            path := job_file(call.job_path, name)
            call.job_output[i], _ = os.open(path)
            delete(path)
            if call.job_output[i] == nil { continue }
        }
        offset := &call.size if i == 0 else &call.stamp
        n, err := os.read_at(call.job_output[i], buffer, i64(offset^))
        if err != nil && err != .EOF {
            fail_call(stream, call, "cannot read job output")
            return false
        }
        if n > 0 {
            offset^ += u64(n)
            reply(stream, .Stdout if i == 0 else .Stderr, buffer[:n])
            progress = true
        }
    }
    if finished && !progress { finish_call(stream, call, code) }
    if !finished && !progress && time.tick_since(stream.began) >= 2*time.Second &&
       (call.poll_at == {} || time.tick_since(call.poll_at) >= time.Second) {
        call.poll_at = time.tick_now()
        check_job_worker(stream, call)
    }
    return progress
}

JOB_CHANNELS :: [2]string{"stdout", "stderr"}

persist_job_status :: proc(path: string, code: u32) -> bool {
    part := job_file(path, "status.part")
    final := job_file(path, "status")
    defer delete(part)
    defer delete(final)
    bytes: [4]byte
    put_u32(bytes[:], code)
    file, err := os.open(part, {.Write, .Create, .Excl}, {.Read_User, .Write_User})
    if err != nil { return false }
    n, write_err := os.write(file, bytes[:])
    sync_err := os.sync(file)
    close_err := os.close(file)
    return n == len(bytes) && write_err == nil && sync_err == nil && close_err == nil &&
           os.rename(part, final) == nil
}

worker_lock :: proc(path: string) -> c.int {
    lock := job_file(path, "worker.lock")
    defer delete(lock)
    name := strings.clone_to_cstring(lock)
    defer delete(name)
    return eco_lock_local(name)
}

job_worker :: proc(args: []string) -> int {
    if len(args) != 11 || (args[2] != "path" && args[2] != "scope") { return 125 }
    path, root, expiry_text, confined := args[1], args[3], args[4], args[2] == "scope"
    binding := Binding{policy = args[6], clients = args[7]}
    rights, parsed := strconv.parse_u64(args[5], 10)
    if !parsed || rights > u64(SHARE_ALL|CAP_NET) || !decode_key(args[8], binding.key[:]) ||
       !decode_key(args[10], binding.fingerprint[:]) || len(args[9]) > NAME_MAX { return 125 }
    binding.length = copy(binding.name[:], args[9])
    expiry, valid := strconv.parse_u64(expiry_text, 10)
    if !valid { return 125 }
    lock := worker_lock(path)
    if lock < 0 { return 125 }
    defer _ = eco_close(lock)
    children := eco_child_events()
    if children < 0 { return 125 }
    defer _ = eco_close(children)
    marker := job_file(path, "claimed")
    defer delete(marker)
    claim, err := os.open(marker, {.Write, .Create, .Excl}, {.Read_User, .Write_User})
    if err != nil { return 0 }
    synced := os.sync(claim) == nil
    closed := os.close(claim) == nil
    code: u32 = 125
    defer _ = persist_job_status(path, code)
    dir := strings.clone_to_cstring(path, context.temp_allocator)
    if !synced || !closed || eco_sync_dir(dir) != 0 { return 125 }

    root_name := strings.clone_to_cstring(root)
    defer delete(root_name)
    fd := c.int(-1)
    if confined {
        when ODIN_OS == .Windows { fd = eco_worker_scope() }
        else { fd = 3 }
    } else { fd = eco_root(root_name) }
    if fd < 0 || (confined && (eco_scope_supported() != 1 || eco_fd_setup(fd, 0) < 0)) { return 125 }
    defer _ = eco_close(fd)
    request := job_file(path, "request")
    defer delete(request)
    file, spec_err := os.open(request)
    if spec_err != nil { return 125 }
    spec := make([]byte, COMMAND_SPEC_MAX+1)
    defer delete(spec)
    n, read_err := os.read_at_least(file, spec, len(spec))
    _ = os.close(file)
    if n < 13 || n >= len(spec) || (read_err != nil && read_err != .Unexpected_EOF && read_err != .EOF) {
        return 125
    }

    call := Server_Call{file = -1, parent = -1, pid = -1, input = -1, output = {-1, -1}, op = .Run}
    defer {
        if call.pid > 0 { eco_child_kill(call.pid) }
        for &output in call.output { close_fd(&output) }
    }
    outputs: [2]^os.File
    defer for output in outputs { if output != nil { _ = os.sync(output); _ = os.close(output) } }
    for part, i in JOB_CHANNELS {
        name := job_file(path, part)
        output, open_err := os.open(name, {.Write, .Create, .Excl}, {.Read_User, .Write_User})
        delete(name)
        if open_err != nil { return 125 }
        outputs[i] = output
    }
    if job_exists(path, "cancel") { code = 130; return int(code) }
    if expiry != 0 && u64(time.to_unix_seconds(time.now())) >= expiry { code = 124; return int(code) }
    terminal: ^Job_Terminal
    defer if terminal != nil {
        if terminal.vt.cells != nil { _ = persist_screen(path, &terminal.vt, code) }
        farewell_clients(terminal, code)
        close_fd(&terminal.listener)
        job_control_remove(path)
        vt_destroy(&terminal.vt)
        free(terminal)
    }
    if spec[4] & RUN_TTY != 0 {
        terminal = new(Job_Terminal)
        if terminal == nil { return 125 }
        terminal.master, terminal.listener = -1, -1
        rows, cols, sized := valid_terminal_size(spec[5:9])
        if !sized || !vt_init(&terminal.vt, int(rows), int(cols)) {
            _, _ = os.write_string(outputs[1], "eco: invalid job terminal size\n")
            return 125
        }
        terminal.listener = job_control_listen(path)
        if terminal.listener < 0 {
            _, _ = os.write_string(outputs[1], "eco: cannot open the job control endpoint\n")
            return 125
        }
    }
    if !binding_valid(&binding) { return 125 }
    if explanation := start_process(fd, &call, spec[:n], confined, true, u8(rights)); explanation != "" {
        _, _ = os.write_strings(outputs[1], explanation, "\n")
        return 125
    }
    if terminal != nil {
        code = run_job_terminal(path, &call, terminal, outputs, children, expiry, &binding)
        return int(code)
    }

    bytes: [16*1024]byte
    counts: [2]int
    for {
        if eco_stopping() != 0 || job_exists(path, "cancel") { code = 130; return int(code) }
        if !binding_valid(&binding) || time.tick_since(call.deadline) >= 0 ||
           (expiry != 0 && u64(time.to_unix_seconds(time.now())) >= expiry) {
            code = 124
            return int(code)
        }
        fds := [3]c.int{call.output[0], call.output[1], children}
        events := [3]c.int{POLL_READ, POLL_READ, POLL_READ}
        _ = eco_poll(raw_data(fds[:]), raw_data(events[:]), 3, 100)
        if events[2] & POLL_READ != 0 {
            for eco_read(children, raw_data(bytes[:]), c.int(len(bytes))) > 0 {}
        }
        for &source, i in call.output {
            if source < 0 { continue }
            data_len := eco_read(source, raw_data(bytes[:]), c.int(len(bytes)))
            if data_len == 0 { close_fd(&source); continue }
            if data_len == -2 { continue }
            if data_len < 0 || counts[i]+int(data_len) > JOB_OUTPUT_MAX {
                _, _ = os.write_string(outputs[1], "eco: job output limit or read error\n")
                return 125
            }
            written, err := os.write(outputs[i], bytes[:data_len])
            if err != nil || written != int(data_len) { return 125 }
            counts[i] += int(data_len)
        }
        if call.pid > 0 {
            result := eco_child_poll(call.pid, c.int(call.confined), &call.exit_code)
            if result < 0 { call.pid = -1; return 125 }
            if result > 0 { call.pid = -1 }
        }
        if call.pid < 0 && call.output == {-1, -1} {
            code = call.exit_code
            return int(code)
        }
    }
}
