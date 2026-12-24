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
Remote :: enum {None, Pair, Join, Shares, Agent, Request, PC, Control, View, DiscoverAgents, RequestAgents, T3Add, T3Remove, Redeem, Discard}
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
    // Windows opens a console window for each child that is not in the background.
    if (kind == .Detached || ODIN_OS == .Windows) &&
       !s.SetBooleanProperty(props, s.PROP_PROCESS_CREATE_BACKGROUND_BOOLEAN, true) { return nil }
    if (kind == .Query || kind == .Detached) &&
       !s.SetEnvironmentVariable(env, "ECO_KEY", z(a.client_key), true) { return nil }
    switch kind {
    case .Server:
        desktop := a.desktop_path if a.cfg.mode == "run" else ""
        if !s.SetEnvironmentVariable(env, "ECO_CONTROL_SOCKET", a.control.path, true) ||
           !s.SetEnvironmentVariable(env, "ECO_POLICY", z(eco.policy_path()), true) ||
           !s.SetEnvironmentVariable(env, "ECO_DESKTOP_SOCKET", z(desktop), true) { return nil }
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
    a.server = spawn(a, .Server, {eco.sibling("eco"), "serve", a.cfg.address, a.server_key,
                                   a.clients, a.cfg.root, a.cfg.mode})
    if a.server == nil { notice(a, "Cannot launch eco serve"); return }
    a.control.next, a.refresh, a.helper_retry = 0, 0, 0
    notice(a, "")
}

// The part that can read the screen runs only while a device may use it.
screen_devices :: proc(a: ^App) -> (watch, control: bool) {
    for peer in a.policy.peers {
        watch ||= peer.view_only || peer.trusted
        control ||= peer.trusted
    }
    for _, scope in a.status.once {
        full := strings.contains(scope, "Full access")
        watch ||= full || strings.contains(scope, "Watch screen")
        control ||= full
    }
    return
}

sync_helper :: proc(a: ^App, now: u64) {
    watch, _ := screen_devices(a)
    if a.server == nil || a.cfg.mode != "run" || !watch && now >= a.helper_until {
        stop(&a.helper)
        a.helper_retry = 0  // Only a helper that failed has to wait.
        return
    }
    if a.helper != nil || now < a.helper_retry { return }
    a.helper_retry = now+30000
    a.helper = spawn(a, .Helper, {eco.sibling("eco-desktop"), a.desktop_path})
    if a.helper == nil { notice(a, "Cannot start the screen sharing part of Eco") }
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
        if !a.visible || !watch || now < a.mac_next { return }
        missing := !a.mac_known || !a.mac_screen || control && !a.mac_input
        a.mac_next = now+(2000 if missing else 30000)
        task.used = 0
        task.process = spawn(a, .Query, {eco.sibling("eco-desktop"), "--permissions"})
    }
}

T3_Entry :: struct {host, share: string, usage: bool}

// Written by "eco t3 add". Lists the computers whose agents Eco added to T3 Code here.
load_t3 :: proc(home: string) -> []T3_Entry {
    data, err := eco.read_config(fmt.tprintf("%s/t3.conf", home), 65536)
    if err != nil { return nil }
    entries := make([dynamic]T3_Entry, context.temp_allocator)
    rest := string(data)
    for line in strings.split_lines_iterator(&rest) {
        f := strings.split(line, "\t", context.temp_allocator)
        if len(f) != 4 || !eco.valid_name(f[0]) || (f[1] != "" && !eco.valid_name(f[1])) { continue }
        append(&entries, T3_Entry{f[0], f[1], f[2] == "usage"})
    }
    return entries[:]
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
    if !ok { notice(a, "Usage limits for T3 need Python 3.9+ and the eco-agents folder"); return }
    args := make([dynamic]string, context.temp_allocator)
    append(&args, ..prefix)
    append(&args, "client", "", "", "t3", "serve")
    task.used = 0
    task.process = spawn(a, .Query, args[:])
    if task.process == nil { notice(a, "Cannot start the usage limits for T3") }
}

raise_limit :: proc(a: ^App, mode: int) {
    if a.server == nil && a.control.last != "" {
        notice(a, "This server was started outside Eco Control. Change its access mode there.")
        return
    }
    previous := a.cfg.mode
    names := modes; a.cfg.mode = names[mode]
    if !save(a, true) { a.cfg.mode = previous }
}

open_desktop :: proc(a: ^App, kind: Remote, host: string) {
    mode := "view" if kind == .View else "control"
    detach(a,{eco.sibling("eco"),"--host",host,"--pc","desktop",mode,"--fps","60","--codec","hevc"})
}

Allowed :: struct {
    known, full, view: bool,
    limit: int,
    agents, agents_folder: string,
    agents_left: u64,
    folders: [dynamic]Allowed_Folder,
}
Allowed_Folder :: struct {name: string, rights: u8, left: u64}

// Rows of "eco permissions". Unknown rows are skipped so newer servers keep working.
parse_allowed :: proc(text: string) -> (r: Allowed) {
    r.folders = make([dynamic]Allowed_Folder, context.temp_allocator)
    r.limit = len(modes)-1
    rest := text
    for line in strings.split_lines_iterator(&rest) {
        f := strings.split(line, "\t", context.temp_allocator)
        if len(f) < 3 { continue }
        left, ok := eco.decimal_seconds(f[2])
        if !ok { continue }
        switch f[0] {
        case eco.REQUEST_PC: r.full, r.view = true, true
        case eco.REQUEST_VIEW: r.view = true
        case eco.PERMISSION_LIMIT: r.known, r.limit = true, mode_index(f[1])
        case eco.PERMISSION_AGENTS:
            if len(f) == 4 && eco.valid_providers(f[1]) { r.agents, r.agents_folder, r.agents_left = f[1], f[3], left }
        case:
            if eco.valid_name(f[0]) { append(&r.folders, Allowed_Folder{f[0], eco.parse_rights(f[1]), left}) }
        }
    }
    return
}

set_remote_cache :: proc(a: ^App, host, text: string, next: u64) {
    if existing, ok := &a.remote_cache[host]; ok {
        replace(&existing.text, text)
        existing.known = true
        existing.next = next
        return
    }
    a.remote_cache[strings.clone(host)] = Remote_Cache{
        text = strings.clone(text),
        known = true,
        next = next,
    }
}

poll_allowed :: proc(a: ^App, now: u64) {
    task := &a.asking
    on_host := a.visible && a.page == .Devices && a.host != "" && a.peer == "" && !a.adding
    on_list := a.visible && a.page == .Devices && a.host == "" && a.peer == "" && !a.adding && !a.inviting
    if task.process != nil {
        code: c.int
        drain(task)
        done := wait(task.process, &code)
        if done { drain(task) }
        if done {
            answer := string(task.bytes[:task.used]) if code == 0 else ""
            prev := a.remote_cache[task.host]
            if answer != prev.text || !prev.known { a.dirty = true }
            set_remote_cache(a, task.host, answer, now + (15000 if on_host && task.host == a.host else 30000))
            if task.host == a.host {
                if answer != a.allowed || !a.allowed_known || a.allowed_host != a.host { a.dirty = true }
                replace(&a.allowed_host, a.host)
                replace(&a.allowed, answer)
                a.allowed_known, a.ask_next = true, now+15000
            }
            s.DestroyProcess(task.process)
            task.process = nil
        } else if (!on_host && !on_list) || (on_host && task.host != a.host) {
            stop(&task.process)
        }
        return
    }
    target := ""
    if on_host {
        if a.allowed_host != a.host || now >= a.ask_next {
            target = a.host
            if a.allowed_host != a.host {
                if cached, ok := a.remote_cache[a.host]; ok && cached.known {
                    replace(&a.allowed_host, a.host)
                    replace(&a.allowed, cached.text)
                    a.allowed_known = true
                    if now < cached.next { a.ask_next = cached.next; return }
                } else {
                    a.allowed_known = false
                }
            }
        }
    } else if on_list {
        for h in a.hosts {
            cached, ok := a.remote_cache[h.name]
            if !ok || now >= cached.next { target = h.name; break }
        }
    }
    if target == "" { return }
    task.used = 0
    task.process = spawn(a, .Query, {eco.sibling("eco"), "--host", target, "--pc", "permissions"})
    replace(&task.host, target)
    if task.process == nil {
        set_remote_cache(a, target, "", now+30000)
        if target == a.host {
            replace(&a.allowed_host, a.host)
            a.allowed_known, a.ask_next = true, now+15000
        }
    }
}

// Both wait out a server restart, on this computer or on the other one.
apply_later :: proc(a: ^App, now: u64) {
    if a.raise_at != 0 && now >= a.raise_at {
        a.raise_at = 0
        raise_limit(a, len(modes)-1)
    }
    if a.connect_at != 0 && now >= a.connect_at {
        a.connect_at = 0
        replace(&a.result, "")
        open_desktop(a, a.connect_kind, a.connect_host)
    }
}

watch_children :: proc(a: ^App) {
    code: c.int
    if task := &a.quotas; task.process != nil {
        drain(task)
        if wait(task.process, &code) {
            s.DestroyProcess(task.process)
            task.process = nil
            notice(a, "Usage limits for T3 stopped. Check Python and port 9843, then reopen Eco.")
        }
    }
    if a.server != nil && wait(a.server, &code) {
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
    if a.helper != nil && wait(a.helper, &code) {
        s.DestroyProcess(a.helper)
        a.helper = nil
        notice(a, "Screen sharing stopped. Eco will start it again if a device needs it.")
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

// Hands a code to Eco by its stdin, where no other program of this computer sees it.
send_code :: proc(a: ^App, code: string) -> bool {
    input := s.GetProcessInput(a.task.process)
    data := fmt.tprintf("%s\n", code)
    if input != nil && s.WriteIO(input, raw_data(data), uint(len(data))) == uint(len(data)) && s.CloseIO(input) {
        replace(&a.invite_input, "")
        return true
    }
    stop(&a.task.process)
    notice(a, "Cannot pass the invitation to Eco.")
    return false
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
    case .Redeem:
        code, valid := eco.parse_unattended(a.invite_input)
        if !valid { notice(a, "That invite is not complete. Copy all of it and paste it again."); return }
        if host != "" && !eco.valid_name(host) { notice(a, "Choose a short computer name without spaces."); return }
        list := make([dynamic]string, context.temp_allocator)
        append(&list, exe, "invite", "join", "-")
        if host != "" { append(&list, host) }
        // The button says so before.
        if conflict, _ := eco.unattended_conflict(&code); conflict { append(&list, "--replace-coordinator") }
        args = list[:]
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
    case .T3Add: args = {exe, "--host", host, "t3", "add"}
    case .T3Remove: args = {exe, "--host", host, "t3", "remove"}
    case .Discard: args = {exe, "share", "remove", host}
    case .None: return
    }
    a.task.process = spawn(a, .Query, args, kind == .Join || kind == .Redeem)
    if a.task.process == nil { notice(a, "Cannot launch eco"); return }
    if kind == .Join {
        code, _ := eco.parse_invite(a.invite_input)
        if !send_code(a, eco.invite_text(code)) { return }
    }
    if kind == .Redeem && !send_code(a, one_line(a.invite_input)) { return }
    a.task.kind, a.task.used = kind, 0
    replace(&a.task.host, host)
    message := "Connecting..."
    if kind == .Request { message = fmt.tprintf("Waiting for %s to approve %s...", host, a.request_name) }
    if kind == .RequestAgents { message = fmt.tprintf("Waiting for %s to approve agents for %s…", host, share) }
    if kind == .PC || kind == .Control { message = fmt.tprintf("Waiting for %s to allow full access…", host) }
    if kind == .View { message = fmt.tprintf("Waiting for %s to let you watch its screen…", host) }
    if kind == .Discard { message = "Deleting the workspace…"; notice(a, message) }
    if kind == .T3Add { message = fmt.tprintf("Checking the agents on %s…", host) }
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

// Opens the page of the computer that made the invite, with what it gave.
redeemed :: proc(a: ^App, output: string) {
    host, agents, result := "", false, ""
    rest := output
    for line in strings.split_lines_iterator(&rest) {
        f := strings.split(line, "\t", context.temp_allocator)
        if len(f) == 3 && f[0] == "paired" && eco.valid_name(f[1]) { host = f[1] }
        grant, ok := eco.parse_invite_grant(f)
        if !ok { continue }
        switch grant.kind {
        case .Agents: agents = true
        case .Workspace: result = fmt.tprintf("You have your own folder there, %s.", grant.what)
        case .Share: result = fmt.tprintf("You can use the folder %s.", grant.what)
        case .Full: result = "You have full access to that computer."
        }
    }
    if host == "" { notice(a, "Unexpected answer. Look for the computer in Devices."); return }
    result = strings.clone(result, context.temp_allocator)
    name := strings.clone(host, context.temp_allocator)
    dispatch(a, {kind = .Host, key = name})
    a.page, a.adding, a.refresh, a.focus = .Devices, false, 0, nil
    replace(&a.joined, name if agents else "")
    replace(&a.alias, "")
    replace(&a.result, result)
    replace(&a.task.host, name)
    notice(a, fmt.tprintf("Paired with %s", name))
}

poll_task :: proc(a: ^App) {
    task := &a.task
    if task.process == nil { return }
    old := task.used
    drain(task)
    code: c.int
    done := wait(task.process, &code)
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
    if at := strings.index(output, "eco: "); task.kind == .Redeem && done && code != 0 && at >= 0 { output = output[at+len("eco: "):] }
    replace(&a.result, fmt.tprintf("%s   %s", task.host, output))
    a.dirty = true
    if !done { return }
    s.DestroyProcess(task.process)
    task.process = nil
    a.ask_next = 0  // The answer may have changed what is allowed.
    if task.kind == .Discard {
        replace(&a.result, "")
        replace(&a.grant, "")
        a.refresh, a.scroll = 0, 0
        notice(a, "Workspace deleted" if code == 0 else strings.trim_prefix(output, "eco: "))
        return
    }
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
    else if task.kind == .Redeem { redeemed(a, output) }
    else if task.kind == .Request { replace(&a.result, "Access approved. Select Use folder to connect.") }
    else if task.kind == .RequestAgents { notice(a, "Approved. Choose Add to T3 Code to use them.") }
    else if task.kind == .T3Add || task.kind == .T3Remove {
        replace(&a.joined, "")
        replace(&a.result, output)
        a.t3 = load_t3(a.home)
        // Restart it so the new computer's limits do not wait for the next refresh.
        stop(&a.quotas.process)
        sync_quotas(a)
        a.refresh = 0
    }
    else if task.kind == .Control || task.kind == .View {
        if output == strings.trim_space(eco.RAISING) || strings.has_prefix(output, eco.RAISING) {
            replace(&a.result, fmt.tprintf("%s allowed it and is applying the change. Connecting…", task.host))
            replace(&a.connect_host, task.host)
            a.connect_kind, a.connect_at = task.kind, s.GetTicks()+4000
        } else {
            replace(&a.result,"")
            open_desktop(a, task.kind, task.host)
        }
    } else if task.kind == .PC {
        if eco.host_cli({"scope",task.host}) != 0 { notice(a,"Could not clear folder selection"); return }
        replace(&a.request_host,"")
        replace(&a.result,"Full access approved.")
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
