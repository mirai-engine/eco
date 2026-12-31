package eco

import "core:c"
import "core:crypto"
import "core:net"
import "core:time"

when ODIN_OS == .Windows {
    foreign import platform "../.eco-deps/eco_platform.lib"
} else {
    foreign import platform "../.eco-deps/libeco_platform.a"
}

@(default_calling_convention="c")
foreign platform {
    eco_install_signals :: proc() ---
    eco_stopping :: proc() -> c.int ---
    eco_ring_ready :: proc() ---
    eco_socket_fd :: proc(native: uintptr) -> c.int ---
    eco_wait :: proc(fd, timeout: c.int) -> c.int ---
    eco_fd_setup :: proc(fd, nonblock: c.int) -> c.int ---
    eco_poll :: proc(fds, events: [^]c.int, count, timeout: c.int) -> c.int ---
    eco_listen_local :: proc(name: cstring) -> c.int ---
    eco_connect_local :: proc(name: cstring) -> c.int ---
    eco_try_connect_local :: proc(name: cstring) -> c.int ---
    eco_accept_local :: proc(listener: c.int) -> c.int ---
    eco_read :: proc(fd: c.int, buf: rawptr, count: c.int) -> c.int ---
    eco_write :: proc(fd: c.int, buf: rawptr, count: c.int) -> c.int ---
    eco_close :: proc(fd: c.int) -> c.int ---
    eco_unlink :: proc(name: cstring) -> c.int ---
    eco_root :: proc(name: cstring) -> c.int ---
    eco_root_path :: proc(root: c.int, out: [^]byte, capacity: c.int) -> c.int ---
    eco_parent :: proc(root: c.int, path: cstring, leaf: [^]byte, capacity: c.int) -> c.int ---
    eco_open :: proc(dir: c.int, leaf: cstring, want_dir: c.int) -> c.int ---
    eco_stat :: proc(dir: c.int, leaf: cstring, size: ^u64, kind: ^u8, stamp: ^u64) -> c.int ---
    eco_directory :: proc(fd: c.int) -> rawptr ---
    eco_dir_close :: proc(handle: rawptr) ---
    eco_dir_next :: proc(handle: rawptr, out: rawptr, capacity: c.int) -> c.int ---
    eco_file_create :: proc(dir: c.int, name: cstring) -> c.int ---
    eco_rename :: proc(dir: c.int, from, to: cstring) -> c.int ---
    eco_remove :: proc(dir: c.int, name: cstring) -> c.int ---
    // A file, a link itself or an empty directory, also one that was locked.
    eco_remove_any :: proc(dir: c.int, name: cstring) -> c.int ---
    eco_sync :: proc(fd: c.int) -> c.int ---
    eco_spawn :: proc(args: [^]cstring, fds: [^]c.int, workdir: c.int, input: ^c.int, scope, allow_gpu, allow_net, writable: c.int) -> c.int ---
    eco_spawn_pty :: proc(args: [^]cstring, fd: ^c.int, workdir: c.int, rows, cols: u16, scope, allow_gpu, allow_net, writable: c.int) -> c.int ---
    eco_terminal_resize :: proc(fd: c.int, rows, cols: u16) -> c.int ---
    eco_terminal_size :: proc(fd: c.int, rows, cols: ^u16) -> c.int ---
    eco_terminal_restore :: proc() ---
    eco_terminal_raw :: proc(fd: c.int) -> c.int ---
    eco_stdin_piped :: proc() -> c.int ---
    eco_ensure_private_dir :: proc(name: cstring) -> c.int ---
    eco_child_poll :: proc(pid, confined: c.int, status: ^u32) -> c.int ---
    eco_child_kill :: proc(pid: c.int) ---
    eco_child_events :: proc() -> c.int ---
    eco_scope_supported :: proc() -> c.int ---
    eco_posix_shell :: proc(buffer: [^]byte, capacity: c.int) -> c.int ---
    eco_ring_setup :: proc() -> c.int ---
    eco_ring_close :: proc() ---
}

COMMAND_SPEC_MAX :: 128*1024
COMMAND_SIZE_ERROR :: "command arguments and working directory exceed 128 KiB"
POLL_READ :: 1
POLL_WRITE :: 4
POLL_CLOSED :: 8 | 16 | 32

get_u32 :: proc(data: []byte) -> u32 {
    return u32(data[0]) | u32(data[1]) << 8 | u32(data[2]) << 16 | u32(data[3]) << 24
}

get_u64 :: proc(data: []byte) -> u64 {
    return u64(get_u32(data)) | u64(get_u32(data[4:])) << 32
}

put_u32 :: proc(data: []byte, value: u32) {
    for i in 0..<4 {
        data[i] = u8(value >> u32(8 * i))
    }
}

put_u64 :: proc(data: []byte, value: u64) {
    put_u32(data, u32(value))
    put_u32(data[4:], u32(value >> 32))
}

random_bytes :: proc(dst: []byte) {
    crypto.rand_bytes(dst)
}

family :: proc(ep: net.Endpoint) -> net.Address_Family {
    if _, ipv6 := ep.address.(net.IP6_Address); ipv6 {
        return .IP6
    }
    return .IP4
}

same_endpoint :: proc(a, b: net.Endpoint) -> bool {
    if a.port != b.port { return false }
    switch addr in a.address {
    case net.IP4_Address:
        other, ok := b.address.(net.IP4_Address)
        return ok && addr == other
    case net.IP6_Address:
        other, ok := b.address.(net.IP6_Address)
        return ok && addr == other
    case:
        return false
    }
    return false
}

lan_destination :: proc(endpoint: net.Endpoint) -> net.Endpoint {
    if family(endpoint) != .IP4 || !net.is_private_use(endpoint.address) { return {} }
    return {address = net.IP4_Address{255, 255, 255, 255}, port = endpoint.port}
}
