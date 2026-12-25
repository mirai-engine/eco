package tray

import "core:c"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import win "core:sys/windows"
import s "vendor:sdl3"
import eco ".."

Child :: enum {Server, Helper, Query, Detached}
Remote :: enum {None, Pair, Join, Redeem, T3Add, T3Remove, Discard}
Task :: struct {
    process: ^s.Process,
    kind: Remote,
    host, name: string,
    bytes: [32768]byte,
    used: int,
}

z :: proc(value: string) -> cstring { return strings.clone_to_cstring(value, context.temp_allocator) }

spawn :: proc(a: ^App, kind: Child, args: []string, with_input := false) -> ^s.Process {
    argv := make([]cstring, len(args)+1, context.temp_allocator)
    for arg, i in args { argv[i] = z(arg) }
    props := s.CreateProperties()
    defer s.DestroyProperties(props)
    env := s.CreateEnvironment(true)
    if env == nil { return nil }
    defer s.DestroyEnvironment(env)
    if !s.SetPointerProperty(props, s.PROP_PROCESS_CREATE_ARGS_POINTER, raw_data(argv)) ||
       !s.SetPointerProperty(props, s.PROP_PROCESS_CREATE_ENVIRONMENT_POINTER, env) ||
       !s.SetNumberProperty(props, s.PROP_PROCESS_CREATE_STDIN_NUMBER,
                            i64(s.ProcessIO.STDIO_APP if with_input else s.ProcessIO.STDIO_NULL)) { return nil }
    // Windows opens a console window for each child that is not in the background.
    if (kind == .Detached || ODIN_OS == .Windows) &&
       !s.SetBooleanProperty(props, s.PROP_PROCESS_CREATE_BACKGROUND_BOOLEAN, true) { return nil }
    if (kind == .Query || kind == .Detached) &&
       !s.SetEnvironmentVariable(env, "ECO_KEY", z(a.client_key), true) { return nil }
    switch kind {
    case .Server:
        if !s.SetEnvironmentVariable(env, "ECO_CONTROL_SOCKET", a.control.path, true) ||
           !s.SetEnvironmentVariable(env, "ECO_POLICY", z(eco.policy_path()), true) ||
           !s.SetEnvironmentVariable(env, "ECO_DESKTOP_SOCKET", z(a.desktop_path), true) { return nil }
    case .Helper, .Detached:
    case .Query:
        if !s.SetNumberProperty(props, s.PROP_PROCESS_CREATE_STDOUT_NUMBER, i64(s.ProcessIO.STDIO_APP)) ||
           !s.SetBooleanProperty(props, s.PROP_PROCESS_CREATE_STDERR_TO_STDOUT_BOOLEAN, true) { return nil }
    }
    if kind == .Server || kind == .Helper {
        log := s.IOFromFile(z(fmt.tprintf("%s/%s.log", a.home, "server" if kind == .Server else "screen")), "w")
        if log != nil {
            defer _ = s.CloseIO(log)
            if !s.SetNumberProperty(props, s.PROP_PROCESS_CREATE_STDOUT_NUMBER, i64(s.ProcessIO.STDIO_REDIRECT)) ||
               !s.SetPointerProperty(props, s.PROP_PROCESS_CREATE_STDOUT_POINTER, log) ||
               !s.SetBooleanProperty(props, s.PROP_PROCESS_CREATE_STDERR_TO_STDOUT_BOOLEAN, true) { return nil }
            return s.CreateProcessWithProperties(props)
        }
    }
    return s.CreateProcessWithProperties(props)
}

// SDL gives 0 as the exit code of every process in the background.
wait :: proc(p: ^s.Process, code: ^c.int) -> bool {
    if !s.WaitProcess(p, false, code) { return false }
    when ODIN_OS == .Windows {
        // SDL keeps its handle until DestroyProcess, so the id still names this process.
        id := s.GetNumberProperty(s.GetProcessProperties(p), s.PROP_PROCESS_PID_NUMBER, 0)
        handle := win.OpenProcess(win.PROCESS_QUERY_LIMITED_INFORMATION, false, win.DWORD(id))
        exit := win.DWORD(1)
        if handle != nil {
            win.GetExitCodeProcess(handle, &exit)
            win.CloseHandle(handle)
        }
        code^ = c.int(exit)
    }
    return true
}

stop :: proc(slot: ^^s.Process) {
    p := slot^
    if p == nil { return }
    defer s.DestroyProcess(p)
    slot^ = nil
    code: c.int
    if wait(p, &code) { return }
    _ = s.KillProcess(p, false)
    until := s.GetTicks()+1500
    for s.GetTicks() < until {
        if wait(p, &code) { return }
        s.Delay(10)
    }
    if s.KillProcess(p, true) { _ = s.WaitProcess(p, true, &code) }
}

stop_server :: proc(a: ^App) {
    stop(&a.server)
    stop(&a.helper)
    eco.close_fd(&a.control.fd)
    a.control.action, a.control.up, a.control.next = false, false, 0
    replace(&a.control.last, "")
    replace(&a.control.waiting, "")
    a.dirty = true
}

// Why nothing can connect here. It stays on the list until the server runs.
trouble :: proc(a: ^App, text: string, address := false) {
    replace(&a.trouble, text)
    a.trouble_address, a.wanted, a.dirty = address, false, true
}

start_server :: proc(a: ^App) {
    if a.server != nil || a.control.last != "" { a.wanted = false; replace(&a.trouble, ""); return }
    // Another one may be running, started from a terminal.
    probe := eco.server_lock()
    if probe < 0 { trouble(a, "Another Eco is running here."); return }
    eco.close_fd(&probe)
    policy := eco.policy_path()
    if !os.exists(policy) && (eco.env("ECO_POLICY") != "" || !eco.create_seed(policy, transmute([]byte)string(eco.POLICY_HEADER))) ||
       !os.exists(a.server_key) && eco.keygen(a.server_key) != 0 {
        trouble(a, fmt.tprintf("Eco cannot write in %s.", a.home))
        return
    }
    a.server = spawn(a, .Server, {eco.sibling("eco"), "serve", a.cfg.address, a.server_key, a.clients, a.cfg.root, "run"})
    if a.server == nil { trouble(a, "Eco cannot start its own program. Install it again."); return }
    a.wanted, a.control.next, a.control.mark_next, a.refresh, a.helper_retry = false, 0, 0, 0, 0
    replace(&a.trouble, "")
}

// The part that can read the screen runs only while a device may use it.
screen_devices :: proc(a: ^App) -> (watch, control: bool) {
    for peer in a.policy.peers {
        watch ||= peer.full || peer.screen != .None
        control ||= peer.full || peer.screen == .Control
    }
    for _, names in a.status.once {
        for name in names {
            both := name == eco.REQUEST_PC || name == eco.REQUEST_CONTROL
            watch ||= both || name == eco.REQUEST_WATCH
            control ||= both
        }
    }
    return
}

// The server waits ten seconds for a helper that died, so it has to be back well before.
HELPER_RETRY :: 2000 // ms
sync_helper :: proc(a: ^App, now: u64) {
    watch, _ := screen_devices(a)
    if a.server == nil || !watch && len(a.status.screens) == 0 && now >= a.helper_until {
        stop(&a.helper)
        a.helper_retry, a.helper_deaths = 0, 0
        return
    }
    if a.helper != nil {
        if now > a.helper_retry+10000 { a.helper_deaths = 0 }
        return
    }
    if now < a.helper_retry { return }
    a.helper_retry = now+HELPER_RETRY
    a.helper = spawn(a, .Helper, {eco.sibling("eco-desktop"), a.desktop_path})
    if a.helper == nil { helper_died(a) }
}

// One death is nothing to tell. A helper that never stays needs the owner.
helper_died :: proc(a: ^App) {
    a.helper_deaths += 1
    if a.helper_deaths == 3 { notice(a, "Nobody can see this screen now. Restart Eco, and if it goes on, install it again.") }
}

when ODIN_OS == .Darwin {
    // Ask a fresh process, because macOS answers a running one with its old state.
    poll_mac :: proc(a: ^App, now: u64) {
        task := &a.checking
        if task.process != nil {
            code: c.int
            drain(task)
            if !wait(task.process, &code) { return }
            drain(task)
            s.DestroyProcess(task.process)
            task.process = nil
            text := string(task.bytes[:task.used])
            screen, input := strings.contains(text, "screen\ttrue"), strings.contains(text, "input\ttrue")
            if a.mac_known && (screen && !a.mac_screen || input && !a.mac_input) {
                // The running helper still sees the old answer.
                stop(&a.helper)
                a.helper_retry, a.refresh = 0, 0
            }
            if code == 0 {
                if !a.mac_known || screen != a.mac_screen || input != a.mac_input { a.dirty = true }
                a.mac_known, a.mac_screen, a.mac_input = true, screen, input
            }
            return
        }
        watch, control := screen_devices(a)
        if !a.visible && !a.mac_due || !watch || now < a.mac_next { return }
        missing := !a.mac_known || !a.mac_screen || control && !a.mac_input
        a.mac_next = now+(2000 if missing else 30000)
        task.used = 0
        task.process = spawn(a, .Query, {eco.sibling("eco-desktop"), "--permissions"})
    }
}

T3_Entry :: struct {host, share: string, usage: bool, providers: string}

// Written by "eco t3 add". Lists the computers whose agents Eco added to T3 Code here.
load_t3 :: proc(home: string) -> []T3_Entry {
    data, err := eco.read_config(fmt.tprintf("%s/t3.conf", home), 65536)
    if err != nil { return nil }
    entries := make([dynamic]T3_Entry, context.temp_allocator)
    rest := string(data)
    for line in strings.split_lines_iterator(&rest) {
        f := strings.split(line, "\t", context.temp_allocator)
        if len(f) != 4 || !eco.valid_name(f[0]) || (f[1] != "" && !eco.valid_name(f[1])) { continue }
        providers: u8
        for entry in strings.split_iterator(&f[3], ",") {
            for name, i in ([?]string{"codex", "claude", "agy"}) { if strings.has_prefix(entry, fmt.tprintf("%s=", name)) { providers |= 1<<uint(i) } }
        }
        append(&entries, T3_Entry{f[0], f[1], f[2] == "usage", chosen_agents(providers)})
    }
    return entries[:]
}

// Where "eco t3 add" looks for it.
t3_installed :: proc() -> bool {
    base := eco.env("T3CODE_HOME")
    if base == "" {
        home, err := os.user_home_dir(context.temp_allocator)
        if err != nil { return false }
        base = fmt.tprintf("%s/.t3", home)
    }
    return os.is_directory(fmt.tprintf("%s/userdata", base))
}

// T3 Code reads the limits from this process while Eco Control is open.
// Launch the interpreter directly so the tray owns the listener on Windows too.
sync_quotas :: proc(a: ^App) {
    wanted := false
    for entry in a.t3 { wanted ||= entry.usage }
    task := &a.quotas
    if !wanted { stop(&task.process); return }
    if task.process != nil { return }
    prefix, ok := eco.agent_command(eco.sibling("eco"))
    if !ok { quotas_failed(a); return }
    args := make([dynamic]string, context.temp_allocator)
    append(&args, ..prefix)
    append(&args, "client", "", "", "t3", "serve")
    task.used = 0
    task.process = spawn(a, .Query, args[:])
    if task.process == nil { quotas_failed(a) }
}

quotas_failed :: proc(a: ^App) { notice(a, "T3 Code cannot show the limits of other computers. That needs Python 3.9 and port 9843 free.") }

watch_children :: proc(a: ^App) {
    code: c.int
    if task := &a.quotas; task.process != nil {
        drain(task)
        if wait(task.process, &code) {
            s.DestroyProcess(task.process)
            task.process = nil
            quotas_failed(a)
        }
    }
    if a.server != nil && wait(a.server, &code) {
        s.DestroyProcess(a.server)
        a.server = nil
        stop_server(a)
        switch code {
        case eco.EXIT_SERVER_LOCKED: trouble(a, "Another Eco is running here.")
        case eco.EXIT_ADDRESS_IN_USE: trouble(a, fmt.tprintf("Another program uses %s.", a.cfg.address), true)
        case: trouble(a, fmt.tprintf("Eco stopped, so nobody can connect. The reason is in %s/server.log.", a.home))
        }
    }
    if a.helper != nil && wait(a.helper, &code) {
        s.DestroyProcess(a.helper)
        a.helper = nil
        helper_died(a)
    }
}

detach :: proc(a: ^App, args: []string) {
    p := spawn(a, .Detached, args)
    if p == nil { notice(a, fmt.tprintf("%s did not open.", args[0])); return }
    s.DestroyProcess(p)
}

// A terminal executable and optional flags, without passing names to a local shell.
terminal :: proc(a: ^App, host, share: string) {
    args := make([dynamic]string, context.temp_allocator)
    words := strings.trim_space(a.cfg.terminal)
    when ODIN_OS == .Darwin {
        if words == "Terminal.app" {
            script := `on run argv
set cmd to " exec"
repeat with arg in argv
set cmd to cmd & " " & quoted form of arg
end repeat
tell application "Terminal"
activate
do script cmd
end tell
end run`
            append(&args, "/usr/bin/osascript", "-e", script, "--", "/usr/bin/env",
                   fmt.tprintf("ECO_HOME=%s", a.home), fmt.tprintf("ECO_KEY=%s", a.client_key))
            words = ""
        }
    }
    if len(words) > 0 && words[0] == '"' {
        end := strings.index_byte(words[1:], '"')+1
        if end < 2 { notice(a, "The path of the terminal in Settings has no end quote."); return }
        append(&args, words[1:end])
        words = words[end+1:]
    }
    for word in strings.split_iterator(&words, " ") { if word != "" { append(&args, word) } }
    append(&args, eco.sibling("eco"), "--host", host)
    if share == "" { append(&args, "--pc") } else { append(&args, "--share", share) }
    append(&args, "shell")
    detach(a, args[:])
}

// Hands a code to Eco by its stdin, where no other program of this computer sees it.
send_code :: proc(a: ^App, code: string) -> bool {
    input := s.GetProcessInput(a.task.process)
    data := fmt.tprintf("%s\n", code)
    if input != nil && s.WriteIO(input, raw_data(data), uint(len(data))) == uint(len(data)) && s.CloseIO(input) {
        replace(&a.invite_input, "")
        return true
    }
    stop(&a.task.process)
    notice(a, "That did not work. Try again.")
    return false
}

NAME_HELP :: "Names have letters, numbers, dots and dashes, without spaces."

// Why it did not start, with the cursor where the reason is.
refuse :: proc(a: ^App, reason: string, field: ^string) { replace(&a.result, reason); a.focus, a.dirty = field, true }

query :: proc(a: ^App, kind: Remote, host: string) {
    if a.task.process != nil { notice(a, "Something else is not done yet. Try again in a moment."); return }
    exe := eco.sibling("eco")
    args: []string
    switch kind {
    case .Join:
        if _, valid := eco.parse_invite(a.invite_input); !valid { refuse(a, "A code has eight letters and numbers.", &a.invite_input); return }
        if host != "" && !eco.valid_name(host) { refuse(a, NAME_HELP, &a.alias); return }
        args = {exe, "join"}
        if host != "" { args = {exe, "join", host} }
    case .Redeem:
        code, valid := eco.parse_unattended(a.invite_input)
        if !valid { a.focus = &a.invite_input; return }
        if host != "" && !eco.valid_name(host) { refuse(a, NAME_HELP, &a.alias); return }
        list := make([dynamic]string, context.temp_allocator)
        append(&list, exe, "invite", "join", "-")
        if host != "" { append(&list, host) }
        // The button says so before.
        if conflict, _ := eco.unattended_conflict(&code); conflict { append(&list, "--replace-coordinator") }
        args = list[:]
    case .Pair:
        address := strings.trim_space(a.invite_input)
        if !eco.valid_name(host) { refuse(a, "Give that computer a name." if host == "" else NAME_HELP, &a.alias); return }
        if !eco.valid_host({name = host, address = address}) { refuse(a, "The address has numbers and a port, like 192.168.1.20:8443.", &a.invite_input); return }
        ep, valid := net.parse_endpoint(a.cfg.address)
        if a.status.mode == "" || !valid { replace(&a.result, "Eco has to run here first. The list of devices says what is wrong."); return }
        args = {exe, "pair", address, host, "--both", fmt.tprintf("%d", ep.port)}
    case .T3Add: args = {exe, "--host", host, "t3", "add"}
    case .T3Remove: args = {exe, "--host", host, "t3", "remove"}
    case .Discard: args = {exe, "share", "remove", host}
    case .None: return
    }
    a.task.process = spawn(a, .Query, args, kind == .Join || kind == .Redeem)
    if a.task.process == nil { notice(a, "Eco cannot start its own program. Install it again."); return }
    if kind == .Join {
        code, _ := eco.parse_invite(a.invite_input)
        typed := strings.clone(a.invite_input, context.temp_allocator)
        if !send_code(a, eco.invite_text(code)) { return }
        replace(&a.invite_input, typed) // it is no secret, and one letter may be wrong
    }
    if kind == .Redeem && !send_code(a, one_line(a.invite_input)) { return }
    a.task.kind, a.task.used = kind, 0
    replace(&a.task.host, host)
    replace(&a.result, "")
    a.dirty = true
}

drain :: proc(task: ^Task) {
    stream := s.GetProcessOutput(task.process)
    if stream == nil { return }
    for task.used < len(task.bytes) {
        n := s.ReadIO(stream, &task.bytes[task.used], uint(len(task.bytes)-task.used))
        if n == 0 { break }
        task.used += int(n)
    }
}

// The number that both computers show.
verification_digits :: proc(message: string) -> string {
    prefix :: "verification code "
    at := strings.index(message, prefix)
    if at < 0 { return "" }
    rest := message[at+len(prefix):]
    if len(rest) < 9 || rest[4] != '-' { return "" }
    for ch, i in rest[:9] {
        if i != 4 && (ch < '0' || ch > '9') { return "" }
    }
    return rest[:9]
}

// The page of the computer that was paired, with what comes next.
paired :: proc(a: ^App, host: string) {
    name := strings.clone(host, context.temp_allocator)
    dispatch(a, {kind = .Device, key = name})
    // A page of a device that is not read yet would close.
    load_data(a)
    if find_device(a, name) == nil { dispatch(a, {kind = .Page}) }
}

poll_task :: proc(a: ^App) {
    task := &a.task
    if task.process == nil { return }
    old := task.used
    drain(task)
    code: c.int
    done := wait(task.process, &code)
    if done { drain(task) }
    else if task.used == old { return }
    output := strings.trim_space(string(task.bytes[:task.used]))
    a.dirty = true
    if !done { replace(&a.result, output); return }
    s.DestroyProcess(task.process)
    task.process = nil
    a.refresh = 0
    host := task.host
    switch task.kind {
    case .None:
    case .Discard: if code != 0 { notice(a, plain_error(output, THIS)) }
    case .T3Add, .T3Remove:
        replace(&a.result, "")
        if code != 0 { tell(a, host, plain_error(output, host)); return }
        a.t3 = load_t3(a.home)
        // Restart it so the new computer's limits do not wait for the next refresh.
        stop(&a.quotas.process)
        sync_quotas(a)
    case .Pair, .Join, .Redeem:
        if code != 0 {
            message := plain_error(output, host if host != "" else "The other computer")
            replace(&a.result, message)
            if a.page == .Pair { a.focus = &a.invite_input }
            return
        }
        replace(&a.result, "")
        name := host
        rest := output
        for line in strings.split_lines_iterator(&rest) {
            f := strings.split(line, "\t", context.temp_allocator)
            if len(f) == 3 && f[0] == "paired" && eco.valid_name(f[1]) { name = f[1] }
        }
        paired(a, name)
    }
}
