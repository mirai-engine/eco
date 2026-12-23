package transport

import "core:encoding/endian"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

@(private) TEST_PORT :: 40123

// A router on loopback that speaks one protocol, or refuses, and counts what it is asked.
@(private)
Router :: struct {
    udp: Udp,
    pcp, natpmp: bool,
    external: [4]u8,
    seconds: u32,
    stop: bool,
    asked, released: int,
}

@(private)
router_run :: proc(r: ^Router) {
    buffer: [PACKET_BYTES]u8
    for !sync.atomic_load(&r.stop) {
        udp_wait(&r.udp, 0.02)
        for bytes, from in udp_receive(&r.udp, buffer[:]) {
            ip := r.external
            if len(bytes) == 60 && bytes[0] == 2 {
                if !r.pcp { continue }
                port, seconds := endian.unchecked_get_u16be(bytes[40:]), endian.unchecked_get_u32be(bytes[4:])
                sync.atomic_add(&r.released if seconds == 0 else &r.asked, 1)
                answer := pcp_request({kind = .IP4}, port, address_ip4(ip[0], ip[1], ip[2], ip[3], 5555), {}, r.seconds)
                answer[1] = 0x81
                copy(answer[24:36], bytes[24:36])
                udp_send(&r.udp, from, answer[:])
            } else if bytes[0] == 0 {
                if !r.natpmp { udp_send(&r.udp, from, []u8{0, bytes[1]+128, 0, 2}); continue }
                if len(bytes) == 2 { udp_send(&r.udp, from, []u8{0, 128, 0, 0, 0, 0, 0, 1, ip[0], ip[1], ip[2], ip[3]}); continue }
                seconds := endian.unchecked_get_u32be(bytes[8:])
                sync.atomic_add(&r.released if seconds == 0 else &r.asked, 1)
                answer: [16]u8
                answer[1] = 129
                copy(answer[8:], bytes[4:6])
                endian.unchecked_put_u16be(answer[10:], 6666)
                endian.unchecked_put_u32be(answer[12:], r.seconds)
                udp_send(&r.udp, from, answer[:])
            }
        }
    }
}

@(private)
mapping_wait :: proc(m: ^Port_Mapping) -> Port_Mapping_Status {
    for start := time.tick_now(); time.tick_since(start) < 3*time.Second; {
        if status := mapping_poll(m); status.phase != .Pending { return status }
        time.sleep(5*time.Millisecond)
    }
    return mapping_poll(m)
}

@(test)
a_port_is_mapped_renewed_and_given_back :: proc(t: ^testing.T) {
    Case :: struct { name: string, pcp, natpmp: bool, external: [4]u8, method: Port_Mapping_Method, port: int }
    for c in ([]Case{
        {"PCP", true, false, {8, 8, 4, 4}, .PCP, 5555},
        {"NAT-PMP", false, true, {8, 8, 4, 4}, .NAT_PMP, 6666},
        {"a router that refuses", false, false, {}, .None, 0},
        {"a second router behind", true, false, {10, 0, 0, 1}, .None, 0},
    }) {
        r := new(Router)
        defer free(r)
        r.pcp, r.natpmp, r.external, r.seconds = c.pcp, c.natpmp, c.external, 1
        testing.expect(t, udp_open(&r.udp, address_ip4(127, 0, 0, 1, 0)))
        worker := thread.create_and_start_with_poly_data(r, router_run)
        m: Port_Mapping
        testing.expect(t, mapping_start(&m, TEST_PORT, r.udp.address))
        status := mapping_wait(&m)
        testing.expect_value(t, status.method, c.method)
        if c.method != .None {
            ip := c.external
            testing.expectf(t, status.external == address_ip4(ip[0], ip[1], ip[2], ip[3], c.port), "%s: %v", c.name, status)
            asked := sync.atomic_load(&r.asked)
            time.sleep(700*time.Millisecond)
            testing.expectf(t, sync.atomic_load(&r.asked) > asked, "%s: the lease of a second is renewed", c.name)
        } else {
            testing.expectf(t, status.phase == .Unavailable, "%s: %v", c.name, status)
        }
        // In another network, here one with the same router: also when the last one had none to ask.
        asked := sync.atomic_load(&r.asked)
        mapping_restart(&m)
        status = mapping_wait(&m)
        testing.expect_value(t, status.method, c.method)
        testing.expect_value(t, status.phase, Port_Mapping_Phase.Mapped if c.method != .None else .Unavailable)
        if c.pcp || c.natpmp { testing.expectf(t, sync.atomic_load(&r.asked) > asked, "%s: it is asked anew", c.name) }
        mapping_close(&m)
        time.sleep(30*time.Millisecond)
        if c.pcp || c.natpmp { testing.expectf(t, sync.atomic_load(&r.released) > 0, "%s: it is given back", c.name) }
        sync.atomic_store(&r.stop, true)
        thread.join(worker)
        thread.destroy(worker)
        udp_close(&r.udp)
    }
}

@(test)
answers_of_a_router_that_do_not_match_are_ignored :: proc(t: ^testing.T) {
    nonce := [12]u8{0 = 9}
    good := pcp_request({}, 7, address_ip4(8, 8, 8, 8, 70), nonce, 60)
    good[1] = 0x81
    reply, ok := pcp_read(good[:], 7, nonce)
    testing.expect(t, ok && reply.external == address_ip4(8, 8, 8, 8, 70) && reply.seconds == 60)
    for at in ([]int{0, 1, 24, 36, 41}) {
        bad := good
        bad[at] ~= 0x40
        _, ok = pcp_read(bad[:], 7, nonce)
        testing.expectf(t, !ok, "byte %d matters", at)
    }
    _, ok = pcp_read(good[:56], 7, nonce)
    testing.expect(t, !ok)
    // A refusal too, and one of a router that speaks no PCP cannot.
    refusal := good
    refusal[3] = 2
    reply, ok = pcp_read(refusal[:], 7, nonce)
    testing.expect(t, ok && reply.seconds == 0)
    refusal[24] ~= 1
    _, ok = pcp_read(refusal[:], 7, nonce)
    testing.expect(t, !ok)
    _, ok = pcp_read([]u8{0, 0x81, 0, 1}, 7, nonce)
    testing.expect(t, !ok)
    mapped := [16]u8{1 = 129, 9 = 7, 11 = 70, 15 = 60}
    reply, ok = natpmp_read(mapped[:], 7)
    testing.expect(t, ok && reply.port == 70 && reply.seconds == 60)
    _, ok = natpmp_read(mapped[:], 8)
    testing.expect(t, !ok)
    _, ok = natpmp_read(mapped[:15], 7)
    testing.expect(t, !ok)
}

// NAT-PMP has nothing in an answer to know it by, so it counts from the router alone.
@(test)
a_mapping_comes_from_the_router_alone :: proc(t: ^testing.T) {
    router, stranger, udp: Udp
    testing.expect(t, udp_open(&router, address_ip4(127, 0, 0, 1, 0)) && udp_open(&stranger, address_ip4(127, 0, 0, 1, 0)) && udp_open(&udp, address_ip4(127, 0, 0, 1, 0)))
    defer { udp_close(&router); udp_close(&stranger); udp_close(&udp) }
    m := Port_Mapping{port = 7}
    for from in ([]^Udp{&stranger, &router}) {
        udp_send(from, udp.address, []u8{0, 128, 0, 0, 0, 0, 0, 1, 8, 8, 8, 8})
        udp_send(from, udp.address, []u8{1 = 129, 9 = 7, 11 = 70, 15 = 60})
        lease: Lease
        testing.expect_value(t, portmap_ask(&m, &udp, router.address, udp.address, &lease, .NAT_PMP), from == &router)
    }
}
