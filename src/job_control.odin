#+build !windows
package eco

import "core:c"
import "core:strings"

foreign import platform "../.eco-deps/libeco_platform.a"

@(default_calling_convention="c")
foreign platform {
    eco_listen_job :: proc(dir, name: cstring) -> c.int ---
    eco_connect_job :: proc(dir, name: cstring) -> c.int ---
    eco_unlink_job :: proc(dir, name: cstring) -> c.int ---
}

// A Unix socket inside the private job directory.
job_control_listen :: proc(path: string) -> c.int {
    return eco_listen_job(strings.clone_to_cstring(path, context.temp_allocator), "control")
}

job_control_connect :: proc(path: string) -> c.int {
    return eco_connect_job(strings.clone_to_cstring(path, context.temp_allocator), "control")
}

job_control_remove :: proc(path: string) {
    _ = eco_unlink_job(strings.clone_to_cstring(path, context.temp_allocator), "control")
}
