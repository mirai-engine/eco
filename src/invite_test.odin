package eco

import "core:net"
import "core:testing"
import "core:time"

@(test)
invitation_codes :: proc(t: ^testing.T) {
    for text in ([]string{"labcdef2", " LABC-DEF2\n", "LaBc-Def2"}) {
        code, ok := parse_invite(text)
        testing.expect(t, ok && invite_text(code) == "LABC-DEF2" && valid_code(code))
    }
    for text in ([]string{"", "WABC-DEF0", "LBCIDEF2", "W1234567", "LAB-CDEF2", "LABCDEF22"}) {
        _, ok := parse_invite(text)
        testing.expect(t, !ok)
    }
    testing.expect(t, !valid_code({}) && !valid_code({0 = 'a', 1 = 'B'}))
}

@(test)
invitation_routes_and_deadlines :: proc(t: ^testing.T) {
    v := new_invite()
    peer := [32]byte{0 = 3}
    addr, _ := net.parse_endpoint("127.0.0.1:8443")
    other := addr
    other.port += 1
    testing.expect(t, !invite_route(&v, 2, addr, true))
    testing.expect(t, match_invite(&v, 2, peer, addr, true))
    testing.expect(t, invite_route(&v, 2, addr, true))
    testing.expect(t, !invite_route(&v, 2, other, true))
    // By way of the coordinator too, and only from there.
    testing.expect(t, invite_route(&v, 2, other, true, other) && !invite_route(&v, 2, other, false, other) && !invite_route(&v, 3, other, true, other))
    testing.expect(t, !invite_route(&v, 2, addr, false))
    testing.expect(t, !match_invite(&v, 3, peer, addr, true))
    v.matched = time.tick_add(time.tick_now(), -INVITE_MATCH)
    testing.expect(t, !invite_route(&v, 2, addr, true))
    testing.expect(t, match_invite(&v, 3, peer, other, true))
    v.started = time.tick_add(time.tick_now(), -INVITE_LIFE)
    testing.expect(t, !invite_route(&v, 3, other, true))
    testing.expect(t, !match_invite(&v, 3, peer, other, true))
    p := Pairing{active = true, completed = true, status = .Pending, started = time.tick_now(),
                 invited = true, invite_started = v.started}
    testing.expect(t, !pair_pending(&p))
    p.invited = false
    testing.expect(t, pair_pending(&p))
}
