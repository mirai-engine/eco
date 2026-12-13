package tray

import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import eco ".."

Config :: struct {
    address, root, mode, terminal: string,
    agent: Agent,
    server: bool,
}

modes :: [?]string{"read", "write", "tunnel", "run"}
Agent :: enum {GPT, Gemini, Claude}
agent_cli :: [Agent]string{.GPT="codex", .Gemini="gemini", .Claude="claude"}
agent_command :: proc(agent: Agent) -> string {
    commands := agent_cli
    return commands[agent]
}

default_terminal :: proc() -> string {
    when ODIN_OS == .Darwin { return "Terminal.app" }
    else when ODIN_OS == .Windows { return "wt.exe" }
    else {
        for name in ([]string{"konsole", "x-terminal-emulator", "ghostty", "kitty", "alacritty", "xterm"}) {
            if os.exists(fmt.tprintf("/usr/bin/%s", name)) { return fmt.tprintf("%s -e", name) }
        }
        return "konsole -e"
    }
}

parse_config :: proc(text, home: string, migrated: ^bool = nil) -> (cfg: Config, ok: bool) {
    cfg = Config{"0.0.0.0:8443", home, "read", default_terminal(), .Claude, false}
    rest := text
    seen := make(map[string]bool, context.temp_allocator)
    for line in strings.split_iterator(&rest, "\n") {
        line := strings.trim_suffix(line, "\r")
        if line == "" || line[0] == '#' { continue }
        i := strings.index_byte(line, '=')
        if i <= 0 { return {}, false }
        name, value := line[:i], line[i+1:]
        if seen[name] || !eco.valid_field(value) || strings.trim_space(value) == "" { return {}, false }
        seen[name] = true
        switch name {
        case "listen_addr": cfg.address = value
        case "root_path": cfg.root = value
        case "access_mode":
            found := false
            for mode in modes { if value == mode { cfg.mode, found = mode, true } }
            if !found { return {}, false }
        case "agent_command":
            for command, agent in agent_cli { if value == command { cfg.agent = agent } }
            if value != agent_command(cfg.agent) { return {}, false }
        case "terminal_command": cfg.terminal = value
        case "auto_start_desktop":
            if migrated == nil || (value != "true" && value != "false") { return {}, false }
            migrated^ = true
        case "auto_start_server":
            if value != "true" && value != "false" { return {}, false }
            cfg.server = value == "true"
        case: return {}, false
        }
    }
    ep, valid := net.parse_endpoint(cfg.address)
    return cfg, valid && ep.port > 0 && ep.port <= 65535 && os.is_absolute_path(cfg.root)
}

save_config :: proc(path: string, cfg: Config) -> bool {
    text := fmt.tprintf(`listen_addr=%s
root_path=%s
access_mode=%s
auto_start_server=%t
agent_command=%s
terminal_command=%s
`, cfg.address, cfg.root, cfg.mode, cfg.server, agent_command(cfg.agent), cfg.terminal)
    parsed, ok := parse_config(text, "")
    return ok && parsed == cfg && eco.save_private(path, transmute([]byte)text)
}

instance :: proc(home: string) -> (lock: i32, focus: string) {
    path := fmt.tprintf("%s/tray", home)
    focus = fmt.tprintf("%s.focus", path)
    lock = eco.config_lock(path)
    if lock < 0 && !eco.save_private(focus, transmute([]byte)string("show")) {
        fmt.eprintln("Cannot notify existing Eco window")
    }
    return
}
