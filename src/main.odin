package eco

import "core:c"
import "core:crypto"
import "core:crypto/ecdh"
import "core:crypto/ed25519"
import "core:encoding/hex"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"
import "deps:blake3"
import dw "desktop_wire"

USAGE :: `usage: eco [--host NAME] [--share NAME | --pc] COMMAND
  autostart enable|disable|status    manage eco-tray at login
  host add NAME ADDR [KEY [SHARE]] | host remove NAME | host list
  host scope NAME [SHARE]            set or clear the share for this alias
  use [--default] HOST[/SHARE] | use [--default] --clear | status | whoami
  share add NAME PATH | share remove NAME | share list
  share preset NAME RIGHTS TTL_SECONDS
  access set CLIENT_PUB trusted|guest | access grant CLIENT_PUB SHARE RIGHTS [TTL_SECONDS]
  access revoke CLIENT_PUB SHARE | access list [CLIENT_PUB]
  control status | sessions | pending | reload | approve CODE trusted|guest | deny CODE
  shares                             list authorized share names, rights and seconds left
  request NAME|--pc|--view           request a folder, Full PC or View only
  access view CLIENT_PUB revoke
  control allow-share TICKET [once|always] | reject-share TICKET | end-once CLIENT_PUB
  keygen KEY                         create a 0600 X25519 key and print its public key
  serve UDP KEY CLIENTS ROOT [read|write|run|tunnel] [ISSUER_PUBLIC_KEY]
                                     CLIENTS is the trust store of client keys; approved pairings add to it
  pair UDP [NAME [--both PORT]]      pair a client or two devices with a return port
  trust add STORE PUBLIC_KEY [LABEL [TTL_SECONDS]] | revoke STORE PUBLIC_KEY | list STORE
  issuer-keygen KEY
  grant ISSUER_KEY SERVER_KEY CLIENT_KEY RWXT TTL_SECONDS PATH
  client SOCKET UDP KEY PEER         keep a client daemon in the foreground
  ping                               request via the local daemon
  ping-early UDP KEY PEER             send a cold 0-RTT ping in Noise IK's first message
  stat|list|hash|watch PATH            native operations inside the server root
  read PATH                          write remote bytes to stdout
  get REMOTE LOCAL
  write REMOTE                       read bytes from stdin
  put LOCAL REMOTE
  run [--stdin|--no-stdin] [--sh] [--cwd DIR] [--timeout-ms N] -- PROGRAM [ARG...]
                                     --sh runs PROGRAM as a script of the server's POSIX
                                     shell with ARGs as $1...: /bin/sh, or Git Bash on Windows
  start [--id HEX] [--tty [--rows R] [--cols C]] [--sh] [--cwd DIR] [--timeout-ms N] -- PROGRAM [ARG...]
                                     --tty runs PROGRAM on a pseudo-terminal kept by the job
  attach ID [STDOUT_OFFSET STDERR_OFFSET] | jobs | kill ID
                                     attach from a terminal to a --tty job is interactive;
                                     Ctrl-] detaches and leaves the job running
  snapshot ID                        print the screen of a --tty job as plain text
  desktop info [--max-dim N]         print monitors, pointer and layout as JSON
  desktop capture [--monitor ID] [--max-dim N] [--format jpeg|png] [--quality Q] [--no-cursor] [--meta]
  desktop stream [FPS] [--monitor ID] [--max-dim N] [--quality Q] [--no-cursor]
  desktop stream|view|control [--fps 1..60] [--codec h264|hevc|mjpeg] [--bitrate KBPS] [--monitor ID] [--max-dim N]
                                     view is passive; control and clipboard require Full PC
  desktop move X Y | click X Y [left|right|middle] [--count 1|2|3|--double|--triple]
          mouse-down|mouse-up [X Y] [BUTTON] | drag X1 Y1 X2 Y2 [BUTTON] | scroll [X Y] DX DY
                                     pointer commands take [--monitor ID] [--max-dim N]
                                     [--layout SERIAL]; click, drag and scroll take [--mods MODS]
  desktop type TEXT | key SPEC... | clipboard get | clipboard set [TEXT]
                                     X Y are pixels of the capture image of the same --monitor
                                     and --max-dim; SPEC is MOD+MOD+KEY such as Ctrl+Shift+t
  forward|forward-udp LISTEN TARGET
  tty [--sh] [--cwd DIR] [--timeout-ms N] -- PROGRAM [ARG...]

Client environment: ECO_SOCKET, ECO_ADDR, ECO_KEY, ECO_HOME and, unless pair
stored the server for ECO_ADDR in the ECO_HOME/servers trust store, ECO_PEER.
Paths sent to the server are relative to ROOT. Peer keys are 64 hex characters.
`

error_exit :: proc(message: string, detail: any = nil) -> int {
    if detail == nil {
        fmt.eprintln("eco:", message)
    } else {
        fmt.eprintln("eco:", message, detail)
    }
    return 125
}

process_exit :: proc(code: u32) -> int {
    if code > 255 {
        fmt.eprintfln("eco: remote process exited with status 0x%08X", code)
        when ODIN_OS != .Windows { return 125 }
    }
    return int(code)
}

keygen :: proc(path: string) -> int {
    key: ecdh.Private_Key
    defer ecdh.private_key_clear(&key)
    if !ecdh.private_key_generate(&key, .X25519) { return error_exit("cannot generate key") }
    bytes: [32]byte
    defer crypto.zero_explicit(&bytes, len(bytes))
    ecdh.private_key_bytes(&key, bytes[:])
    if !create_seed(path, bytes[:]) { return error_exit("cannot create key") }
    ecdh.private_key_public_bytes(&key, bytes[:])
    fmt.println(string(hex.encode(bytes[:], context.temp_allocator)))
    return 0
}

load_private :: proc(path: string, key: ^ecdh.Private_Key) -> bool {
    bytes: [32]byte
    defer crypto.zero_explicit(&bytes, len(bytes))
    return read_private_seed(path, bytes[:]) && ecdh.private_key_set_bytes(key, .X25519, bytes[:])
}

load_keys :: proc(path, peer_text: string, key: ^ecdh.Private_Key, peer: ^ecdh.Public_Key) -> bool {
    bytes: [32]byte
    return load_private(path, key) && decode_key(peer_text, bytes[:]) &&
           ecdh.public_key_set_bytes(peer, .X25519, bytes[:])
}

dispatch_platform :: proc(args: []string) -> int {
    role := args[0]
    count := 4 if role == "ping-early" else 5
    if len(args) < count || len(args) > count+2 || (role != "serve" && len(args) != count) {
        return error_exit(USAGE)
    }
    shift := 1 if role == "client" else 0
    endpoint, ok := net.parse_endpoint(args[1+shift])
    if !ok || endpoint.port <= 0 || endpoint.port > 65535 { return error_exit("expected a numeric IP:port") }
    own: ecdh.Private_Key
    defer ecdh.private_key_clear(&own)
    peer: ecdh.Public_Key
    if role == "serve" {
        if !load_private(args[2], &own) { return error_exit("invalid identity. It must be a private regular file") }
    } else if !load_keys(args[2+shift], args[3+shift], &own, &peer) {
        return error_exit("invalid identity or peer. Identity must be a private regular file")
    }
    token: []byte
    if role != "serve" {
        valid: bool
        token, valid = client_grant()
        if !valid { return error_exit("invalid capability or share") }
    }
    switch role {
    case "serve":
        access := Access.Read
        if len(args) >= count+1 {
            switch args[5] {
            case "read": access = .Read
            case "write": access = .Write
            case "run": access = .Run
            case "tunnel": access = .Tunnel
            case: return error_exit("expected read, write, tunnel, or run")
            }
        }
        policy: Policy
        if len(args) == count+2 {
            issuer: [32]byte
            if !decode_key(args[6], issuer[:]) || !ed25519.public_key_set_bytes(&policy.issuer, issuer[:]) {
                return error_exit("invalid issuer public key")
            }
            policy.required = true
            ecdh.private_key_public_bytes(&own, policy.server_key[:])
        }
        jobs, jobs_set := os.lookup_env("ECO_JOBS", context.temp_allocator)
        if !jobs_set && access == .Run {
            if home := eco_home(); home != "" && os.is_absolute_path(home) {
                candidate := fmt.tprintf("%s/jobs", home)
                cname := strings.clone_to_cstring(candidate, context.temp_allocator)
                if eco_ensure_private_dir(cname) == 1 { jobs = candidate }
            }
        } else if jobs != "" {
            name := strings.clone_to_cstring(jobs, context.temp_allocator)
            if !(os.is_absolute_path(jobs)) || eco_check_private_dir(name) != 1 {
                return error_exit("ECO_JOBS must be an absolute, private directory owned by you")
            }
        }
        return serve(endpoint, &own, args[3], args[4], access, policy, jobs)
    case "client":
        return client_daemon(args[1], endpoint, &own, &peer, token)
    case "ping-early":
        udp, err := net.make_unbound_udp_socket(family(endpoint))
        if err != nil { return error_exit("cannot open UDP", err) }
        udp_fd := eco_socket_fd(uintptr(udp))
        if udp_fd < 0 { net.close(udp); return error_exit("cannot register UDP socket") }
        defer _ = eco_close(udp_fd)
        if eco_fd_setup(udp_fd, 1) < 0 { return error_exit("cannot configure UDP socket") }
        link := new(Link)
        defer free_link(&link)
        start := time.tick_now()
        if !connect_link(udp, endpoint, &own, &peer, token, true, link, udp_fd) {
            return error_exit("cannot establish Noise session")
        }
        fmt.printfln("pong %v", time.tick_since(start))
        return 0
    }
    return 125
}

dial_local :: proc() -> c.int {
    sock_buffer: [1024]byte
    path := os.get_env(sock_buffer[:], "ECO_SOCKET")
    when ODIN_OS == .Windows {
        if path == "" { path = default_pipe_name() }
    }
    if path == "" {
        home := eco_home()
        if home == "" { return -1 }
        path = fmt.tprintf("%s/socket", home)
    }
    if !valid_local_path(path) { return -1 }
    name := strings.clone_to_cstring(path, context.temp_allocator)
    fd := eco_connect_local(name)
    if fd >= 0 { return fd }

    address := os.get_env("ECO_ADDR", context.temp_allocator)
    key := os.get_env("ECO_KEY", context.temp_allocator)
    peer := client_peer(address)
    if address == "" || key == "" || peer == "" { return -1 }
    executable, err := os.get_executable_path(context.temp_allocator)
    if err != nil { return -1 }
    args: [7]cstring
    arguments := []string{executable, "client", path, address, key, peer}
    for arg, i in arguments {
        args[i] = strings.clone_to_cstring(arg, context.temp_allocator)
    }
    pid := eco_start_daemon(raw_data(args[:]))
    if pid < 0 { return -1 }
    deadline := time.tick_now()
    for time.tick_since(deadline) < 2*time.Second {
        fd = eco_connect_local(name)
        if fd >= 0 { return fd }
        time.sleep(5*time.Millisecond)
    }
    status: u32
    _ = eco_child_poll(pid, &status)
    return -1
}

run_payload :: proc(args: []string, buf: []byte, tty, default_stdin: bool, rows, cols: u16,
                    default_timeout := 60*60*1000) -> (result: []byte, error: string) {
    timeout := default_timeout
    cwd := "."
    with_input := tty || default_stdin
    shell := false
    i := 0
    for i < len(args) && args[i] != "--" {
        if args[i] == "--sh" {
            shell = true
            i += 1
            continue
        }
        if args[i] == "--stdin" && !tty {
            with_input = true
            i += 1
            continue
        }
        if args[i] == "--no-stdin" && !tty {
            with_input = false
            i += 1
            continue
        }
        if i+1 >= len(args) { return nil, USAGE }
        switch args[i] {
        case "--cwd":
            cwd = args[i+1]
        case "--timeout-ms":
            value, valid := strconv.parse_int(args[i+1], 10)
            if !valid || value <= 0 || value > 24*60*60*1000 { return nil, USAGE }
            timeout = value
        case:
            return nil, USAGE
        }
        i += 2
    }
    if i+1 >= len(args) || cwd == "" || args[i+1] == "" { return nil, USAGE }
    if len(args)-i-1 > 64 { return nil, "a command accepts at most 64 arguments including the executable" }
    put_u32(buf, u32(timeout))
    buf[4] = (RUN_STDIN if with_input else 0) | (RUN_SHELL if shell else 0)
    encode_size(buf[5:9], rows, cols)
    n := 9
    if len(cwd)+1 > len(buf)-n { return nil, COMMAND_SIZE_ERROR }
    copy(buf[n:], cwd)
    n += len(cwd)+1
    for arg in args[i+1:] {
        if len(arg)+1 > len(buf)-n { return nil, COMMAND_SIZE_ERROR }
        copy(buf[n:], arg)
        n += len(arg)+1
    }
    return buf[:n], ""
}

send_command :: proc(fd: c.int, op: Op, payload: []byte) -> string {
    if len(payload) < MESSAGE_MAX {
        return "" if send_local(fd, op, payload) else "cannot send command arguments"
    }
    header: [5]byte
    header[0] = byte(op)
    put_u32(header[1:], u32(len(payload)))
    if !send_local(fd, .Command_Spec, header[:]) { return "cannot send command header" }
    response_buffer: [MESSAGE_MAX]byte
    response := read_local(fd, response_buffer[:])
    if response == nil { return "connection lost while opening command" }
    if Op(response[0]) == .Failure { return strings.clone(string(response[1:]), context.temp_allocator) }
    if len(response) != 1 || Op(response[0]) != .Ready { return "invalid command response" }
    for offset := 0; offset < len(payload); offset += MESSAGE_MAX-1 {
        if !send_local(fd, .Arguments, payload[offset:min(offset+MESSAGE_MAX-1, len(payload))]) {
            return "cannot send command arguments"
        }
    }
    return ""
}

// The text of `desktop clipboard set` without TEXT, appended to its request prefix.
read_clipboard_input :: proc(prefix: []byte) -> ([]byte, string) {
    out := make([dynamic]byte, 0, len(prefix)+4096)
    append(&out, ..prefix)
    buffer: [4096]byte
    for {
        n, err := os.read(os.stdin, buffer[:])
        if err != nil && err != .EOF { delete(out); return nil, "cannot read the clipboard text from stdin" }
        if n == 0 { break }
        if len(out)-len(prefix)+n > dw.DESKTOP_CLIPBOARD_SET_MAX {
            delete(out)
            return nil, "desktop clipboard text exceeds 131072 bytes"
        }
        append(&out, ..buffer[:n])
    }
    if !dw.valid_clipboard_text(out[len(prefix):]) {
        delete(out)
        return nil, "desktop clipboard text must be UTF-8 without NUL"
    }
    delete(prefix)
    return out[:], ""
}

perform_upload :: proc(fd: c.int, input: ^os.File) -> bool {
    hasher: blake3.Hasher
    blake3.init(&hasher)
    buffer: [MESSAGE_MAX-1]byte
    for {
        n, err := os.read(input, buffer[:])
        if err != nil && err != .EOF { return false }
        if n == 0 { break }
        blake3.update(&hasher, buffer[:n])
        if !send_local(fd, .Upload, buffer[:n]) { return false }
    }
    digest := blake3.final(&hasher)
    return send_local(fd, .Commit, digest[:])
}

print_info :: proc(data: []byte) -> bool {
    if len(data) != 17 { return false }
    kind := "other"
    switch data[0] {
    case 0: kind = "missing"
    case 1: kind = "file"
    case 2: kind = "directory"
    }
    fmt.printfln("%s\t%d\t%d", kind, get_u64(data[1:]), get_u64(data[9:]))
    return true
}

print_screen_info :: proc(data: []byte) -> bool {
    if len(data) != VT_INFO_SIZE { return false }
    flags := data[8]
    fmt.printf("rows=%d cols=%d cursor=%d,%d cursor_visible=%s screen=%s",
               get_u16(data), get_u16(data[2:]), get_u16(data[4:]), get_u16(data[6:]),
               "yes" if flags & VT_INFO_VISIBLE != 0 else "no",
               "alternate" if flags & VT_INFO_ALTERNATE != 0 else "main")
    if flags & VT_INFO_EXITED != 0 {
        fmt.printfln(" state=exited code=%d", get_u32(data[9:]))
    } else {
        fmt.println(" state=running")
    }
    return true
}

command_cli :: proc(args: []string) -> int {
    command := args[0]
    op: Op
    path, local: string
    payload: []byte
    command_data: []byte
    defer if command_data != nil { delete(command_data) }
    term_rows, term_cols: u16
    interactive := false
    screen_seen := false
    desktop: dw.Request
    job_data: [MESSAGE_MAX-1]byte
    switch command {
    case "desktop":
        error: string
        desktop, error = dw.parse_cli(args[1:])
        if error != "" { return error_exit(error) }
        command_data = desktop.payload
        if desktop.stdin {
            text, read_error := read_clipboard_input(command_data)
            if read_error != "" { return error_exit(read_error) }
            command_data = text
        }
        op, payload = Op(desktop.call), command_data
    case "request":
        if len(args) != 2 || !valid_request(args[1]) { return error_exit("expected a folder, --pc or --view") }
        op, payload = .Request_Share, transmute([]byte)args[1]
    case "shares":
        if len(args) != 1 { return error_exit(USAGE) }
        op = .Shares
    case "ping":
        if len(args) != 1 { return error_exit(USAGE) }
        op = .Ping
    case "start":
        rest := args[1:]
        identified, tty := false, false
        rows, cols := -1, -1
        for len(rest) > 0 && (rest[0] == "--tty" || (len(rest) >= 2 &&
            (rest[0] == "--id" || rest[0] == "--rows" || rest[0] == "--cols"))) {
            switch rest[0] {
            case "--tty":
                tty = true
                rest = rest[1:]
                continue
            case "--id":
                if !decode_key(rest[1], job_data[:JOB_ID]) { return error_exit("expected a 32-character job id") }
                identified = true
            case:
                value, valid := strconv.parse_int(rest[1], 10)
                limit := VT_MAX_ROWS if rest[0] == "--rows" else VT_MAX_COLS
                if !valid || value <= 0 || value > limit {
                    return error_exit(fmt.tprintf("%s must be between 1 and %d", rest[0], limit))
                }
                if rest[0] == "--rows" { rows = value } else { cols = value }
            }
            rest = rest[2:]
        }
        if !identified { random_bytes(job_data[:JOB_ID]) }
        if !tty && (rows > 0 || cols > 0) { return error_exit("--rows and --cols require --tty") }
        if tty && (rows < 0 || cols < 0) {
            local_rows, local_cols: u16 = 24, 80
            _ = eco_terminal_size(0, &local_rows, &local_cols)
            if rows < 0 { rows = min(int(local_rows), VT_MAX_ROWS) }
            if cols < 0 { cols = min(int(local_cols), VT_MAX_COLS) }
        }
        command_data = make([]byte, COMMAND_SPEC_MAX)
        copy(command_data, job_data[:JOB_ID])
        run, error := run_payload(rest, command_data[JOB_ID:], false, false, u16(max(rows, 0)), u16(max(cols, 0)),
                                  JOB_TTY_TIMEOUT if tty else 60*60*1000)
        if error != "" { return error_exit(error) }
        if run[4] & RUN_STDIN != 0 { return error_exit("background jobs require a command without stdin") }
        if tty { run[4] |= RUN_TTY }
        payload, op = command_data[:JOB_ID+len(run)], .Start
    case "attach", "kill", "snapshot":
        attaching := command == "attach"
        if len(args) != 2 && !(attaching && len(args) == 4) { return error_exit(USAGE) }
        if !decode_key(args[1], job_data[:JOB_ID]) { return error_exit("expected a 32-character job id") }
        size := JOB_ID
        if attaching {
            size += 16
            // Without offsets, a local terminal attaches interactively to a job that has one.
            if len(args) == 2 && eco_terminal_size(0, &term_rows, &term_cols) == 0 &&
               eco_terminal_size(1, &term_rows, &term_cols) == 0 {
                encode_size(job_data[size:], u16(min(int(term_rows), VT_MAX_ROWS)), u16(min(int(term_cols), VT_MAX_COLS)))
                size += 4
                interactive = true
            }
            if len(args) == 4 {
                for value, i in args[2:] {
                    offset, valid := strconv.parse_int(value, 10)
                    if !valid || offset < 0 || offset > JOB_OUTPUT_MAX { return error_exit("invalid job offset") }
                    put_u64(job_data[JOB_ID+i*8:], u64(offset))
                }
            }
        }
        payload = job_data[:size]
        op = .Attach if attaching else (.Kill if command == "kill" else .Snapshot)
    case "jobs":
        if len(args) != 1 { return error_exit(USAGE) }
        op = .Jobs
    case "run", "tty":
        tty := command == "tty"
        if tty && eco_terminal_size(0, &term_rows, &term_cols) != 0 {
            return error_exit("tty requires an interactive local terminal")
        }
        command_data = make([]byte, COMMAND_SPEC_MAX)
        error: string
        payload, error = run_payload(args[1:], command_data, tty, !tty && eco_stdin_piped() == 1, term_rows, term_cols)
        if error != "" { return error_exit(error) }
        op = .Tty if tty else .Run
    case "get", "put":
        if len(args) != 3 { return error_exit(USAGE) }
        op = .Read if command == "get" else .Write
        path, local = args[1], args[2]
        if op == .Write { path, local = local, path }
        if bulk_enabled() { return bulk_client(op, path, local) }
    case:
        if len(args) != 2 { return error_exit(USAGE) }
        path = args[1]
        switch command {
        case "read":  op = .Read
        case "write": op = .Write
        case "stat":  op = .Stat
        case "list":  op = .List
        case "hash":  op = .Hash
        case "watch": op = .Watch
        case: return error_exit(USAGE)
        }
    }
    if op >= .Stat && op <= .Watch {
        if len(path) == 0 || len(path) >= MESSAGE_MAX { return error_exit("invalid path length") }
        payload = transmute([]byte)path
    }
    fd := dial_local()
    if fd < 0 { return error_exit("client unavailable; set ECO_ADDR and ECO_KEY, and pair with the server or set ECO_PEER") }
    defer close_fd(&fd)
    if op == .Desktop_Stream && args[1] != "stream" {
        return desktop_view(fd, payload, args[1] == "view")
    }

    input := os.stdin
    if op == .Write && local != "" {
        file, err := os.open(local)
        if err != nil { return error_exit("cannot open upload", err) }
        input = file
    }
    defer if input != os.stdin { _ = os.close(input) }
    output := os.stdout
    temp: string
    if op == .Read && local != "" {
        random: [16]byte
        random_bytes(random[:])
        temp = fmt.tprintf("%s.eco-part-%s", local, string(hex.encode(random[:], context.temp_allocator)))
        file, err := os.open(temp, {.Write, .Create, .Excl}, {.Read_User, .Write_User})
        if err != nil { return error_exit("cannot create download", err) }
        output = file
    }
    defer if temp != "" {
        if output != nil { _ = os.close(output) }
        _ = os.remove(temp)
    }

    if command_data != nil {
        if error := send_command(fd, op, payload); error != "" { return error_exit(error) }
    } else if !send_local(fd, op, payload) { return error_exit("cannot send local request") }
    if (op == .Run || op == .Tty) && payload[4] & RUN_STDIN != 0 {
        return run_interactive(fd, op == .Tty, term_rows, term_cols)
    }

    buffer: [MESSAGE_MAX]byte
    hasher: blake3.Hasher
    if op == .Read { blake3.init(&hasher) }
    desktop_reply := make([dynamic]byte, context.temp_allocator)
    verified := false
    for {
        if op == .Desktop_Stream && eco_stopping() != 0 { return 130 }
        response := read_local(fd, buffer[:])
        if response == nil {
            if eco_stopping() != 0 { return 130 }
            return error_exit("connection lost; remote outcome may be unknown")
        }
        body := response[1:]
        #partial switch Op(response[0]) {
        case .Failure:
            return error_exit(string(body))
        case .Done:
            if len(body) != 4 { return error_exit("invalid exit status") }
            if op == .Snapshot && !screen_seen { return error_exit("job screen unavailable") }
            result := get_u32(body)
            if result != 0 { return process_exit(result) }
            if op == .Read && !verified { return error_exit("missing file digest") }
            if temp != "" {
                sync_err := os.sync(output)
                close_err := os.close(output)
                output = nil
                if sync_err != nil || close_err != nil || os.rename(temp, local) != nil {
                    return error_exit("cannot commit download")
                }
                temp = ""
            }
            if op == .Ping { fmt.println("pong") }
            if op == .Request_Share {
                if valid_name(args[1]) { fmt.printfln("Approved. Use --share %s", args[1]) }
                else { fmt.println("Approved") }
            }
            if op == .Desktop_Query && dw.Action(payload[1]) == .Info {
                info, valid := dw.parse_info(desktop_reply[:])
                if !valid { return error_exit("invalid desktop info") }
                fmt.println(dw.format_info(&info, desktop.max_dim, context.temp_allocator))
            }
            return 0
        case .Info:
            if op == .Desktop_Stream { continue }
            if op == .Desktop_Capture {
                meta, valid := dw.parse_meta(body)
                if !valid { return error_exit("invalid desktop capture metadata") }
                if desktop.meta { fmt.eprintln(dw.format_meta(meta, context.temp_allocator)) }
            } else if op == .Snapshot {
                if screen_seen || !print_screen_info(body) { return error_exit("invalid screen metadata") }
                screen_seen = true
            } else if !print_info(body) { return error_exit("invalid metadata") }
        case .Entry:
            if op == .Jobs || op == .Start || op == .Shares { fmt.println(string(body)) }
            else { fmt.printfln("%q", string(body)) }
        case .Stdout, .Stderr:
            if op == .Read { blake3.update(&hasher, body) }
            if op == .Desktop_Query && dw.Action(payload[1]) == .Info {
                if len(desktop_reply)+len(body) > dw.DESKTOP_CLIPBOARD_GET_MAX { return error_exit("desktop info is too large") }
                append(&desktop_reply, ..body)
                continue
            }
            target := output if Op(response[0]) == .Stdout else os.stderr
            n, err := os.write(target, body)
            if err != nil || n != len(body) { return error_exit("cannot write output") }
        case .Digest:
            if len(body) != 32 { return error_exit("invalid file digest") }
            if op == .Hash {
                fmt.println(string(hex.encode(body, context.temp_allocator)))
            } else if op == .Read {
                digest := blake3.final(&hasher)
                if string(body) != string(digest[:]) { return error_exit("BLAKE3 verification failed") }
                verified = true
            }
        case .Ready:
            if op == .Attach && interactive {
                return run_interactive(fd, true, term_rows, term_cols, args[1])
            }
            if op != .Write || !perform_upload(fd, input) { return error_exit("upload stopped") }
        case:
            return error_exit("unexpected response")
        }
    }
}

main :: proc() {
    eco_install_signals()
    load_bulk_limit()
    if len(os.args) < 2 { os.exit(error_exit(USAGE)) }
    args := os.args[1:]
    alias, share: string
    for len(args) >= 2 && (args[0] == "--host" || args[0] == "--share" || args[0] == REQUEST_PC) {
        if args[0] == REQUEST_PC { share, args = REQUEST_PC, args[1:]; continue }
        if !valid_name(args[1]) { os.exit(error_exit("invalid host or share name")) }
        if args[0] == "--host" { alias = args[1] } else { share = args[1] }
        args = args[2:]
    }
    if len(args) == 0 { os.exit(error_exit(USAGE)) }
    switch args[0] {
    case "autostart": os.exit(autostart_cli(args[1:]))
    case "control": os.exit(control_cli(args[1:]))
    case "host": os.exit(host_cli(args[1:]))
    case "use": os.exit(use_cli(args[1:]))
    case "access", "share": os.exit(policy_cli(args))
    case "serve", "job-worker", "pair", "trust", "grant", "keygen", "issuer-keygen", "help", "-h", "--help":
    case "client", "ping-early":
        if share != "" && os.set_env("ECO_SHARE", share) != nil { os.exit(125) }
    case:
        show := args[0] == "whoami" || args[0] == "status"
        if args[0] == "request" && len(args) == 2 && valid_request(args[1]) {
            share = args[1] if valid_name(args[1]) else REQUEST_PC
        }
        if show && len(args) != 1 { os.exit(error_exit(USAGE)) }
        if !configure_target(alias, share, show) { os.exit(error_exit("invalid host, share or socket")) }
        if show { os.exit(0) }
    }
    switch args[0] {
    case "help", "--help", "-h":
        fmt.print(USAGE)
    case "keygen":
        if len(args) != 2 { os.exit(error_exit(USAGE)) }
        os.exit(keygen(args[1]))
    case "issuer-keygen":
        if len(args) != 2 { os.exit(error_exit(USAGE)) }
        os.exit(issuer_keygen(args[1]))
    case "grant":
        os.exit(issue_capability(args[1:]))
    case "job-worker":
        os.exit(job_worker(args))
    case "forward", "forward-udp":
        if len(args) != 3 { os.exit(error_exit(USAGE)) }
        bind, bind_ok := net.parse_endpoint(args[1])
        target, target_ok := net.parse_endpoint(args[2])
        if !bind_ok || !target_ok || bind.port <= 0 || bind.port > 65535 || target.port <= 0 || target.port > 65535 {
            os.exit(error_exit("expected numeric IP:port for bind and target"))
        }
        os.exit(forward(bind, args[2], args[0] == "forward-udp"))
    case "serve", "client", "ping-early":
        os.exit(dispatch_platform(args))
    case "pair":
        if len(args) != 2 && len(args) != 3 && len(args) != 5 { os.exit(error_exit(USAGE)) }
        if len(args) >= 3 && !valid_name(args[2]) { os.exit(error_exit("invalid host alias")) }
        port := 0
        if len(args) == 5 {
            value, valid := decimal_seconds(args[4])
            path := fmt.tprintf("%s/server.key",eco_home())
            if args[3] != "--both" || !valid || value == 0 || value > 65535 ||
               !os.exists(path) || os.set_env("ECO_KEY",path) != nil {
                os.exit(error_exit("two-way pairing requires a local server and valid return port"))
            }
            port = int(value)
        }
        result := pair_client(args[1], args[2] if len(args) >= 3 else machine_name(),port)
        if result == 0 && len(args) >= 3 {
            result = host_cli([]string{"add", args[2], args[1], env("ECO_KEY")})
        }
        os.exit(result)
    case "trust":
        os.exit(trust_cli(args[1:]))
    case:
        os.exit(command_cli(args))
    }
}
