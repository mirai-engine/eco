#+build linux, darwin
package transport

import "core:fmt"
import "core:net"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"

// Sockets connected to each other. Some systems filter what other sockets send, one datagram at a
// time and slowly, and that would be all there is to measure.
@(private)
connected_send :: proc(data: rawptr, batch: []Datagram) {
    vectors: [UDP_BATCH]posix.iovec
    messages: [UDP_BATCH]Batch_Message
    for datagram, i in batch {
        vectors[i] = {raw_data(datagram.bytes), uint(len(datagram.bytes))}
        messages[i] = batch_message(nil, 0, &vectors[i])
    }
    for sent := 0; sent < len(batch); {
        n := int(batch_send(posix.FD((^Udp)(data).socket), &messages[sent], u32(len(batch)-sent), 0))
        if n <= 0 { return }
        sent += n
    }
}

// Opt in with -define:TRANSPORT_BENCHMARK=true and -o:speed: what one stream carries between two
// threads over loopback.
@(test)
loopback_speed :: proc(t: ^testing.T) {
    when !#config(TRANSPORT_BENCHMARK, false) { return }
    Receiver :: struct { using node: Node, got: int, stop: bool }
    receiver, sender := new(Receiver), new(Node)
    defer { node_destroy(receiver); free(receiver); node_destroy(sender); free(sender) }
    testing.expect(t, node_init(receiver, address_ip4(127, 0, 0, 1, 0)) && node_init(sender, address_ip4(127, 0, 0, 1, 0)))
    testing.expect(t, socket_connect(receiver.udp.socket, sender.udp.address) && socket_connect(sender.udp.socket, receiver.udp.address))
    receiver.endpoint.desc.transport.send, sender.endpoint.desc.transport.send = connected_send, connected_send
    worker := thread.create_and_start_with_poly_data(receiver, proc(r: ^Receiver) {
        buffer := make([]u8, 256 << 10)
        defer delete(buffer)
        for !sync.atomic_load(&r.stop) {
            for event in node_update(r) {
                if event.kind != .Stream { continue }
                for { n, _ := stream_read(&r.endpoint, event.stream, buffer) or_break; if n == 0 { break }; sync.atomic_add(&r.got, n) }
            }
            udp_wait(&r.udp, endpoint_due(&r.endpoint))
        }
    })
    defer thread.destroy(worker)
    c, _ := endpoint_connect(&sender.endpoint, {peer = receiver.key.public, addresses = {receiver.udp.address}})
    chunk := make([]u8, 256 << 10)
    defer delete(chunk)
    s: Stream
    marks: [2]int
    SECONDS :: 4
    for start := time.tick_now(); time.tick_since(start) < SECONDS*time.Second; {
        for event in node_update(sender) { if event.kind == .Connected { s, _ = stream_open(&sender.endpoint, c) } }
        if s != {} { for { if n, _ := stream_write(&sender.endpoint, s, chunk); n < len(chunk) { break } } }
        if marks[0] == 0 && time.tick_since(start) > time.Second { marks[0] = sync.atomic_load(&receiver.got) }
        udp_wait(&sender.udp, endpoint_due(&sender.endpoint))
    }
    marks[1] = sync.atomic_load(&receiver.got)
    sync.atomic_store(&receiver.stop, true)
    udp_wake(&receiver.udp)
    thread.join(worker)
    stats, _ := connection_stats(&sender.endpoint, c)
    fmt.printfln("loopback: %.0f MB/s, rtt %.2f ms, %.2f%% lost", f64(marks[1]-marks[0])/(SECONDS-1)/1e6, stats.rtt*1e3,
        f64(stats.packets_lost)/f64(stats.packets_sent)*100)
}

// The system's default is less than a bulk transfer brings between two updates. Linux may allow no
// more than that without its administrator.
@(test)
a_socket_asks_for_room :: proc(t: ^testing.T) {
    room_of :: proc(socket: net.UDP_Socket) -> (size: i32) {
        length := posix.socklen_t(size_of(size))
        posix.getsockopt(posix.FD(socket), posix.SOL_SOCKET, .RCVBUF, &size, &length)
        return
    }
    u: Udp
    testing.expect(t, udp_open(&u, address_ip4(127, 0, 0, 1, 0)))
    defer udp_close(&u)
    asked, usual := room_of(u.socket), room_of(u.waker)
    testing.expectf(t, asked > usual || ODIN_OS == .Linux && asked == usual, "%d bytes, %d by default", asked, usual)
}
