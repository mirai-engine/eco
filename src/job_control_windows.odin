package eco

import "core:c"
import "core:encoding/hex"
import "core:fmt"
import "deps:blake3"

// A private named pipe whose name is derived from the job directory.
job_control_name :: proc(path: string) -> cstring {
    digest := blake3.hash(transmute([]byte)path)
    return fmt.ctprintf(`\\.\pipe\eco-job-%s`, string(hex.encode(digest[:16], context.temp_allocator)))
}

job_control_listen :: proc(path: string) -> c.int {
    return eco_listen_local(job_control_name(path))
}

job_control_connect :: proc(path: string) -> c.int {
    return eco_try_connect_local(job_control_name(path))
}

// A pipe disappears with its last handle.
job_control_remove :: proc(path: string) {}
