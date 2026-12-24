package eco

import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

@(private = "file")
sample_code :: proc() -> (v: Unattended_Code) {
    for &b, i in v.token { b = u8(i+1) }
    v.host, v.relay_key = 7, 9
    v.expires, v.name = 1_900_000_000, "casa"
    v.relay, _ = net.parse_endpoint("198.51.100.4:9443")
    v.addresses[0], _ = net.parse_endpoint("192.168.1.40:8443")
    v.count = 1
    return
}

@(test)
unattended_codes :: proc(t: ^testing.T) {
    want := sample_code()
    text := encode_unattended(&want)
    testing.expect(t, strings.has_prefix(text, UNATTENDED_PREFIX) && len(text) < 200)
    payload := text[len(UNATTENDED_PREFIX):]
    for shown in ([]string{text, fmt.tprintf("  %s\r\n", text), fmt.tprintf("%s%s", UNATTENDED_LINK, payload),
                           fmt.tprintf("%s%s\n %s", UNATTENDED_PREFIX, payload[:60], payload[60:])}) {
        got, ok := parse_unattended(shown)
        testing.expect(t, ok && got == want && is_unattended(shown))
    }
    bare := want
    bare.relay, bare.relay_key, bare.name = {}, {}, ""
    got, ok := parse_unattended(encode_unattended(&bare))
    testing.expect(t, ok && got == bare)
    bare.count, bare.addresses = 0, {}
    _, ok = parse_unattended(encode_unattended(&bare))
    testing.expect(t, !ok, "a code that leads nowhere")

    // Any character that changes, is missing or too many makes it another text and not another invite.
    changed := transmute([]byte)strings.clone(text, context.temp_allocator)
    for &b in changed[len(UNATTENDED_PREFIX):] {
        was := b
        b = 'A' if was != 'A' else 'B'
        _, valid := parse_unattended(string(changed))
        testing.expect(t, !valid)
        b = was
    }
    for n in 0..<len(text) { _, valid := parse_unattended(text[:n]); testing.expect(t, !valid) }
    for bad in ([]string{"", "WABC-DEF2", "eco-invite-1:", "eco-invite-1:====", fmt.tprintf("%sAAAA", text),
                         fmt.tprintf("eco-invite-1:%s", strings.repeat("A", 2000, context.temp_allocator))}) {
        _, valid := parse_unattended(bad)
        testing.expect(t, !valid)
    }
}

@(test)
unattended_secrets_lead_nowhere_back :: proc(t: ^testing.T) {
    token := [UNATTENDED_TOKEN]byte{0 = 1}
    other := [UNATTENDED_TOKEN]byte{0 = 2}
    proof, voucher := invite_proof(token[:]), invite_voucher(token[:])
    tag := voucher_tag(voucher[:])
    testing.expect(t, proof != voucher && voucher != tag && tag != proof && invite_proof(other[:]) != proof)
    p: Invites
    p.open = make([dynamic]Unattended, context.temp_allocator)
    append(&p.open, Unattended{proof = 5, tag = 6, expires = 10}, Unattended{proof = proof, tag = tag, expires = 100})
    testing.expect(t, find_unattended(&p, proof) == &p.open[1] && find_unattended(&p, tag, true) == &p.open[1])
    // What the coordinator hears is not what the listener asks for.
    testing.expect(t, find_unattended(&p, tag) == nil && find_unattended(&p, voucher) == nil && find_unattended(&p, invite_proof(other[:])) == nil)

    v := &p.open[1]
    one, two: [32]byte = 1, 2
    testing.expect(t, invite_serves(v, one, 99) && !invite_serves(v, one, 100))
    v.used, v.guest = 50, one
    testing.expect(t, !invite_unused(v, 51) && invite_serves(v, one, 51) && !invite_serves(v, two, 51))
    testing.expect(t, !invite_serves(v, one, 50+UNATTENDED_RETRY) && !invite_serves(v, one, 49))
    prune_invites(&p, 60)
    testing.expect(t, len(p.open) == 1 && p.open[0].proof == proof)
    prune_invites(&p, 50+UNATTENDED_RETRY)
    testing.expect(t, len(p.open) == 0)
}

@(test)
invites_file :: proc(t: ^testing.T) {
    p: Invites
    p.open = make([dynamic]Unattended, context.temp_allocator)
    p.guests = make([dynamic][32]byte, context.temp_allocator)
    append(&p.open,
           Unattended{proof = 1, tag = 2, created = 3, expires = 4, name = "ana", grant = {kind = .Agents, what = "claude,agy", no_usage = true, ttl = 60}},
           Unattended{proof = 5, tag = 6, created = 7, expires = 8, used = 7, guest = 9, grant = {kind = .Share, what = "docs", mask = CAP_READ|CAP_RUN}},
           Unattended{proof = 10, tag = 11, created = 7, expires = 8, grant = {kind = .Full}})
    append(&p.guests, [32]byte{0 = 9})
    text := invites_text(&p)
    got, ok := parse_invites(text)
    testing.expect(t, ok && len(got.open) == 3 && len(got.guests) == 1 && got.guests[0] == p.guests[0])
    for v, i in got.open { testing.expect_value(t, v, p.open[i]) }
    line := strings.split(text, "\n", context.temp_allocator)[1]
    for change in ([][2]string{{"claude,agy", "bash"}, {"claude,agy", ""}, {"no-usage", "maybe"}, {"\t60\t", "\t-1\t"}, {"ana", "a/b"},
                               {"invite\t", "invites\t"}, {"agents", "shell"}, {"\t\t0", "\t\t7"}, {"\t\t0", "\t0"}}) {
        bad, _ := strings.replace(line, change[0], change[1], 1, context.temp_allocator)
        _, valid := parse_invites(fmt.tprintf("%s%s\n", INVITES_HEADER, bad))
        testing.expectf(t, !valid, "%v", change)
    }
    for bad in ([]string{"", "eco-invites-v2\n", text[:len(text)-1], fmt.tprintf("%sguest\tzz\n", INVITES_HEADER)}) {
        _, valid := parse_invites(bad)
        testing.expect(t, !valid)
    }
}

@(test)
coordinator_vouchers :: proc(t: ^testing.T) {
    dir, e := os.make_directory_temp("", "eco-hub-*", context.temp_allocator)
    testing.expect(t, e == nil)
    if e != nil { return }
    defer _ = os.remove(dir)
    hub := new(Relay_Hub, context.temp_allocator)
    hub.clients = fmt.tprintf("%s/peers", dir)
    defer _ = os.remove(hub.clients)
    host, guest, stranger: [32]byte = 1, 2, 3
    testing.expect(t, trust_put(hub.clients, trust_entry(host[:], "casa"), false))
    voucher: [32]byte = 40
    claim: [33]byte
    claim[0] = CLAIM_VOUCHER
    copy(claim[1:], voucher[:])
    tag := voucher_tag(voucher[:])
    row: [ADMISSION_BYTES]byte
    copy(row[1:], tag[:])

    testing.expect(t, hub_admits(hub, host, nil) && !hub_admits(hub, guest, claim[:]))
    // Only a computer of its own trust store brings others: not a stranger, nor one that was brought.
    hub_admit(hub, &{key = stranger}, row[:])
    testing.expect(t, !hub_admits(hub, guest, claim[:]))
    sponsor := Hub_Peer{id = 1, key = host}
    hub_admit(hub, &sponsor, row[:len(row)-1])
    testing.expect(t, !hub_admits(hub, guest, claim[:]))
    hub_admit(hub, &sponsor, row[:])
    testing.expect(t, hub_admits(hub, guest, claim[:]) && !hub_admits(hub, guest, nil))
    for i in 0..<len(claim) {
        claim[i] ~= 1
        testing.expectf(t, !hub_admits(hub, guest, claim[:]), "byte %d of the voucher changed", i)
        claim[i] ~= 1
    }
    testing.expect(t, !hub_admits(hub, guest, claim[:32]))
    // The digest that the coordinator holds is no voucher.
    copy(claim[1:], tag[:])
    testing.expect(t, !hub_admits(hub, guest, claim[:]))
    copy(claim[1:], voucher[:])
    for i in 0..<VOUCHER_PEERS { hub.peers[i] = {id = 7, key = guest, tag = tag} }
    testing.expect(t, !hub_admits(hub, stranger, claim[:]), "one invite takes all the places")
    hub.peers = {}

    // The computer that used it is known by its key, until nobody repeats it.
    row[0] = 1
    copy(row[1:], guest[:])
    hub_admit(hub, &sponsor, row[:])
    testing.expect(t, hub_admits(hub, guest, nil) && !hub_admits(hub, stranger, nil))
    hub_admit(hub, &{key = guest}, row[:])
    for &a in hub.admissions { if a.ends != {} { a.ends = time.tick_now() } }
    testing.expect(t, !hub_admits(hub, guest, nil) && !hub_admits(hub, guest, claim[:]) && hub_admits(hub, host, nil))
}

@(test)
invites_give_what_they_say :: proc(t: ^testing.T) {
    dir, e := os.make_directory_temp("", "eco-give-*", context.temp_allocator)
    testing.expect(t, e == nil)
    if e != nil { return }
    defer _ = os.remove(dir)
    s := new(Server, context.temp_allocator)
    s.identity.public, s.clients = 1, fmt.tprintf("%s/clients", dir)
    defer _ = os.remove(s.clients)
    key: [32]byte = 2
    fresh :: proc() -> Sharing {
        p, _ := parse_policy(POLICY_HEADER)
        append(&p.shares, new_share("docs", "/docs"), new_share("other", "/other"))
        return p
    }
    now := unix_now()
    agents := Invite_Grant{kind = .Agents, what = "claude", ttl = 60}
    p := fresh()
    entry, new_device, error := apply_invite(s, &p, key, "mac", agents)
    testing.expect(t, error == "" && new_device && entry.expires_at == 0 && trust_label(&entry) == "mac")
    peer := &p.peers[0]
    testing.expect(t, !peer.trusted && !peer.view_only && len(p.rules) == 0 && peer.agents.providers == "claude" && peer.agents.share == "")
    testing.expect(t, peer.agents.expiry >= now+60 && peer.agents.expiry <= now+62 && peer.agents.identity == hex_key(s.identity.public))
    _, valid := parse_policy(policy_text(&p))
    testing.expect(t, valid)

    p = fresh()
    _, _, error = apply_invite(s, &p, key, "mac", {kind = .Share, what = "docs", mask = CAP_READ|CAP_WRITE})
    testing.expect(t, error == "" && len(p.rules) == 1 && share_grant(&p, key, "docs", now).mask == CAP_READ|CAP_WRITE)
    testing.expect(t, share_grant(&p, key, "other", now).mask == 0 && share_grant(&p, key, "", now).mask == 0)
    _, _, error = apply_invite(s, &p, key, "mac", {kind = .Share, what = "gone", mask = CAP_READ})
    testing.expect(t, error != "")

    // A workspace is a new share, with the rights of the invite and only for this device.
    p = fresh()
    _, _, error = apply_invite(s, &p, key, "mac", {kind = .Workspace, what = "workspace-1", mask = WORKSPACE_RIGHTS|CAP_NET, ttl = 60})
    testing.expect(t, error == "" && len(p.shares) == 3 && len(p.rules) == 1 && p.shares[2].workspace)
    testing.expect_value(t, p.shares[2].mask, WORKSPACE_RIGHTS|CAP_NET)
    testing.expect(t, share_grant(&p, key, "workspace-1", now).mask == WORKSPACE_RIGHTS|CAP_NET && share_grant(&p, key, "docs", now).mask == 0)

    p = fresh()
    entry, _, error = apply_invite(s, &p, key, "mac", {kind = .Full, ttl = 60})
    testing.expect(t, error == "" && p.peers[0].trusted && entry.expires_at >= now+60)

    // Its full access is over. An invite for the agents gives it the agents, and nothing of what it had.
    entry.expires_at = now-1
    testing.expect(t, trust_put(s.clients, entry, false))
    p.peers[0].agents = {host = "x", identity = hex_key(key), providers = "codex"}
    entry, new_device, error = apply_invite(s, &p, key, "mac", agents)
    testing.expect(t, error == "" && new_device && entry.expires_at == 0 && !p.peers[0].trusted && p.peers[0].agents.providers == "claude")

    // One that is paired keeps its other permissions, and its trust gets no end.
    testing.expect(t, trust_put(s.clients, entry, false))
    append(&p.rules, Rule{key, "other", CAP_READ, 0})
    _, new_device, error = apply_invite(s, &p, key, "mac", {kind = .Share, what = "docs", mask = CAP_READ, ttl = 60})
    testing.expect(t, error == "" && !new_device && len(p.rules) == 2 && p.peers[0].agents.providers == "claude")
    _, _, error = apply_invite(s, &p, key, "mac", {kind = .Full, ttl = 60})
    testing.expect(t, error != "" && !p.peers[0].trusted)
}
