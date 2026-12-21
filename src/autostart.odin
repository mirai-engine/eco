package eco

import "core:fmt"
import "core:os"
import "core:strings"

sibling :: proc(name: string) -> string {
    exe, err := os.get_executable_path(context.temp_allocator)
    if err != nil { return "" }
    when ODIN_OS == .Windows { return fmt.tprintf("%s\\%s.exe", os.dir(exe), name) }
    else { return fmt.tprintf("%s/%s", os.dir(exe), name) }
}

login_path :: proc(home, xdg: string, mac: bool) -> string {
    if mac { return fmt.tprintf("%s/Library/LaunchAgents/com.eco.tray.plist", home) }
    base := xdg if strings.has_prefix(xdg, "/") else fmt.tprintf("%s/.config", home)
    return fmt.tprintf("%s/autostart/eco-tray.desktop", base)
}

login_text :: proc(exe: string, mac: bool) -> string {
    if !valid_field(exe) || exe == "" { return "" }
    b: strings.Builder
    strings.builder_init(&b, context.temp_allocator)
    for r in exe {
        if mac {
            switch r {
            case '&': strings.write_string(&b, "&amp;")
            case '<': strings.write_string(&b, "&lt;")
            case '>': strings.write_string(&b, "&gt;")
            case: strings.write_rune(&b, r)
            }
        } else {
            // Desktop Entry escapes are decoded before Exec quotes and field codes.
            switch r {
            case '\\': strings.write_string(&b, "\\\\\\\\"); continue
            case '"', '$', 96: strings.write_string(&b, "\\\\")
            case '%': strings.write_byte(&b, '%')
            }
            strings.write_rune(&b, r)
        }
    }
    path := strings.to_string(b)
    if mac {
        association := ""
        if strings.has_suffix(exe, ".app/Contents/MacOS/eco-tray") {
            association = "<key>AssociatedBundleIdentifiers</key><array><string>com.mirai.eco</string></array>\n"
        }
        return fmt.tprintf(`<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>Label</key><string>com.eco.tray</string>
%s<key>ProgramArguments</key><array><string>%s</string><string>--hidden</string></array>
<key>RunAtLoad</key><true/>
</dict></plist>
`, association, path)
    }
    return fmt.tprintf("[Desktop Entry]\nType=Application\nName=Eco\nExec=\"%s\" --hidden\nTerminal=false\n", path)
}

when ODIN_OS == .Darwin {
    foreign import login_platform "../.eco-deps/libeco_platform.a"
    foreign login_platform {
        eco_login_available :: proc "c" () -> i32 ---
        eco_login_item :: proc "c" (action: i32) -> i32 ---
    }

    // Eco.app uses a login item. Loose binaries keep the agent file.
    login_item_app :: proc(exe: string) -> bool {
        return strings.has_suffix(exe, ".app/Contents/MacOS/eco-tray") && eco_login_available() == 1
    }

    // macOS runs a freshly downloaded app from a random read-only path until it is moved.
    app_translocated :: proc(exe: string) -> bool { return strings.contains(exe, "/AppTranslocation/") }

    // Earlier versions wrote an agent file. Replace the user's choice with the login item.
    migrate_login :: proc() {
        exe := sibling("eco-tray")
        home, err := os.user_home_dir(context.temp_allocator)
        if err != nil || !login_item_app(exe) || app_translocated(exe) { return }
        if os.exists(login_path(home, "", true)) { _, _ = autostart("enable") }
    }
}

// With Eco.app, enable can return ok without enabled. The user then has to allow it in
// System Settings.
autostart :: proc(action: string) -> (enabled, ok: bool) {
    exe := sibling("eco-tray")
    if exe == "" { return false, false }
    when ODIN_OS == .Darwin {
        if login_item_app(exe) {
            home, err := os.user_home_dir(context.temp_allocator)
            if err != nil { return false, false }
            agent := login_path(home, "", true)
            switch action {
            case "enable":
                if app_translocated(exe) { return false, false }
                state := eco_login_item(1)
                if state < 0 { return false, false }
                _ = os.remove(agent)
                return state == 1, true
            case "disable":
                state := eco_login_item(0)
                result := os.remove(agent)
                return false, state == 0 && (result == nil || result == .Not_Exist)
            case "status":
                state := eco_login_item(2)
                return state == 1 || os.exists(agent), state >= 0
            }
            return false, false
        }
    }
    when ODIN_OS == .Windows {
        return login_registry(action, fmt.tprintf("\"%s\" --hidden", exe))
    } else {
        home, err := os.user_home_dir(context.temp_allocator)
        if err != nil { return false, false }
        path := login_path(home, env("XDG_CONFIG_HOME"), ODIN_OS == .Darwin)
        content := login_text(exe, ODIN_OS == .Darwin)
        if content == "" { return false, false }
        switch action {
        case "enable":
            e := os.make_directory_all(os.dir(path), {.Read_User,.Write_User,.Execute_User})
            if e != nil && e != .Exist { return false, false }
            return true, save_private(path, transmute([]byte)content)
        case "disable":
            result := os.remove(path)
            return false, result == nil || result == .Not_Exist
        case "status":
            data, e := read_config(path, 32768)
            return e == nil && string(data) == content, e == nil || e == .Not_Exist
        }
        return false, false
    }
}

autostart_cli :: proc(args: []string) -> int {
    if len(args) != 1 { return error_exit(USAGE) }
    enabled, ok := autostart(args[0])
    if !ok { return error_exit("cannot manage login entry (enable|disable|status)") }
    fmt.println("enabled" if enabled else "disabled")
    return 0
}
