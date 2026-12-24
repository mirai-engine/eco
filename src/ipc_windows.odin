package eco

import "core:c"
import win "core:sys/windows"

foreign import platform "../.eco-deps/eco_platform.lib"

foreign platform {
    eco_worker_scope :: proc "c" () -> c.int ---
    eco_default_pipe :: proc "c" (buffer: rawptr, capacity: c.int) -> c.int ---
    eco_make_private :: proc "c" (name: cstring, buffer: rawptr, length: c.int) -> c.int ---
}

default_pipe_name :: proc() -> string {
    buffer := make([]byte, 200, context.temp_allocator)
    n := eco_default_pipe(raw_data(buffer), c.int(len(buffer)))
    return string(buffer[:n]) if n > 0 else ""
}

// Only where there is no console to read the same on stderr.
message_box :: proc(message: string) {
    if win.GetConsoleWindow() != nil { return }
    win.MessageBoxW(nil, win.utf8_to_wstring(message), win.L("Eco"), win.MB_ICONERROR)
}
