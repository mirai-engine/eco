package transport

import "core:sys/posix"

foreign import system "system:System"

// The header of sendmsg_x and recvmsg_x, which libSystem exports.
@(private)
Batch_Message :: struct {
    name: rawptr,
    name_length: posix.socklen_t,
    vectors: [^]posix.iovec,
    vector_count: i32,
    control: rawptr,
    control_length: posix.socklen_t,
    flags: i32,
    length: uint,
}

@(private, default_calling_convention="c")
foreign system {
    @(link_name="sendmsg_x")
    batch_send :: proc(socket: posix.FD, messages: [^]Batch_Message, count: u32, flags: i32) -> int ---
    recvmsg_x :: proc(socket: posix.FD, messages: [^]Batch_Message, count: u32, flags: i32) -> int ---
}

@(private)
batch_receive :: #force_inline proc(socket: posix.FD, messages: [^]Batch_Message, count: u32) -> int {
    return recvmsg_x(socket, messages, count, 0)
}

@(private)
batch_message :: #force_inline proc(name: rawptr, size: posix.socklen_t, vector: ^posix.iovec) -> Batch_Message {
    return {name = name, name_length = size, vectors = vector, vector_count = 1}
}
