package eco

import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import tp "transport"
import "deps:blake3"

@(test)
relay_destinations :: proc(t: ^testing.T) {
    packed: [6]byte
    for addr in ([]string{"0.0.0.0:10", "224.0.0.1:12", "255.255.255.255:9", "127.0.0.1:0",
                          "10.0.0.1:65535", "127.0.0.1:8443"}) {
        ep, parsed := net.parse_endpoint(addr)
        testing.expect(t, parsed)
        relay_address(packed[:], ep)
        result := relay_endpoint(packed[:])
        allowed := addr == "10.0.0.1:65535" || addr == "127.0.0.1:8443"
        testing.expect(t, same_endpoint(result, ep) if allowed else result.port == 0)
    }
}

// A new operation is refused until somebody decides that a coordinator should carry it.
@(test)
relay_carries_what_is_small :: proc(t: ^testing.T) {
    refused := bit_set[Op; u64]{.Tcp, .Udp, .Desktop_Stream, .Desktop_Capture}
    inner := bit_set[Op; u64]{.Upload, .Commit, .Cancel, .Touch, .Input, .Input_End, .Resize, .Session, .Command_Spec, .Arguments, .Stdout,
        .Stderr, .Entry, .Info, .Digest, .Done, .Failure, .Ready, .Output_End, .Route}
    for op in Op { if op not_in inner { testing.expectf(t, relay_allows(op) == (op not_in refused), "%v", op) } }
    for op in ([]Op{.Read, .Write}) { testing.expect(t, relay_allows(op, RELAY_FILE_MAX) && !relay_allows(op, RELAY_FILE_MAX+1)) }
    for text in ([]string{"-1", "x", "1.5", "9999999999"}) { _, ok := relay_limits(text); testing.expect(t, !ok, text) }
    usual, _ := relay_limits("")
    none, _ := relay_limits("0")
    some, ok := relay_limits("64")
    testing.expect(t, usual.enabled && usual.rate == 0 && !none.enabled && ok)
    testing.expect_value(t, some, tp.Relay_Desc{enabled = true, rate = 64 << 10, burst = 256 << 10, total = 512 << 10})
}

@(test)
relay_forgets_who_is_revoked :: proc(t: ^testing.T) {
    dir, err := os.make_directory_temp("", "eco-hub-*", context.temp_allocator)
    testing.expect(t, err == nil)
    defer _ = os.remove_all(dir)
    hub := new(Relay_Hub)
    hub.peers = make([]Hub_Peer, 2)
    defer { delete(hub.peers); free(hub) }
    hub.clients = fmt.tprintf("%s/peers", dir)
    kept, revoked: [32]byte = 1, 2
    entry := trust_entry(revoked[:], "revoked")
    testing.expect(t, trust_put(hub.clients, trust_entry(kept[:], "kept"), false) && trust_put(hub.clients, entry, false))
    hub.peers[0], hub.peers[1] = {id = 1, key = kept}, {id = 2, key = revoked}
    hub_expire(hub)
    testing.expect(t, hub.peers[0].id == 1 && hub.peers[1].id == 2)
    entry.revoked = true
    testing.expect(t, trust_put(hub.clients, entry, false))
    hub.checked = {}
    hub_expire(hub)
    testing.expect(t, hub.peers[0].id == 1 && hub.peers[1].id == 0)
}

// What answers a computer leaves by the socket it wrote to, however many others wrote since.
@(test)
answers_leave_by_the_socket_that_heard :: proc(t: ^testing.T) {
    local := net.Endpoint{address = net.IP4_Loopback}
    n := new(Net)
    defer free(n)
    owner, stranger: tp.Udp
    testing.expect(t, tp.udp_open(&n.udp, tp.address_from_endpoint(local)) && tp.udp_open(&n.outside, tp.address_from_endpoint(local)) &&
                      tp.udp_open(&owner, tp.address_from_endpoint(local)))
    defer { tp.udp_close(&n.udp); tp.udp_close(&n.outside); tp.udp_close(&owner) }
    buffers: [4][tp.PACKET_BYTES]byte
    batch: [4]tp.Datagram
    hear :: proc(n: ^Net, from, to: ^tp.Udp, batch: []tp.Datagram, buffers: [][tp.PACKET_BYTES]byte) -> tp.Address {
        for &datagram, i in batch { datagram.bytes = buffers[i][:] }
        one := [1]tp.Datagram{{to.address, {1}}}
        tp.udp_transport(from).send(from, one[:])
        for _ in 0..<100 { if net_receive(n, batch) > 0 { break }; tp.udp_wait(to, 0.01) }
        return batch[0].address
    }
    heard := hear(n, &owner, &n.udp, batch[:], buffers[:])
    for _ in 0..<70 {
        testing.expect(t, tp.udp_open(&stranger, tp.address_from_endpoint(local)))
        hear(n, &stranger, &n.udp, batch[:], buffers[:])
        tp.udp_close(&stranger)
    }
    for expected in ([2]^tp.Udp{&n.udp, &n.outside}) {
        if expected == &n.outside { heard = hear(n, &owner, &n.outside, batch[:], buffers[:]) }
        answer := [1]tp.Datagram{{heard, {2}}}
        net_send(n, answer[:])
        tp.udp_wait(&owner, 1)
        batch[0].bytes = buffers[0][:]
        testing.expect_value(t, tp.udp_transport(&owner).receive(&owner, batch[:1]), 1)
        testing.expect_value(t, batch[0].address, expected.address)
    }
}

@(test)
lan_only_for_private_ipv4 :: proc(t: ^testing.T) {
    for addr in ([]string{"10.0.0.1:8444", "172.16.0.2:8444", "192.168.0.75:8444"}) {
        endpoint, ok := net.parse_endpoint(addr)
        dst := lan_destination(endpoint)
        testing.expect(t, ok && dst.port == 8444 && net.is_limited_broadcast(dst.address))
    }
    for addr in ([]string{"127.0.0.1:8444", "172.32.0.1:8444", "8.8.8.8:8444",
                          "0.0.0.0:8444", "[fd00::1]:8444", "[::1]:8444"}) {
        endpoint, ok := net.parse_endpoint(addr)
        testing.expect(t, ok && lan_destination(endpoint).port == 0)
    }
}

@(test)
scoped_upload_checks_expiry_before_replacement :: proc(t: ^testing.T) {
    dir, err := os.make_directory_temp("", "eco-upload-*", context.temp_allocator)
    if !testing.expect(t, err == nil) { return }
    defer _ = os.remove_all(dir)
    if !testing.expect(t, os.make_directory(fmt.tprintf("%s/project", dir)) == nil) { return }
    root := eco_root(strings.clone_to_cstring(dir, context.temp_allocator))
    if !testing.expect(t, root >= 0) { return }
    defer _ = eco_close(root)
    grant := Grant{scope = "project", mask = CAP_READ | CAP_WRITE}
    link := Link{scope = open_scope(root, grant), rights = grant.mask}
    if !testing.expect(t, link.scope >= 0) { return }
    defer close_fd(&link.scope)
    server := Server{root = root, access = .Write}
    target := fmt.tprintf("%s/project/data", dir)
    for expired in ([2]bool{true, false}) {
        if !testing.expect(t, os.write_entire_file(target, []byte{1}) == nil) { return }
        stream := new_stream(&link, {})
        defer free_stream(stream)
        call := new(Server_Call)
        call^ = {op = .Write, file = -1, parent = -1, input = -1, output = {-1, -1}}
        defer dispose_call(call)
        link.grant_expiry = u64(time.to_unix_seconds(time.now()))+60
        open_operation(&server, stream, call, transmute([]byte)string("data"))
        if !testing.expect(t, !call.done && call.file >= 0) { return }
        receive_call(&server, stream, call, []byte{byte(Op.Upload), 2})
        hash := call.hashing
        digest := blake3.final(&hash)
        commit: [1+len(digest)]byte
        commit[0] = byte(Op.Commit)
        copy(commit[1:], digest[:])
        // A queued commit can outlive the grant checked at the start of the batch.
        if expired { link.grant_expiry = 1 }
        receive_call(&server, stream, call, commit[:])
        testing.expect(t, call.done && call.committed == !expired)
        bytes, read_err := os.read_entire_file(target, context.temp_allocator)
        testing.expect(t, read_err == nil && len(bytes) == 1 && bytes[0] == (1 if expired else 2))
        testing.expect(t, !os.exists(fmt.tprintf("%s/data", dir)))
    }
}

@(test)
job_interruption_is_local :: proc(t: ^testing.T) {
    for op in ([]Op{.Start, .Job_Wait, .Jobs, .Attach}) {
        testing.expect(t, replayable_job(op, JOB_ID+16))
    }
    testing.expect(t, !replayable_job(.Attach, JOB_ID+20))
    for op in ([]Op{.Job_Send, .Kill, .Run, .Tty, .Write}) {
        testing.expect(t, !replayable_job(op, JOB_ID+16))
    }
    call := Local_Call{replayable = true}
    local_failure(&call, "interrupted", interrupted = true)
    testing.expect(t, call.complete && call.output[2] == LOCAL_INTERRUPTED)
    relay_reply(&call, []byte{LOCAL_INTERRUPTED})
    testing.expect(t, call.complete && call.output[2] == byte(Op.Failure))
    call.replayable = false
    local_failure(&call, "interrupted", interrupted = true)
    testing.expect(t, call.complete && call.output[2] == byte(Op.Failure))
}
