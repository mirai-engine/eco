package tray

import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import eco ".."

Config :: struct {address, root, terminal: string}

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

// What it does not know is left out.
parse_config :: proc(text, home: string) -> (cfg: Config, ok: bool) {
    cfg = Config{"0.0.0.0:8443", home, default_terminal()}
    rest := text
    for line in strings.split_lines_iterator(&rest) {
        i := strings.index_byte(line, '=')
        if i <= 0 || line[0] == '#' { continue }
        value := line[i+1:]
        switch line[:i] {
        case "listen_addr": cfg.address = value
        case "root_path": cfg.root = value
        case "terminal_command": cfg.terminal = value
        }
    }
    ep, valid := net.parse_endpoint(cfg.address)
    return cfg, valid && ep.port > 0 && ep.port <= 65535 && os.is_absolute_path(cfg.root) &&
                strings.trim_space(cfg.terminal) != "" && eco.valid_field(cfg.root) && eco.valid_field(cfg.terminal)
}

save_config :: proc(path: string, cfg: Config) -> bool {
    text := fmt.tprintf("listen_addr=%s\nroot_path=%s\nterminal_command=%s\n", cfg.address, cfg.root, cfg.terminal)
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
