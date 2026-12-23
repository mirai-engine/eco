package transport

import "core:testing"
import "core:time"

// An endpoint on a socket, with a clock.
@(private)
Node :: struct {
    udp: Udp,
    endpoint: Endpoint,
    key: Key_Pair,
    start: time.Tick,
}

@(private)
node_init :: proc(n: ^Node, bind: Address, desc := Endpoint_Desc{}) -> bool {
    if !udp_open(&n.udp, bind) { return false }
    n.key, n.start = key_pair(), time.tick_now()
    d := desc
    d.transport, d.identity, d.protocol = udp_transport(&n.udp), n.key, "test 1"
    d.authorize = {nil, proc(data: rawptr, peer: Key, claim: []u8) -> bool { return true }}
    return endpoint_init(&n.endpoint, d)
}

@(private)
node_destroy :: proc(n: ^Node) {
    endpoint_destroy(&n.endpoint)
    udp_close(&n.udp)
}

@(private)
node_update :: proc(n: ^Node) -> []Event {
    return endpoint_update(&n.endpoint, time.duration_seconds(time.tick_since(n.start)))
}

// Updates the nodes until one reports an event of this kind.
@(private)
nodes_wait :: proc(nodes: []^Node, at: int, kind: Event_Kind) -> (event: Event, ok: bool) {
    for start := time.tick_now(); time.tick_since(start) < 5*time.Second; {
        for n, i in nodes {
            for found in node_update(n) { if i == at && found.kind == kind { event, ok = found, true } }
            if ok { return }
        }
        time.sleep(100*time.Microsecond)
    }
    return
}

// One dual-stack socket takes peers of both families, each by its own address, and a coordinator
// introduces them over real sockets.
@(test)
sockets_carry_connections_and_introductions_over_ipv4_and_ipv6 :: proc(t: ^testing.T) {
    coordinator, four, six := new(Node), new(Node), new(Node)
    nodes := []^Node{coordinator, four, six}
    defer for n in nodes { node_destroy(n); free(n) }
    loop6 := Address{kind = .IP6, ip = {15 = 1}}
    testing.expect(t, node_init(coordinator, address_any6(0), {coordinator = true}))
    testing.expect(t, node_init(four, address_any6(0)) && node_init(six, loop6))
    port := int(coordinator.udp.address.port)
    to4, _ := endpoint_connect(&four.endpoint, {peer = coordinator.key.public, addresses = {address_ip4(127, 0, 0, 1, port)}})
    _, ok := nodes_wait(nodes, 1, .Connected)
    testing.expect(t, ok, "over IPv4")
    loop6.port = u16(port)
    to6, _ := endpoint_connect(&six.endpoint, {peer = coordinator.key.public, addresses = {loop6}})
    _, ok = nodes_wait(nodes, 2, .Connected)
    testing.expect(t, ok, "over IPv6")
    s4, _ := connection_stats(&four.endpoint, to4)
    s6, _ := connection_stats(&six.endpoint, to6)
    testing.expect_value(t, s4.observed, address_ip4(127, 0, 0, 1, int(four.udp.address.port)))
    testing.expect_value(t, s6.observed, six.udp.address)

    // The coordinator sees one by IPv4 alone, which the other's socket does not reach.
    loop6.port = four.udp.address.port
    testing.expect_value(t, connection_advertise(&four.endpoint, to4, {loop6}), Error.None)
    for _ in 0..<20 { for n in nodes { node_update(n) }; time.sleep(time.Millisecond) }
    endpoint_connect(&six.endpoint, {peer = four.key.public, coordinator = to6})
    event: Event
    event, ok = nodes_wait(nodes, 1, .Connected)
    testing.expect(t, ok && event.peer == six.key.public, "introduced over IPv6")
}

@(test)
a_socket_has_room_for_a_bulk_transfer :: proc(t: ^testing.T) {
    a, b: Udp
    testing.expect(t, udp_open(&a, address_ip4(127, 0, 0, 1, 0)) && udp_open(&b, address_ip4(127, 0, 0, 1, 0)))
    defer udp_close(&a)
    defer udp_close(&b)
    bytes: [PACKET_BYTES]u8
    batch: [100]Datagram
    // One to nowhere among them does not stop the rest.
    for &datagram in batch { datagram = {b.address, bytes[:]} }
    batch[3].address = {}
    udp_send_batch(&a, batch[:])
    got := 0
    buffers: [100][PACKET_BYTES]u8
    for start := time.tick_now(); got < 99 && time.tick_since(start) < time.Second; {
        into: [100]Datagram
        for &datagram, i in into { datagram.bytes = buffers[i][:] }
        got += udp_receive_batch(&b, into[:])
    }
    testing.expect_value(t, got, 99)
}

@(test)
a_wait_ends_with_a_datagram_a_wake_or_its_time :: proc(t: ^testing.T) {
    a, b: Udp
    testing.expect(t, udp_open(&a, address_ip4(127, 0, 0, 1, 0)) && udp_open(&b, address_ip4(127, 0, 0, 1, 0)))
    defer udp_close(&a)
    defer udp_close(&b)
    waited :: proc(u: ^Udp, seconds: f64) -> f64 {
        start := time.tick_now()
        udp_wait(u, seconds)
        return time.duration_seconds(time.tick_since(start))
    }
    testing.expect(t, waited(&a, 0.03) >= 0.029)
    udp_wake(&a)
    testing.expect(t, waited(&a, 5) < 1)
    testing.expect(t, waited(&a, 0.03) >= 0.029, "one wake ends one wait")
    udp_send(&b, a.address, []u8{1})
    testing.expect(t, waited(&a, 5) < 1)
}

// The conditions act on both directions of a socket, and what it holds goes when it is destroyed.
@(test)
a_conditioner_makes_a_socket_a_distant_one :: proc(t: ^testing.T) {
    a, b: Udp
    testing.expect(t, udp_open(&a, address_ip4(127, 0, 0, 1, 0)) && udp_open(&b, address_ip4(127, 0, 0, 1, 0)))
    defer udp_close(&a)
    defer udp_close(&b)
    c: Conditioner
    conditioner_init(&c, udp_transport(&a), {latency = 0.03})
    far := conditioner_transport(&c)
    buffer: [100]u8
    one := [1]Datagram{{b.address, []u8{1}}}
    start := time.tick_now()
    far.send(far.data, one[:])
    udp_send(&b, a.address, []u8{2})
    arrived: [2]f64
    since :: proc(start: time.Tick) -> f64 { return time.duration_seconds(time.tick_since(start)) }
    for (arrived[0] == 0 || arrived[1] == 0) && since(start) < 2 {
        one[0].bytes = buffer[:]
        if far.receive(far.data, one[:]) == 1 { arrived[0] = since(start) }
        if _, _, ok := udp_receive(&b, buffer[:]); ok { arrived[1] = since(start) }
    }
    testing.expectf(t, min(arrived[0], arrived[1]) >= 0.029 && max(arrived[0], arrived[1]) < 0.5, "%v", arrived)
    one = {{b.address, []u8{3}}}
    far.send(far.data, one[:])
    conditioner_destroy(&c)
    udp_wait(&b, 1)
    _, _, ok := udp_receive(&b, buffer[:])
    testing.expect(t, ok, "the last datagram goes")
}
