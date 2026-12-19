package tray

import "core:c"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import s "vendor:sdl3"
import eco ".."

Child :: enum {Server, Helper, Query, Detached}
Remote :: enum {None, Pair, Join, Shares, Agent, Request, PC, Control, View, DiscoverAgents, RequestAgents}
Task :: struct {
    process: ^s.Process,
    kind: Remote,
    host: string,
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
    if (kind == .Query || kind == .Detached) &&
       !s.SetEnvironmentVariable(env, "ECO_KEY", z(a.client_key), true) { return nil }
    switch kind {
    case .Server:
        desktop := a.desktop_path if a.helper != nil else ""
        if !s.SetEnvironmentVariable(env, "ECO_CONTROL_SOCKET", a.control.path, true) ||
           !s.SetEnvironmentVariable(env, "ECO_POLICY", z(eco.policy_path()), true) ||
           !s.SetEnvironmentVariable(env, "ECO_DESKTOP_SOCKET", z(desktop), true) { return nil }
    case .Helper:
    case .Query:
        if !s.SetNumberProperty(props, s.PROP_PROCESS_CREATE_STDOUT_NUMBER, i64(s.ProcessIO.STDIO_APP)) ||
           !s.SetBooleanProperty(props, s.PROP_PROCESS_CREATE_STDERR_TO_STDOUT_BOOLEAN, true) { return nil }
    case .Detached:
        if !s.SetBooleanProperty(props, s.PROP_PROCESS_CREATE_BACKGROUND_BOOLEAN, true) { return nil }
    }
    return s.CreateProcessWithProperties(props)
}

stop :: proc(slot: ^^s.Process) {
    p := slot^
    if p == nil { return }
    defer s.DestroyProcess(p)
    slot^ = nil
    code: c.int
    if s.WaitProcess(p, false, &code) { return }
    _ = s.KillProcess(p, false)
    until := s.GetTicks()+1500
    for s.GetTicks() < until {
        if s.WaitProcess(p, false, &code) { return }
        s.Delay(10)
    }
    if s.KillProcess(p, true) { _ = s.WaitProcess(p, true, &code) }
}

stop_server :: proc(a: ^App) {
    stop(&a.server)
    stop(&a.helper)
    eco.close_fd(&a.control.fd)
    a.control.action, a.control.next = false, 0
    replace(&a.control.last, "")
    a.dirty = true
}

start_server :: proc(a: ^App) {
    if a.server != nil || a.control.last != "" { return }
    // Avoid starting a second desktop helper or seeding policy for an existing listener.
    probe := eco.server_lock()
    if probe < 0 { notice(a, "Eco server is already running or its lock is unavailable."); return }
    eco.close_fd(&probe)
    if !save_config(a.config_path, a.cfg) { notice(a, "Check address, absolute directory and commands"); return }
    policy := eco.policy_path()
    if !os.exists(policy) && (eco.env("ECO_POLICY") != "" ||
       !eco.create_seed(policy, transmute([]byte)string(eco.POLICY_HEADER))) {
        notice(a, "Missing policy. Check ECO_POLICY and directory permissions.")
        return
    }
    if !os.exists(a.server_key) && eco.keygen(a.server_key) != 0 { notice(a, "Cannot create server key"); return }
    if a.cfg.mode == "run" {
        a.helper = spawn(a, .Helper, {eco.sibling("eco-desktop"), a.desktop_path})
    }
    a.server = spawn(a, .Server, {eco.sibling("eco"), "serve", a.cfg.address, a.server_key,
                                   a.clients, a.cfg.root, a.cfg.mode})
    if a.server == nil { stop(&a.helper); notice(a, "Cannot launch eco serve"); return }
    a.control.next = 0
    notice(a, "Desktop helper unavailable" if a.cfg.mode == "run" && a.helper == nil else "")
}

QUOTA_PORT :: "9843"
QUOTA_URL :: "http://127.0.0.1:" + QUOTA_PORT + "/usage"

// Launch the interpreter directly so the tray owns the listener on Windows too.
toggle_quotas :: proc(a: ^App, host: string) {
    task := &a.quotas
    if task.process != nil {
        stop(&task.process)
        replace(&task.host, "")
        notice(a, "Local quota source stopped")
        return
    }
    prefix, ok := eco.agent_command(eco.sibling("eco"))
    if !ok { notice(a, "Check Python 3.9+ and the eco-agents directory"); return }
    args := make([dynamic]string, context.temp_allocator)
    append(&args, ..prefix)
    append(&args, "client", host, "", "usage", "--serve", QUOTA_PORT)
    task.used = 0
    task.process = spawn(a, .Query, args[:])
    if task.process == nil { notice(a, "Cannot start the quota source"); return }
    replace(&task.host, host)
    notice(a, "Starting local quota source…")
}

watch_children :: proc(a: ^App) {
    code: c.int
    if task := &a.quotas; task.process != nil {
        n := task.used
        drain(task)
        if s.WaitProcess(task.process, false, &code) {
            s.DestroyProcess(task.process)
            task.process = nil
            replace(&task.host, "")
            notice(a, "Quota source exited. Check Python, pairing and port " + QUOTA_PORT + ".")
        } else if n != task.used && strings.contains(string(task.bytes[:task.used]), QUOTA_URL) {
            notice(a, "Local quota source started. Copy the URL for T3 Code.")
        }
    }
    if a.server != nil && s.WaitProcess(a.server, false, &code) {
        s.DestroyProcess(a.server)
        a.server = nil
        stop_server(a)
        if code == eco.EXIT_SERVER_LOCKED {
            notice(a, "Eco server is already running or its lock is unavailable.")
        } else if code == eco.EXIT_ADDRESS_IN_USE {
            notice(a, fmt.tprintf("%s is already in use. Stop the other server or change the address.",a.cfg.address))
        } else {
            notice(a, "Server exited. Check address, root, key and policy.")
        }
    }
    if a.helper != nil && s.WaitProcess(a.helper, false, &code) {
        s.DestroyProcess(a.helper)
        a.helper = nil
        notice(a, "Desktop helper exited. Check desktop permissions.")
    }
}

detach :: proc(a: ^App, args: []string) {
    p := spawn(a, .Detached, args)
    if p == nil { notice(a, fmt.tprintf("Launch failed. %s", s.GetError())); return }
    s.DestroyProcess(p)
}

// A terminal executable and optional flags, without passing aliases or job IDs to a local shell.
terminal :: proc(a: ^App, host, id: string, foreground_agent := false) {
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
        if end < 2 { notice(a, "Invalid terminal path"); return }
        append(&args, words[1:end])
        words = words[end+1:]
    }
    for word in strings.split_iterator(&words, " ") { if word != "" { append(&args, word) } }
    if len(args) == 0 { notice(a, "Set a terminal command"); return }
    append(&args, eco.sibling("eco"), "--host", host)
    if foreground_agent { append(&args,"tty","--",agent_command(a.cfg.agent)) }
    else if id == "" { append(&args, "shell") }
    else { append(&args, "attach", id) }
    detach(a, args[:])
}

query :: proc(a: ^App, kind: Remote, host: string, share := "") {
    if a.task.process != nil { notice(a, "Finish or cancel the current request first"); return }
    exe := eco.sibling("eco")
    args: []string
    switch kind {
    case .Join:
        if _, valid := eco.parse_invite(a.invite_input); !valid { notice(a, "Enter the eight-character code."); return }
        if host != "" && !eco.valid_name(host) { notice(a, "Choose a short computer name without spaces."); return }
        args = {exe, "join"}
        if host != "" { args = {exe, "join", host} }
    case .Pair:
        if !eco.valid_host({name = host, address = a.address}) { notice(a, "Use an alias and numeric IP:port"); return }
        if a.server != nil && a.status.mode != "" {
            ep,valid := net.parse_endpoint(a.cfg.address)
            if !valid { notice(a,"Invalid local address"); return }
            args = {exe,"pair",a.address,host,"--both",fmt.tprintf("%d",ep.port)}
        } else if !os.exists(a.client_key) && (eco.env("ECO_KEY") != "" || eco.keygen(a.client_key) != 0) {
            notice(a, "Cannot open client identity")
            return
        } else { args = {exe, "pair", a.address, host} }
    case .PC, .Control: args = {exe,"--host",host,"request",eco.REQUEST_PC}
    case .View: args = {exe,"--host",host,"request",eco.REQUEST_VIEW}
    case .Agent: args = {exe, "--host", host, "start", "--tty", "--", agent_command(a.cfg.agent)}
    case .DiscoverAgents: args = {exe, "--host", host, "agents"}
    case .RequestAgents:
        if !eco.valid_name(share) { notice(a, "Select a shared folder."); return }
        args = {exe, "--host", host, "--share", share, "agents", "request"}
    case .Request:
        if !eco.valid_name(a.request_name) { notice(a, "Enter the name of the shared folder."); return }
        args = {exe, "--host", host, "request", a.request_name}
    case .Shares: args = {exe, "--host", host, "shares"}
    case .None: return
    }
    a.task.process = spawn(a, .Query, args, kind == .Join)
    if a.task.process == nil { notice(a, "Cannot launch eco"); return }
    if kind == .Join {
        input := s.GetProcessInput(a.task.process)
        code, _ := eco.parse_invite(a.invite_input)
        data := fmt.tprintf("%s\n", eco.invite_text(code))
        if input == nil || s.WriteIO(input, raw_data(data), uint(len(data))) != uint(len(data)) || !s.CloseIO(input) {
            stop(&a.task.process)
            notice(a, "Cannot pass the invitation to Eco.")
            return
        }
        replace(&a.invite_input, "")
    }
    a.task.kind, a.task.used = kind, 0
    replace(&a.task.host, host)
    message := "Connecting..."
    if kind == .Request { message = fmt.tprintf("Waiting for %s to approve %s...", host, a.request_name) }
    if kind == .RequestAgents { message = fmt.tprintf("Waiting for %s to approve agents for %s…", host, share) }
    if kind == .PC || kind == .Control { message = "Waiting for Full PC access..." }
    if kind == .View { message = "Waiting for View only access..." }
    replace(&a.result, message)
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

poll_task :: proc(a: ^App) {
    task := &a.task
    if task.process == nil { return }
    old := task.used
    drain(task)
    code: c.int
    done := s.WaitProcess(task.process, false, &code)
    if done { drain(task) }
    if !done && task.used == len(task.bytes) {
        stop(&task.process)
        replace(&a.result, "Response too large")
        a.dirty = true
        return
    }
    if !done && task.used == old { return }
    output := strings.trim_space(string(task.bytes[:task.used]))
    if task.kind == .Join {
        output = strings.trim_space(strings.trim_prefix(output, "Enter the invitation code from the other computer"))
        if done && code != 0 && strings.has_prefix(output, "verification code ") {
            if line := strings.index_byte(output, '\n'); line >= 0 { output = strings.trim_space(output[line+1:]) }
        }
        if output == "" { output = "Finding the other computer…" }
    }
    replace(&a.result, fmt.tprintf("%s   %s", task.host, output))
    a.dirty = true
    if !done { return }
    s.DestroyProcess(task.process)
    task.process = nil
    if code != 0 {
        if task.kind == .Agent && strings.contains(output,"allow once requires a foreground terminal") {
            terminal(a,task.host,"",true)
            replace(&a.result,"Agent runs until you close this connection.")
        } else { notice(a, "Remote request failed") }
        return
    }
    if task.kind == .Agent && hex_id(output, 32) {
        terminal(a, task.host, output)
        replace(&a.result, fmt.tprintf("%s   Remote PTY   %s", task.host, output))
    } else if task.kind == .Shares && output == "" { replace(&a.result, "Connected. No folders available.") }
    else if task.kind == .Request { replace(&a.result, "Access approved. Select Use folder to connect.") }
    else if task.kind == .RequestAgents { notice(a, "Approved. Choose List agents to check availability.") }
    else if task.kind == .Control || task.kind == .View {
        replace(&a.result,"")
        mode := "view" if task.kind == .View else "control"
        detach(a,{eco.sibling("eco"),"--host",task.host,"--pc","desktop",mode,"--fps","60","--codec","hevc"})
    } else if task.kind == .PC {
        if eco.host_cli({"scope",task.host}) != 0 { notice(a,"Could not clear folder selection"); return }
        replace(&a.request_host,"")
        replace(&a.result,"Full computer access approved.")
        a.refresh = 0
    }
    else if task.kind == .Pair || task.kind == .Join {
        a.adding, a.refresh, a.focus = false, 0, nil
        replace(&a.alias, "")
        replace(&a.address, "")
        replace(&a.result, "")
        notice(a, "Computer paired")
    }
}
