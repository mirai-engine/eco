package eco

import "core:crypto/ecdh"
import "core:crypto/noise"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import "deps:blake3"

@(test)
relay_control_is_separate :: proc(t: ^testing.T) {
    data: [HEADER_SIZE+1]byte
    for i in 0..<256 {
        kind := Packet_Kind(i)
        write_header(data[:], kind, 7, 0)
        _, control := parse_header(data[:], true)
        _, session := parse_header(data[:])
        testing.expect(t, control == (kind >= .Hub_Start && kind <= .Hub_Route))
        testing.expect(t, session == (kind >= .Hello && kind <= .Desktop_IDR))
        testing.expect(t, !control || !session)
    }
    write_header(data[:], .Hub_Start, 0, 0)
    _, valid := parse_header(data[:], true)
    testing.expect(t, !valid)
}

@(test)
relay_terminal_requests :: proc(t: ^testing.T) {
    for i in 0..<256 {
        op := Op(i)
        terminal := op == .Ping || op == .Run || op == .Tty || op == .Start || op == .Attach ||
                    op == .Jobs || op == .Kill || op == .Snapshot || op == .Job_Send || op == .Job_Wait
        testing.expect(t, relay_allows([]byte{byte(i)}) == terminal)
        long := []byte{byte(Op.Command_Spec), byte(i), 0, 8, 0, 0}
        testing.expect(t, relay_allows(long) == (op == .Run || op == .Tty || op == .Start))
        testing.expect(t, !relay_allows(long[:5]))
    }
    testing.expect(t, !relay_allows(nil))
}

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

@(test)
relay_admission_expiry :: proc(t: ^testing.T) {
    dir, err := os.make_directory_temp("", "eco-hub-*", context.temp_allocator)
    testing.expect(t, err == nil)
    defer _ = os.remove_all(dir)
    hub := new(Relay_Hub)
    defer free(hub)
    hub.clients = fmt.tprintf("%s/peers", dir)
    client, server: [32]byte = 1, 2
    testing.expect(t, trust_put(hub.clients, trust_entry(client[:], "client"), false))
    host := trust_entry(server[:], "server")
    testing.expect(t, trust_put(hub.clients, host, false))
    for &slot, i in hub.slots[:4] {
        slot.peer, slot.target, slot.sid = client, server, u64(i+1)
        slot.link.id, slot.link.verified, slot.link.seen = slot.sid, i != 1, time.tick_now()
        if i == 2 { slot.sid, slot.target = 0, {} }
        age := [4]int{0, 6, 46, 91}
        slot.link.seen = time.tick_add(slot.link.seen, -time.Duration(age[i])*time.Second)
    }
    relay_expire(hub)
    for &slot, i in hub.slots[:4] { testing.expect(t, (slot.link.id != 0) == (i == 0)) }
    host.revoked = true
    testing.expect(t, trust_put(hub.clients, host, false))
    hub.checked = {}
    relay_expire(hub)
    testing.expect(t, hub.slots[0].link.id == 0)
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
keepalives_cover_rotated_links :: proc(t: ^testing.T) {
    current, rotated, idle, closing: Link
    stream: Stream
    current.streams[0] = &stream
    rotated.streams[0] = &stream
    closing.streams[0] = &stream
    closing.closing = true
    now := time.tick_now()
    bridge := Bridge{link = &current, keepalive = now}
    bridge.links[0], bridge.links[1], bridge.links[2], bridge.links[3] = &current, &rotated, &idle, &closing

    tick_keepalives(&bridge, time.tick_add(now, 24*time.Second))
    testing.expect_value(t, rotated.send_number, u64(0))
    tick_keepalives(&bridge, time.tick_add(now, 25*time.Second))
    testing.expect_value(t, current.send_number, u64(1))
    testing.expect_value(t, rotated.send_number, u64(1))
    testing.expect_value(t, idle.send_number, u64(0))
    testing.expect_value(t, closing.send_number, u64(0))

    bridge.link = nil
    current.streams[0] = nil
    tick_keepalives(&bridge, time.tick_add(now, 50*time.Second))
    testing.expect_value(t, current.send_number, u64(1))
    testing.expect_value(t, rotated.send_number, u64(2))
}

@(test)
replay_window_tests :: proc(t: ^testing.T) {
    window: Replay
    testing.expect(t, !replay_allowed(&window, 0))
    testing.expect(t, !replay_allowed(&window, RECORD_LIMIT))
    testing.expect(t, replay_allowed(&window, 3))
    replay_commit(&window, 3)
    testing.expect(t, !replay_allowed(&window, 3))
    testing.expect(t, replay_allowed(&window, 2))
    replay_commit(&window, 2)
    replay_commit(&window, REPLAY_WINDOW+3)
    testing.expect(t, !replay_allowed(&window, 3))
    testing.expect(t, replay_allowed(&window, 4))
    testing.expect(t, !replay_allowed(&window, REPLAY_WINDOW+3))
}

@(test)
record_auth_and_order_tests :: proc(t: ^testing.T) {
    client, server: ecdh.Private_Key
    defer ecdh.private_key_clear(&client)
    defer ecdh.private_key_clear(&server)
    testing.expect(t, ecdh.private_key_generate(&client, .X25519))
    testing.expect(t, ecdh.private_key_generate(&server, .X25519))
    peer: ecdh.Public_Key
    ecdh.public_key_set_priv(&peer, &server)
    initiator, responder: noise.Handshake_State
    defer noise.handshake_reset(&initiator)
    defer noise.handshake_reset(&responder)
    prologue := []byte{0x45, 0x43, 0x4f, 0x32}
    testing.expect_value(t, noise.handshake_init(&initiator, true, prologue, &client, &peer, NOISE_SUITE), .Ok)
    testing.expect_value(t, noise.handshake_init(&responder, false, prologue, &server, nil, NOISE_SUITE), .Ok)
    handshake: [128]byte
    payload: [1]byte
    hello, pending := noise.handshake_write_message(&initiator, []byte{0}, handshake[:])
    testing.expect_value(t, pending, .Handshake_Pending)
    _, accepted := noise.handshake_read_message(&responder, hello, payload[:])
    testing.expect_value(t, accepted, .Handshake_Pending)
    welcome, completed := noise.handshake_write_message(&responder, payload[:], handshake[:])
    testing.expect_value(t, completed, .Handshake_Complete)
    _, complete := noise.handshake_read_message(&initiator, welcome, payload[:])
    testing.expect_value(t, complete, .Handshake_Complete)
    outgoing, incoming: Link
    defer reset_link(&outgoing)
    defer reset_link(&incoming)
    outgoing.id = 39
    testing.expect_value(t, noise.handshake_split(&initiator, &outgoing.cipher), .Ok)
    testing.expect_value(t, noise.handshake_split(&responder, &incoming.cipher), .Ok)

    send_first, send_second, dst: [MAX_PACKET]byte
    first := seal(&outgoing, .Data, []byte{1}, send_first[:])
    second := seal(&outgoing, .Data, []byte{2}, send_second[:])
    h2, ok := parse_header(second)
    testing.expect(t, ok)
    testing.expect_value(t, h2.id, u64(39))
    second[len(second)-1] = second[len(second)-1] ~ 1
    _, valid := unseal(&incoming, h2, second, dst[:])
    testing.expect(t, !valid)
    second[len(second)-1] = second[len(second)-1] ~ 1
    contents: []byte
    contents, valid = unseal(&incoming, h2, second, dst[:])
    testing.expect(t, valid && len(contents) == 1 && contents[0] == 2)
    h1, parsed := parse_header(first)
    testing.expect(t, parsed)
    contents, valid = unseal(&incoming, h1, first, dst[:])
    testing.expect(t, valid && len(contents) == 1 && contents[0] == 1)
    _, valid = unseal(&incoming, h1, first, dst[:])
    testing.expect(t, !valid)
}

@(test)
identity_comparison_test :: proc(t: ^testing.T) {
    a, b: ecdh.Private_Key
    defer ecdh.private_key_clear(&a)
    defer ecdh.private_key_clear(&b)
    testing.expect(t, ecdh.private_key_generate(&a, .X25519))
    testing.expect(t, ecdh.private_key_generate(&b, .X25519))
    p, q: ecdh.Public_Key
    ecdh.public_key_set_priv(&p, &a)
    ecdh.public_key_set_priv(&q, &b)
    p_bytes, q_bytes: [32]byte
    ecdh.public_key_bytes(&p, p_bytes[:])
    ecdh.public_key_bytes(&q, q_bytes[:])
    testing.expect(t, p_bytes != q_bytes)
    testing.expect(t, !ecdh.public_key_equal(&p, &q))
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
    for expired, i in ([2]bool{true, false}) {
        if !testing.expect(t, os.write_entire_file(target, []byte{1}) == nil) { return }
        stream := new_stream(&link, u32(i+1))
        if !testing.expect(t, stream != nil) { return }
        defer free_stream(&link.streams[0])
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
pcp_reply_requires_matching_udp_lease :: proc(t: ^testing.T) {
    lease := Map_Lease{nonce = {0 = 1, 1 = 2, 2 = 3}}
    buf: [60]byte
    packet := map_request(&buf, &lease, {10,0,0,2}, 8443, 3600)
    packet[1], packet[42], packet[43] = 0x81, 0x12, 0x34
    packet[56], packet[58], packet[59] = 192, 2, 1
    for n in 0..<len(packet) {
        testing.expect(t, map_reply(packet[:n], &lease, 8443) == .Ignore)
    }
    for i in ([]int{0, 1, 24, 35, 36, 40, 41, 44, 55}) {
        packet[i] ~= 1
        testing.expect(t, map_reply(packet, &lease, 8443) == .Ignore)
        packet[i] ~= 1
    }
    testing.expect(t, lease.seconds == 0)
    testing.expect(t, map_reply(packet, &lease, 8443) == .Granted)
    testing.expect(t, lease.seconds == 3600 && lease.external.port == 0x1234)
    testing.expect(t, lease.external.address.(net.IP4_Address) == net.IP4_Address{192,0,2,1})
}

@(test)
nat_pmp_out_of_order_replies :: proc(t: ^testing.T) {
    lease := Map_Lease{method = .NAT_PMP}
    stale := []byte{0,129,0,1,0,0,0,0}
    mapping := []byte{0,129,0,0,0,0,0,0,0,42,0,99,0,0,0,60}
    address := []byte{0,128,0,0,0,0,0,0,192,0,2,1}
    testing.expect(t, map_reply(mapping, &lease, 41) == .Ignore && lease.seconds == 0)
    testing.expect(t, map_reply(mapping, &lease, 42) == .Ignore)
    testing.expect(t, map_reply(stale, &lease, 42) == .Ignore)
    testing.expect(t, map_reply(address, &lease, 42) == .Granted)
    testing.expect(t, lease.seconds == 60 && lease.external.port == 99)
    port: [2]byte
    testing.expect(t, mapped_candidate(lease.external, port[:]).port == 0)
    put_u16(port[:], 99)
    testing.expect(t, mapped_candidate(lease.external, port[:]).port == 0)
    put_u16(port[:], 100)
    alt := mapped_candidate(lease.external, port[:])
    testing.expect(t, alt.port == 100 && alt.address.(net.IP4_Address) == net.IP4_Address{192,0,2,1})
}
