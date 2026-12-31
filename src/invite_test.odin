package eco

import "core:net"
import "core:testing"
import "core:strings"
import "core:time"

@(test)
invitation_codes :: proc(t: ^testing.T) {
    for text in ([]string{"labcdef2", " LABC-DEF2\n", "LaBc-Def2", "LAB-CDEF2", " la bc - de f2 \r\n", "labc def2"}) {
        code, ok := parse_invite(text)
        testing.expect(t, ok && invite_text(code) == "LABC-DEF2" && valid_code(code))
    }
    for text in ([]string{"", "WABC-DEF0", "LBCIDEF2", "W1234567", "LABCDEF", "LABCDEF22", "LABC_DEF2", "--------"}) {
        _, ok := parse_invite(text)
        testing.expect(t, !ok)
    }
    testing.expect(t, !valid_code({}) && !valid_code({0 = 'a', 1 = 'B'}))
}

// A computer that knows the code of v searches it.
@(private="file")
Searcher :: struct { find: [FIND_SIZE]byte, salt, scalar: [32]byte, sid: u64 }

@(private="file")
search_for :: proc(code: Invite_Code, sid: u64) -> (x: Searcher) {
    x.sid = sid
    random_bytes(x.salt[:])
    random_bytes(x.scalar[:])
    x.find = find_write(code, sid, &x.salt, &x.scalar)
    return
}

@(private="file")
asks :: proc(v: ^Invitation, x: ^Searcher, from: net.Endpoint, wan := false, hub := net.Endpoint{}) -> []byte {
    header, _ := parse_header(x.find[:])
    return invite_answer(v, filled(9), x.find[:], header, from, wan, hub)
}

@(test)
invitation_routes_and_deadlines :: proc(t: ^testing.T) {
    v := new_invite()
    addr, _ := net.parse_endpoint("127.0.0.1:8443")
    other := addr
    other.port += 1
    first, second := search_for(v.code, 2), search_for(v.code, 3)
    testing.expect(t, !invite_route(&v, 2, addr, false))
    found := asks(&v, &first, addr)
    peer, key, ok := found_read(found, first.find[:], &first.scalar)
    testing.expect(t, ok && peer == filled(9) && key == v.key)
    testing.expect(t, invite_route(&v, 2, addr, false) && !invite_route(&v, 2, other, false) && !invite_route(&v, 3, addr, false) && !invite_route(&v, 2, addr, true))
    // Its copies have the same answer. Nobody else has one meanwhile, nor does another guess.
    testing.expect(t, string(asks(&v, &first, addr)) == string(v.found[:]))
    testing.expect(t, asks(&v, &first, other) == nil && asks(&v, &second, addr) == nil)
    v.matched = time.tick_add(time.tick_now(), -INVITE_FIND)
    testing.expect(t, !invite_route(&v, 2, addr, false))
    testing.expect(t, asks(&v, &second, other) != nil && invite_route(&v, 3, other, false))

    // From outside only who the coordinator named, at its address or by way of the coordinator.
    v.matched = {}
    hub := addr
    hub.port += 2
    third := search_for(v.code, 4)
    testing.expect(t, asks(&v, &third, addr, true, hub) == nil)
    v.guest = {4, addr, time.tick_now()}
    testing.expect(t, asks(&v, &third, other, true, hub) == nil && asks(&v, &second, addr, true, hub) == nil)
    testing.expect(t, asks(&v, &third, hub, true, hub) != nil && asks(&v, &third, addr, true, hub) != nil)
    testing.expect(t, invite_route(&v, 4, addr, true, hub) && invite_route(&v, 4, hub, true, hub) && !invite_route(&v, 4, other, true, hub))
    v.guest.at = time.tick_add(time.tick_now(), -INVITE_MATCH)
    testing.expect(t, !invite_route(&v, 4, addr, true, hub))

    v.started = time.tick_add(time.tick_now(), -INVITE_LIFE)
    v.matched = {}
    testing.expect(t, asks(&v, &first, addr) == nil)
    p := Pairing{active = true, completed = true, status = .Pending, started = time.tick_now(),
                 invited = true, invite_started = v.started}
    testing.expect(t, !pair_pending(&p))
    p.invited = false
    testing.expect(t, pair_pending(&p))
}

// A coordinator gets the same name for a code from both ends, and another one has another.
@(test)
a_coordinator_does_not_learn_the_code :: proc(t: ^testing.T) {
    code, _ := parse_invite("ABCD-EFGH")
    other, _ := parse_invite("ABCD-EFGJ")
    start := time.tick_now()
    tag, ok := invite_tag(code, filled(1))
    took := time.tick_since(start)
    again, _ := invite_tag(code, filled(1))
    elsewhere, _ := invite_tag(code, filled(2))
    another, _ := invite_tag(other, filled(1))
    testing.expect(t, ok && tag != {} && tag == again && tag != elsewhere && tag != another)
    testing.expectf(t, took > 5*time.Millisecond, "%v", took) // of an attacker too, for each guess
}

@(test)
a_search_goes_to_every_network :: proc(t: ^testing.T) {
    lease :: proc(text: string, length: int) -> net.Lease {
        mask, _ := net.netmask_from_length(.IP4, length)
        return {address = net.parse_address(text), netmask = mask}
    }
    interfaces := []net.Network_Interface{
        {link = {state = {.Up, .Loopback}}, unicast = make([dynamic]net.Lease, context.temp_allocator)},
        {link = {state = {.Up}}, unicast = make([dynamic]net.Lease, context.temp_allocator)},
        {link = {state = {.Down}}, unicast = make([dynamic]net.Lease, context.temp_allocator)},
        {link = {state = {.Up}}, unicast = make([dynamic]net.Lease, context.temp_allocator)},
    }
    append(&interfaces[0].unicast, lease("127.0.0.1", 8))
    append(&interfaces[1].unicast, lease("192.168.1.7", 24), lease("192.168.1.9", 24), lease("10.0.2.15", 23), lease("fe80::1", 24))
    append(&interfaces[2].unicast, lease("172.16.0.4", 16))
    append(&interfaces[3].unicast, lease("100.64.0.4", 32))
    all := interface_broadcasts(interfaces)
    testing.expect(t, len(all) == 2 && all[0] == {192, 168, 1, 255} && all[1] == {10, 0, 3, 255})
    lan, _ := net.parse_endpoint("0.0.0.0:8443")
    expected := [?]string{"255.255.255.255:8443", "192.168.1.255:8443", "10.0.3.255:8443", "255.255.255.255:47000", "192.168.1.255:47000", "10.0.3.255:47000"}
    targets := search_targets(lan, 0, all)
    testing.expect_value(t, len(targets), len(expected))
    for to, i in targets { testing.expect_value(t, net.endpoint_to_string(to, context.temp_allocator), expected[i]) }
    targets = search_targets(lan, 47890, all)
    testing.expect(t, len(targets) == 3 && targets[2].port == 47890)
    lan, _ = net.parse_endpoint("127.0.0.1:8443")
    targets = search_targets(lan, 9000, all)
    testing.expect(t, len(targets) == 1 && targets[0] == {net.IP4_Address{127, 0, 0, 1}, 9000})
}

@(test)
discovery_diagnostics :: proc(t: ^testing.T) {
    local := discovery_error({attempted = true})
    testing.expect(t, strings.contains(local, "local UDP send failed") && !strings.contains(local, "no response"))
    silent := discovery_error({attempted = true, sent = true})
    testing.expect(t, strings.contains(silent, "no response") && strings.contains(silent, "eco pair HOST:PORT"))
    partial := discovery_error({attempted = true, sent = true, interfaces_failed = true})
    testing.expect(t, strings.contains(partial, "interface enumeration failed") && strings.contains(partial, "no response"))
    testing.expect(t, strings.contains(discovery_error({broadcast_failed = true}), "local UDP broadcast"))
    testing.expect(t, strings.contains(connect_failure(.Connect_Timeout, false), "local UDP send failed"))
}
