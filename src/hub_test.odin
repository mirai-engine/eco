package eco

import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import tp "transport"

@(private="file")
open_hub :: proc() -> ^Relay_Hub {
    hub := new(Relay_Hub, context.temp_allocator)
    hub.peers = make([]Hub_Peer, 4, context.temp_allocator)
    hub.admissions.allocator, hub.vouched.allocator = context.temp_allocator, context.temp_allocator
    return hub
}

// Without a trust store everybody may come and vouch, each for so much. Who brings an invite still hears that
// it is over.
@(test)
the_coordinator_for_everybody :: proc(t: ^testing.T) {
    hub := open_hub()
    host, guest, stranger: [32]byte = 1, 2, 3
    voucher: [32]byte = 40
    claim: [33]byte
    claim[0] = CLAIM_VOUCHER
    copy(claim[1:], voucher[:])
    tag := voucher_tag(voucher[:])
    row: [ADMISSION_BYTES]byte
    copy(row[1:], tag[:])
    testing.expect(t, hub_admits(hub, host, nil) && !hub_admits(hub, guest, claim[:]))
    sponsor, other := Hub_Peer{id = 1, key = host}, Hub_Peer{id = 2, key = stranger}
    hub_admit(hub, &sponsor, row[:])
    testing.expect(t, hub_admits(hub, guest, claim[:]))
    // Whose it is does not change while that one repeats it.
    hub_admit(hub, &other, row[:])
    testing.expect_value(t, hub.admissions[{tag, false}].sponsor, host)
    // Used: the device goes on by its key, also with the old claim.
    row[0] = 1
    copy(row[1:], guest[:])
    hub_admit(hub, &sponsor, row[:])
    over := row
    over[0] = ADMISSION_OVER
    copy(over[1:], tag[:])
    hub_admit(hub, &other, over[:])
    testing.expect(t, hub_admitted(hub, tag, false), "only whose it is ends it")
    hub_admit(hub, &sponsor, over[:])
    testing.expect(t, hub_admits(hub, guest, claim[:]) && !hub_admits(hub, stranger, claim[:]))

    for i in 0..<ADMISSIONS_EACH+50 { put_u32(row[1:], u32(i+10)); hub_admit(hub, &other, row[:]) }
    testing.expect_value(t, len(hub.admissions), ADMISSIONS_EACH+1)
    again := other // by another connection of the same key
    put_u32(row[1:], 9)
    hub_admit(hub, &again, row[:])
    testing.expect_value(t, len(hub.admissions), ADMISSIONS_EACH+1)
    for _, &a in hub.admissions { if a.sponsor == stranger { a.ends = time.tick_now() } }
    hub.peers[0], hub.peers[1] = sponsor, other
    hub_match(hub, {sid = 5, host = host, began = time.tick_now()})
    hub_match(hub, {sid = 6, host = 77, began = time.tick_now()})
    hub_expire(hub)
    testing.expect(t, len(hub.admissions) == 1 && hub.vouched[stranger] == 0 && hub.vouched[host] == 1 && hub.peers[1].id == 2)
    testing.expect(t, hub.matches[0].sid == 5 && hub.matches[1].sid == 0, "it is for who is here")
    // It is over when who said it left.
    hub.peers[0], hub.checked = {}, {}
    hub_expire(hub)
    testing.expect(t, len(hub.admissions) == 0 && hub.matches[0].sid == 0)
}

// One computer has one pairing here, and it ends.
@(test)
pairings_that_pass_by_the_coordinator :: proc(t: ^testing.T) {
    hub := open_hub()
    a, _ := net.parse_endpoint("10.0.0.1:1000")
    b, _ := net.parse_endpoint("10.0.0.2:2000")
    hub_match(hub, {sid = 5, host = 1, ends = {a, b}, began = time.tick_now(), packets = 0})
    hub.matches[0].packets = 7
    hub_match(hub, {sid = 5, host = 1, ends = {a, b}, began = time.tick_now()})
    testing.expect(t, hub.matches[0].packets == 7, "asking again gives no more packets")
    hub_match(hub, {sid = 6, host = 1, ends = {a, b}, began = time.tick_now()})
    hub_match(hub, {sid = 7, host = 2, ends = {a, b}, began = time.tick_now()})
    testing.expect(t, hub.matches[0].packets == 7, "nor does another code")
    testing.expect(t, hub.matches[0].sid == 6 && hub.matches[1].sid == 7 && hub.matches[2].sid == 0)
    hub.matches[0].began = time.tick_add(time.tick_now(), -MATCH_LIFE)
    hub.matches[0].first = hub.matches[0].began
    hub_match(hub, {sid = 8, host = 3, ends = {a, b}, began = time.tick_now()})
    testing.expect_value(t, hub.matches[0].sid, 8)
}

@(test)
the_day_of_the_coordinator_ends :: proc(t: ^testing.T) {
    d := new(Hub_Day, context.temp_allocator)
    d.most = 1 << 20
    now := time.tick_now()
    // Keep the test addresses in distinct buckets regardless of the day's random seed.
    d.began, d.filled, d.mix = now, now, 0x9e3779b97f4a7c15
    to :: proc(i: int) -> tp.Address { return tp.address_ip4(10, 0, u8(i>>8), u8(i), 1000) }
    // One address has an eighth, whatever its port, and leaves the rest.
    for i in 0..<128 { testing.expect(t, hub_day_allows(d, now, 1 << 10, tp.address_ip4(10, 9, 9, 9, i+1))) }
    testing.expect(t, !hub_day_allows(d, now, 1, tp.address_ip4(10, 9, 9, 9, 1)))
    for i in 0..<896 { testing.expect(t, hub_day_allows(d, now, 1 << 10, to(i))) }
    testing.expect(t, !hub_day_allows(d, now, 100, to(1)))
    // From then on it trickles, however long it said nothing.
    now = time.tick_add(now, time.Hour)
    sent := 0
    for i := 0; hub_day_allows(d, now, 1000, to(i)); i += 1 { sent += 1000 }
    testing.expect(t, sent > 3*HUB_TRICKLE && sent <= 4*HUB_TRICKLE)
    testing.expect(t, hub_day_allows(d, time.tick_add(now, 24*time.Hour), 1000))
    none := new(Hub_Day, context.temp_allocator)
    testing.expect(t, hub_day_allows(none, now, 1 << 30))
}

// Which coordinator a computer has: the one that Eco comes with, its owner's, or none.
@(test)
the_coordinator_of_a_computer :: proc(t: ^testing.T) {
    for name in ([]string{"ECO_RELAY", "ECO_RELAY_PEER", "ECO_PORTMAP"}) { if env(name) != "" { return } }
    sync.mutex_guard(&home_mu)
    dir, e := os.make_directory_temp("", "eco-relay-*", context.temp_allocator)
    if !testing.expect(t, e == nil) { return }
    defer { _ = os.remove_all(dir); _ = os.unset_env("ECO_HOME") }
    _ = os.set_env("ECO_HOME", dir)
    usual, ok := saved_relay()
    testing.expect(t, ok && !usual.own && usual.address == PUBLIC_RELAY && usual.key == PUBLIC_RELAY_KEY)
    cfg, valid := parse_relay(usual.address, usual.key, "")
    testing.expect(t, valid && relay_public(cfg.key))

    v := Unattended_Code{relay_key = cfg.key}
    v.relay, _ = net.parse_endpoint("192.0.2.1:9443") // it moved
    conflict, _ := unattended_conflict(&v)
    testing.expect(t, !conflict, "the same coordinator by another address")
    v.relay_key = 9
    conflict, _ = unattended_conflict(&v)
    testing.expect(t, !conflict, "a new computer loses nothing")
    key: [32]byte = 7
    testing.expect(t, trust_put(fmt.tprintf("%s/clients", dir), trust_entry(key[:], "ana"), false))
    conflict, _ = unattended_conflict(&v)
    testing.expect(t, conflict)

    testing.expect(t, relay_settings({"off"}) == 0)
    r, _ := saved_relay()
    testing.expect(t, r == {} )
    own := strings.repeat("ab", 32, context.temp_allocator)
    testing.expect(t, relay_settings({"set", "192.0.2.10:9443", own, "--map"}) == 0)
    r, _ = saved_relay()
    testing.expect(t, r.own && r.mapped && r.address == "192.0.2.10:9443" && r.key == own)
    // One that was set by hand before Eco came with it.
    testing.expect(t, relay_settings({"set", "192.0.2.10:9443", PUBLIC_RELAY_KEY}) == 0)
    r, _ = saved_relay()
    testing.expect(t, !r.own && r.address == PUBLIC_RELAY)
    testing.expect(t, relay_settings({"clear"}) == 0)
    r, _ = saved_relay()
    testing.expect_value(t, r, usual)
}
