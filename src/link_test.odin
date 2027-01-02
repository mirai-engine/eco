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
    refused := bit_set[Op; u64]{.Desktop_Stream, .Desktop_Capture}
    inner := bit_set[Op; u64]{.Upload, .Commit, .Cancel, .Touch, .Input, .Input_End, .Resize, .Session, .Command_Spec, .Arguments, .Stdout,
        .Stderr, .Entry, .Info, .Digest, .Done, .Failure, .Ready, .Output_End, .Route}
    for op in Op { if op not_in inner { testing.expectf(t, relay_allows(op) == (op not_in refused), "%v", op) } }
    for op in ([]Op{.Read, .Write, .Tcp, .Udp}) { testing.expect(t, relay_allows(op, 10 << 20)) }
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

@(test)
server_advertise_candidates :: proc(t: ^testing.T) {
    lease :: proc(text: string) -> net.Lease {
        mask, _ := net.netmask_from_length(.IP4, 24)
        return {address = net.parse_address(text), netmask = mask}
    }
    interfaces := []net.Network_Interface{
        {link = {state = {.Up, .Loopback}}, unicast = make([dynamic]net.Lease, context.temp_allocator)},
        {link = {state = {.Down}}, unicast = make([dynamic]net.Lease, context.temp_allocator)},
        {link = {state = {.Up}}, unicast = make([dynamic]net.Lease, context.temp_allocator)},
        {link = {state = {.Up}}, unicast = make([dynamic]net.Lease, context.temp_allocator)},
    }
    append(&interfaces[0].unicast, lease("127.0.0.1"))
    append(&interfaces[1].unicast, lease("10.9.0.1"))
    // Many Docker/bridge interfaces before the primary LAN IP and Tailscale CGNAT.
    append(&interfaces[2].unicast,
        lease("172.17.0.1"), lease("172.18.0.1"), lease("172.19.0.1"),
        lease("172.20.0.1"), lease("172.21.0.1"), lease("172.22.0.1"),
        lease("192.168.1.78"), lease("100.64.1.2"), lease("169.254.1.1"),
        lease("8.8.8.8"), lease("fe80::1"),
    )
    append(&interfaces[3].unicast, lease("10.0.0.5"), lease("172.32.0.1"), lease("100.63.0.1"), lease("100.128.0.1"))

    any, _ := net.parse_endpoint("0.0.0.0:8443")
    mapped := tp.address_ip4(203, 0, 113, 5, 18443)
    primary := tp.address_ip4(192, 168, 1, 78, 8443)

    // Mapped external port + default-route local IP first, capped at tp.ADDRESSES (6).
    got, n := collect_advertise_addresses(any, mapped, true, primary, interfaces)
    testing.expect_value(t, n, tp.ADDRESSES)
    testing.expect_value(t, got[0], mapped)
    testing.expect_value(t, got[1], primary)
    testing.expect_value(t, got[2], tp.address_ip4(172, 17, 0, 1, 8443))
    testing.expect_value(t, got[5], tp.address_ip4(172, 20, 0, 1, 8443))

    // Without mapped port, default-route IP is slot 0 and CGNAT/RFC1918 boundaries are enforced.
    small := []net.Network_Interface{
        {link = {state = {.Up}}, unicast = make([dynamic]net.Lease, context.temp_allocator)},
    }
    append(&small[0].unicast,
        lease("100.64.1.2"), lease("192.168.1.78"), lease("10.0.0.5"),
        lease("172.16.0.1"), lease("172.31.255.1"), lease("172.32.0.1"),
        lease("100.63.255.255"), lease("100.128.0.1"), lease("169.254.1.2"),
    )
    got, n = collect_advertise_addresses(any, {}, true, primary, small)
    testing.expect_value(t, n, 5)
    testing.expect_value(t, got[0], primary)
    testing.expect_value(t, got[1], tp.address_ip4(100, 64, 1, 2, 8443))
    testing.expect_value(t, got[2], tp.address_ip4(10, 0, 0, 5, 8443))
    testing.expect_value(t, got[3], tp.address_ip4(172, 16, 0, 1, 8443))
    testing.expect_value(t, got[4], tp.address_ip4(172, 31, 255, 1, 8443))

    // Specific private or CGNAT bind advertises only that IP (plus mapped if present).
    specific_lan, _ := net.parse_endpoint("192.168.1.78:8443")
    got, n = collect_advertise_addresses(specific_lan, mapped, true, {}, interfaces)
    testing.expect_value(t, n, 2)
    testing.expect_value(t, got[0], mapped)
    testing.expect_value(t, got[1], primary)

    specific_ts, _ := net.parse_endpoint("100.80.1.2:8443")
    got, n = collect_advertise_addresses(specific_ts, {}, true, {}, interfaces)
    testing.expect_value(t, n, 1)
    testing.expect_value(t, got[0], tp.address_ip4(100, 80, 1, 2, 8443))

    // Specific public IP, loopback, IPv6, and ECO_LAN=0 must NOT advertise LAN addresses.
    for addr in ([]string{"127.0.0.1:8443", "127.0.1.1:8443", "203.0.113.9:8443", "[::]:8443"}) {
        ep, ok := net.parse_endpoint(addr)
        testing.expect(t, ok)
        got, n = collect_advertise_addresses(ep, {}, true, primary, interfaces)
        testing.expect_value(t, n, 0)
        got, n = collect_advertise_addresses(ep, mapped, true, primary, interfaces)
        testing.expect_value(t, n, 1)
        testing.expect_value(t, got[0], mapped)
    }
    got, n = collect_advertise_addresses(any, {}, false, primary, interfaces)
    testing.expect_value(t, n, 0)
    got, n = collect_advertise_addresses(any, mapped, false, primary, interfaces)
    testing.expect_value(t, n, 1)
    testing.expect_value(t, got[0], mapped)
    got, n = collect_advertise_addresses(specific_lan, {}, false, primary, interfaces)
    testing.expect_value(t, n, 0)
}

@(test)
lan_broadcast_targets_and_delay :: proc(t: ^testing.T) {
    testing.expect_value(t, LAN_BROADCAST_DELAY, 200*time.Millisecond)
    buf: [LAN_BROADCASTS_MAX+1]tp.Address
    testing.expect_value(t, len(lan_broadcast_targets(0, {{192, 168, 1, 255}}, &buf)), 0)

    none := lan_broadcast_targets(8443, nil, &buf)
    testing.expect_value(t, len(none), 1)
    testing.expect_value(t, none[0], tp.address_ip4(255, 255, 255, 255, 8443))

    subnets := []net.IP4_Address{{192, 168, 1, 255}, {255, 255, 255, 255}, {10, 0, 3, 255}, {192, 168, 1, 255}}
    targets := lan_broadcast_targets(8443, subnets, &buf)
    testing.expect_value(t, len(targets), 3)
    testing.expect_value(t, targets[0], tp.address_ip4(255, 255, 255, 255, 8443))
    testing.expect_value(t, targets[1], tp.address_ip4(192, 168, 1, 255, 8443))
    testing.expect_value(t, targets[2], tp.address_ip4(10, 0, 3, 255, 8443))
}

// Coordinator-assisted initial direct connect and RELAY_UPGRADE both land cleanly on the listener's
// n.udp (INSIDE) socket when direct traffic to n.outside is blocked.
@(test)
coordinator_connect_and_relay_upgrade_to_inside_socket :: proc(t: ^testing.T) {
    allow_all :: proc(data: rawptr, peer: tp.Key, claim: []u8) -> bool { return true }
    local := net.Endpoint{address = net.IP4_Loopback}

    for upgrade in ([2]bool{false, true}) {
        hub_key, srv_key, cli_key := tp.key_pair(), tp.key_pair(), tp.key_pair()
        hub, srv, cli := new(Net), new(Net), new(Net)
        defer { net_close(hub); free(hub); net_close(srv); free(srv); net_close(cli); free(cli) }

        if !testing.expect(t, net_open(hub, local, {identity = hub_key, authorize = {nil, allow_all}, coordinator = true, relay = {enabled = true}})) { return }
        if !testing.expect(t, net_open(srv, local, {identity = srv_key, authorize = {nil, allow_all}})) { return }
        srv.outside_fd = socket_open(&srv.outside, local)
        if !testing.expect(t, srv.outside_fd >= 0) { return }
        if !testing.expect(t, net_open(cli, local, {identity = cli_key})) { return }

        // Block direct packets between client and server's outside socket (simulating NAT blocking outside),
        // while allowing hub <-> outside and client <-> srv.udp (INSIDE).
        Filter :: struct {
            srv: ^Net,
            block_peer: tp.Address,
            outside_to_peer: int,
            inside_to_peer: int,
        }
        filter := Filter{srv = srv, block_peer = cli.udp.address}
        srv.endpoint.desc.transport = {&filter, proc(data: rawptr, batch: []tp.Datagram) {
            f := cast(^Filter)data
            for d in batch {
                if d.address.ip == f.block_peer.ip && d.address.port == f.block_peer.port {
                    if net_inside(d.address) { f.inside_to_peer += 1 }
                    else { f.outside_to_peer += 1 }
                }
            }
            net_send(f.srv, batch)
        }, proc(data: rawptr, batch: []tp.Datagram) -> int {
            f := cast(^Filter)data
            count := net_receive(f.srv, batch)
            kept := 0
            for d in batch[:count] {
                // Drop direct packets arriving on srv.outside (zone == 0) from the client.
                if !net_inside(d.address) && d.address == f.block_peer { continue }
                batch[kept] = d
                kept += 1
            }
            return kept
        }}

        now := 1.0
        srv_hub, err1 := tp.endpoint_connect(&srv.endpoint, {peer = hub_key.public, addresses = {hub.udp.address}})
        cli_hub, err2 := tp.endpoint_connect(&cli.endpoint, {peer = hub_key.public, addresses = {hub.udp.address}})
        if !testing.expect(t, err1 == nil && err2 == nil) { return }

        srv_hub_ok, cli_hub_ok := false, false
        srv_conn, cli_conn: tp.Connection
        srv_got, cli_got: string

        step := proc(now: ^f64, hub, srv, cli: ^Net, srv_hub, cli_hub: tp.Connection,
                     srv_hub_ok, cli_hub_ok: ^bool, srv_conn, cli_conn: ^tp.Connection,
                     srv_got, cli_got: ^string) {
            now^ += 0.02
            _ = tp.endpoint_update(&hub.endpoint, now^)
            for ev in tp.endpoint_update(&srv.endpoint, now^) {
                #partial switch ev.kind {
                case .Connected:
                    if ev.connection == srv_hub { srv_hub_ok^ = true }
                    else { srv_conn^ = ev.connection }
                case .Message:
                    if ev.connection == srv_conn^ { srv_got^ = strings.clone(string(ev.data), context.temp_allocator) }
                }
            }
            for ev in tp.endpoint_update(&cli.endpoint, now^) {
                #partial switch ev.kind {
                case .Connected:
                    if ev.connection == cli_hub { cli_hub_ok^ = true }
                    else if ev.connection == cli_conn^ {}
                case .Message:
                    if ev.connection == cli_conn^ { cli_got^ = strings.clone(string(ev.data), context.temp_allocator) }
                }
            }
            time.sleep(2*time.Millisecond)
        }

        for _ in 0..<200 {
            if srv_hub_ok && cli_hub_ok { break }
            step(&now, hub, srv, cli, srv_hub, cli_hub, &srv_hub_ok, &cli_hub_ok, &srv_conn, &cli_conn, &srv_got, &cli_got)
        }
        if !testing.expect(t, srv_hub_ok && cli_hub_ok) { return }

        if upgrade {
            // Start with no advertised LAN address so initial connect lands on .Relay.
            testing.expect_value(t, tp.connection_advertise(&srv.endpoint, srv_hub, nil), tp.Error.None)
        } else {
            // Advertise listener's n.udp address right away.
            testing.expect_value(t, tp.connection_advertise(&srv.endpoint, srv_hub, {srv.udp.address}), tp.Error.None)
        }
        for _ in 0..<20 {
            step(&now, hub, srv, cli, srv_hub, cli_hub, &srv_hub_ok, &cli_hub_ok, &srv_conn, &cli_conn, &srv_got, &cli_got)
        }

        cli_conn_id, err3 := tp.endpoint_connect(&cli.endpoint, {peer = srv_key.public, coordinator = cli_hub})
        cli_conn = cli_conn_id
        if !testing.expect(t, err3 == nil) { return }

        for _ in 0..<300 {
            if srv_conn != 0 {
                if cs, ok := tp.connection_stats(&cli.endpoint, cli_conn); ok && cs.packets_received > 0 { break }
            }
            step(&now, hub, srv, cli, srv_hub, cli_hub, &srv_hub_ok, &cli_hub_ok, &srv_conn, &cli_conn, &srv_got, &cli_got)
        }
        if !testing.expect(t, srv_conn != 0) { return }

        if upgrade {
            cs, ok1 := tp.connection_stats(&cli.endpoint, cli_conn)
            ss, ok2 := tp.connection_stats(&srv.endpoint, srv_conn)
            testing.expect(t, ok1 && ok2 && cs.relayed && ss.relayed, "starts on relay before LAN address is advertised")

            // Verify traffic flows over relay.
            _ = tp.message_send(&cli.endpoint, cli_conn, 0, transmute([]u8)string("via-relay"))
            for _ in 0..<100 {
                if srv_got == "via-relay" { break }
                step(&now, hub, srv, cli, srv_hub, cli_hub, &srv_hub_ok, &cli_hub_ok, &srv_conn, &cli_conn, &srv_got, &cli_got)
            }
            testing.expect_value(t, srv_got, "via-relay")

            // Now advertise n.udp (e.g. after DHCP renewal) and wait for RELAY_UPGRADE onto INSIDE.
            testing.expect_value(t, tp.connection_advertise(&srv.endpoint, srv_hub, {srv.udp.address}), tp.Error.None)
            for _ in 0..<400 {
                cs, _ = tp.connection_stats(&cli.endpoint, cli_conn)
                ss, _ = tp.connection_stats(&srv.endpoint, srv_conn)
                if !cs.relayed && !ss.relayed { break }
                step(&now, hub, srv, cli, srv_hub, cli_hub, &srv_hub_ok, &cli_hub_ok, &srv_conn, &cli_conn, &srv_got, &cli_got)
            }
        }

        cs, ok1 := tp.connection_stats(&cli.endpoint, cli_conn)
        ss, ok2 := tp.connection_stats(&srv.endpoint, srv_conn)
        testing.expect(t, ok1 && ok2 && !cs.relayed && !ss.relayed, "migrated to direct udp")
        testing.expect_value(t, cs.address, srv.udp.address)
        testing.expect_value(t, ss.address.zone, u32(INSIDE))

        // Post-connect / post-upgrade messages flow strictly over n.udp (INSIDE), without relaying.
        relayed_before := hub.endpoint.stats.relayed
        inside_before := filter.inside_to_peer
        outside_before := filter.outside_to_peer
        srv_got, cli_got = "", ""
        _ = tp.message_send(&cli.endpoint, cli_conn, 0, transmute([]u8)string("direct-ping"))
        for _ in 0..<100 {
            if srv_got == "direct-ping" { break }
            step(&now, hub, srv, cli, srv_hub, cli_hub, &srv_hub_ok, &cli_hub_ok, &srv_conn, &cli_conn, &srv_got, &cli_got)
        }
        _ = tp.message_send(&srv.endpoint, srv_conn, 0, transmute([]u8)string("direct-pong"))
        for _ in 0..<100 {
            if cli_got == "direct-pong" { break }
            step(&now, hub, srv, cli, srv_hub, cli_hub, &srv_hub_ok, &cli_hub_ok, &srv_conn, &cli_conn, &srv_got, &cli_got)
        }
        testing.expect_value(t, srv_got, "direct-ping")
        testing.expect_value(t, cli_got, "direct-pong")
        testing.expect_value(t, hub.endpoint.stats.relayed, relayed_before)
        testing.expect(t, filter.inside_to_peer > inside_before)
        testing.expect_value(t, filter.outside_to_peer, outside_before)
    }
}
