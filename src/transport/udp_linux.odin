package transport

import "core:sys/posix"

foreign import libc "system:c"

@(private)
Batch_Message :: struct {
    header: posix.msghdr,
    length: u32,
}

@(private, default_calling_convention="c")
foreign libc {
    @(link_name="sendmmsg")
    batch_send :: proc(socket: posix.FD, messages: [^]Batch_Message, count: u32, flags: i32) -> i32 ---
    recvmmsg :: proc(socket: posix.FD, messages: [^]Batch_Message, count: u32, flags: i32, timeout: rawptr) -> i32 ---
}

@(private)
batch_receive :: #force_inline proc(socket: posix.FD, messages: [^]Batch_Message, count: u32) -> i32 {
    return recvmmsg(socket, messages, count, 0, nil)
}

@(private)
batch_message :: #force_inline proc(name: rawptr, size: posix.socklen_t, vector: ^posix.iovec) -> Batch_Message {
    return {header = {msg_name = name, msg_namelen = size, msg_iov = vector, msg_iovlen = 1}}
}
