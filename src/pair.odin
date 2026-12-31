package eco

import "core:crypto"
import "core:crypto/ecdh"
import "core:crypto/noise"
import "core:encoding/hex"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:thread"
import "core:time"
import "deps:blake3"
import tp "transport"

// Pairing runs Noise XX because neither side knows the other's static key yet. The initiator
// commits to its static key and a fresh nonce N_I in the first message and opens the commitment
// only in the third, after the responder has revealed its own nonce N_R.
//
// Between two that share an invitation code the handshake also takes the key that CPace makes of it, so who completes
// it knows the code, and the owner only says yes. By address alone nothing proves who the other end is, and the two
// show a verification code. It hashes both ephemeral and static keys and both nonces, and nothing either side can
// choose after seeing the other's nonce, so a machine in the middle that runs one handshake with each
// side matches the two codes with probability 10^-8 per attempt instead of grinding a label.
//
// The transport needs the key of the other end beforehand, so these packets are Eco's own. They come to the
// same port and start with a marker that no datagram of the transport starts with.
PAIR_MARKER :: "ECO4" // Stable packet discriminator, independent of PROTOCOL.
HEADER_SIZE :: 24
PAIR_SUITE :: "Noise_XX_25519_ChaChaPoly_BLAKE2s"
PAIR_COMMIT_DOMAIN :: "eco-pair-commit-v2"
PAIR_CODE_DOMAIN :: "eco-pair-code-v2"
PAIR_NONCE :: 32
PAIR_LABEL_MAX :: TRUST_LABEL_MAX
// P1: e_I and the commitment, in clear.
PAIR_FIRST :: HEADER_SIZE+32+32
// P2: e_R, the encrypted s_R and the encrypted N_R and responder name.
PAIR_REPLY_MIN :: HEADER_SIZE+32+32+noise.TAG_SIZE+PAIR_NONCE+1+noise.TAG_SIZE
PAIR_REPLY_MAX :: PAIR_REPLY_MIN-1+PAIR_LABEL_MAX
// P3: the encrypted s_I and the encrypted N_I and initiator name.
PAIR_FINAL_MIN :: HEADER_SIZE+32+noise.TAG_SIZE+PAIR_NONCE+1+noise.TAG_SIZE
PAIR_FINAL_MAX :: PAIR_FINAL_MIN-1+PAIR_LABEL_MAX
PAIR_WAIT :: 5*time.Minute
PAIR_HANDSHAKE :: 5*time.Second
PAIR_LINGER :: 10*time.Second
PAIR_FAILURES :: 5
PAIR_COOLDOWN :: 10*time.Minute
PAIR_KNOWN :: "known" // in place of the digits, of a computer that has the code
PAIR_WAITS :: "approve it on " // what join says, and the name of the other computer

// 3 to 5 were the search by a hash of the code, which could be guessed offline.
Packet_Kind :: enum u8 { Pair = 1, Pair_Reply, Find_Code = 6, Found_Code, Code_Pair }

Record :: struct {
    kind: Packet_Kind,
    id, nonce: u64,
}

write_header :: proc(dst: []byte, kind: Packet_Kind, id, nonce: u64) {
    copy(dst, PAIR_MARKER)
    dst[4] = u8(kind)
    dst[5], dst[6], dst[7] = 0, 0, 0
    put_u64(dst[8:], id)
    put_u64(dst[16:], nonce)
}

parse_header :: proc(data: []byte) -> (Record, bool) {
    if len(data) <= HEADER_SIZE || len(data) > tp.PACKET_BYTES || string(data[:4]) != PAIR_MARKER ||
       data[5] | data[6] | data[7] != 0 { return {}, false }
    kind := Packet_Kind(data[4])
    id, nonce := get_u64(data[8:]), get_u64(data[16:])
    return {kind, id, nonce}, (kind == .Pair || kind == .Pair_Reply || kind >= .Find_Code && kind <= .Code_Pair) && id != 0
}

Pair_Status :: enum u8 { Pending, Approved, Denied, Both }

Pair_Answer :: enum i64 { None, Yes, No, Other }

Pair_Check :: enum { Ok, Invalid, Mismatch }

Pairing :: struct {
    id, send_number: u64,
    socket: net.UDP_Socket,
    invited: bool,
    invite_started: time.Tick,
    remote: net.Endpoint, // where its packets come from, which can be the coordinator
    address: net.Endpoint, // of the other computer
    handshake: noise.Handshake_State,
    cipher: noise.Cipher_States,
    first: [PAIR_FIRST]byte,
    reply: [PAIR_REPLY_MAX]byte,
    final: [PAIR_FINAL_MAX]byte,
    commit, nonce: [32]byte,
    reply_len, final_len, label_len, name_len, title_len, failures: int,
    client: [32]byte,
    label, name: [PAIR_LABEL_MAX]byte,
    code: [9]byte, // that both show, or none when it came with an invitation
    title: [32]byte,
    started, resolved, locked: time.Tick,
    active, completed: bool,
    status: Pair_Status,
    // Numbers each completed request; approval threads read it atomically.
    serial: i64,
    // serial << 8 | Pair_Answer, written by an approval thread and consumed by the server loop,
    // so an answer to an expired request never approves a later one.
    answer: i64,
}

Pair_Prompt :: struct {
    pairing: ^Pairing,
    serial: i64,
    title: [32]byte,
    text: [256]byte,
    title_len, text_len: int,
}

machine_name :: proc() -> string {
    name := os.get_env("COMPUTERNAME" when ODIN_OS == .Windows else "HOSTNAME", context.temp_allocator)
    when ODIN_OS != .Windows {
        // A desktop session has no HOSTNAME.
        if name == "" {
            buffer: [256]byte
            if posix.gethostname(raw_data(buffer[:]), len(buffer)-1) == .OK { name = strings.clone_from_cstring(cstring(&buffer[0]), context.temp_allocator) }
            name = strings.split_n(name, ".", 2, context.temp_allocator)[0]
        }
    }
    return name
}

pair_commitment :: proc(static_key, nonce: []byte) -> [32]byte {
    hasher: blake3.Hasher
    blake3.init(&hasher)
    blake3.update(&hasher, transmute([]byte)string(PAIR_COMMIT_DOMAIN))
    blake3.update(&hasher, static_key)
    blake3.update(&hasher, nonce)
    return blake3.final(&hasher)
}

pair_code :: proc(e_i, e_r, s_i, s_r, n_i, n_r: []byte) -> (code: [9]byte) {
    hasher: blake3.Hasher
    blake3.init(&hasher)
    blake3.update(&hasher, transmute([]byte)string(PAIR_CODE_DOMAIN))
    for part in ([?][]byte{e_i, e_r, s_i, s_r, n_i, n_r}) { blake3.update(&hasher, part) }
    digest := blake3.final(&hasher)
    value := get_u64(digest[:]) % 100_000_000
    _ = fmt.bprintf(code[:], "%04d-%04d", value/10_000, value%10_000)
    return
}

// The code of a completed handshake, the same on both sides.
pair_session_code :: proc(hs: ^noise.Handshake_State, n_i, n_r: []byte) -> [9]byte {
    own_e, own_s, peer_e, peer_s: [32]byte
    ecdh.private_key_public_bytes(&hs.e, own_e[:])
    ecdh.private_key_public_bytes(&hs.s, own_s[:])
    ecdh.public_key_bytes(&hs.re, peer_e[:])
    ecdh.public_key_bytes(&hs.rs, peer_s[:])
    if hs.initiator { return pair_code(own_e[:], peer_e[:], own_s[:], peer_s[:], n_i, n_r) }
    return pair_code(peer_e[:], own_e[:], peer_s[:], own_s[:], n_i, n_r)
}

pair_write_first :: proc(hs: ^noise.Handshake_State, n_i, dst: []byte) -> ([]byte, bool) {
    s_i: [32]byte
    ecdh.private_key_public_bytes(&hs.s, s_i[:])
    commit := pair_commitment(s_i[:], n_i)
    message, status := noise.handshake_write_message(hs, commit[:], dst)
    return message, status == .Handshake_Pending
}

pair_read_first :: proc(hs: ^noise.Handshake_State, message: []byte, commit: ^[32]byte) -> bool {
    payload: [33]byte
    received, status := noise.handshake_read_message(hs, message, payload[:])
    if status != .Handshake_Pending || len(received) != len(commit) { return false }
    copy(commit[:], received)
    return true
}

// P2 and P3 carry the sender's nonce followed by its name.
pair_write_nonce :: proc(hs: ^noise.Handshake_State, nonce, name, dst: []byte) -> ([]byte, noise.Status) {
    payload: [PAIR_NONCE+PAIR_LABEL_MAX]byte
    copy(payload[:], nonce)
    n := PAIR_NONCE+clean_label(name, payload[PAIR_NONCE:], "peer")
    return noise.handshake_write_message(hs, payload[:n], dst)
}

// A failed Noise read mutates the state, so both reads validate on a copy.
pair_read_nonce :: proc(hs: ^noise.Handshake_State, message: []byte, want: noise.Status,
                        nonce: ^[32]byte, name: []byte) -> (name_len: int, ok: bool) {
    candidate := hs^
    payload: [PAIR_NONCE+PAIR_LABEL_MAX]byte
    received, status := noise.handshake_read_message(&candidate, message, payload[:])
    if status != want || len(received) <= PAIR_NONCE {
        noise.handshake_reset(&candidate)
        return 0, false
    }
    noise.handshake_reset(hs)
    hs^ = candidate
    copy(nonce[:], received[:PAIR_NONCE])
    return clean_label(received[PAIR_NONCE:], name, "peer"), true
}

// The responder checks that P3 opens the commitment of P1 before it derives or shows a code.
// A mismatch keeps the completed handshake so the responder can report the denial.
pair_read_final :: proc(hs: ^noise.Handshake_State, message, commit: []byte, n_i: ^[32]byte,
                        name: []byte) -> (name_len: int, check: Pair_Check) {
    valid: bool
    name_len, valid = pair_read_nonce(hs, message, .Handshake_Complete, n_i, name)
    if !valid { return 0, .Invalid }
    s_i: [32]byte
    ecdh.public_key_bytes(&hs.rs, s_i[:])
    opened := pair_commitment(s_i[:], n_i[:])
    if crypto.compare_constant_time(opened[:], commit) != 1 { return 0, .Mismatch }
    return name_len, .Ok
}

post_pair_answer :: proc(pairing: ^Pairing, serial: i64, answer: Pair_Answer) {
    sync.atomic_store(&pairing.answer, serial << 8 | i64(answer))
}

when ODIN_OS != .Linux {
    pair_prompt_thread :: proc(data: rawptr) {
        prompt := cast(^Pair_Prompt)data
        defer free(prompt)
        answer := ask_pair_approval(string(prompt.title[:prompt.title_len]), string(prompt.text[:prompt.text_len]))
        post_pair_answer(prompt.pairing, prompt.serial, answer)
    }
}

// Linux servers have no common desktop to ask in, so the operator answers in the server's
// terminal; Windows and macOS show a dialog in the operator's session.
start_pair_approval :: proc(p: ^Pairing) -> bool {
    shown := "which has the code made here" if p.invited else fmt.tprintf("with code %s", string(p.code[:]))
    fmt.printfln("eco: pairing request from %s at %v %s%s", string(p.label[:p.label_len]),
                 net.endpoint_to_string(p.address, context.temp_allocator), shown,
                 ". Approve? [y/n]" when ODIN_OS == .Linux else "")
    when ODIN_OS == .Linux {
        return true
    } else {
        check := "It has the code that this computer made." if p.invited else
                 fmt.tprintf("Code: %s\n\nApprove only if the other screen shows the same code.", string(p.code[:]))
        text := fmt.tprintf("%s at %s wants to pair with this computer and run commands as you.\n\n%s",
                            string(p.label[:p.label_len]), net.endpoint_to_string(p.address, context.temp_allocator), check)
        prompt := new(Pair_Prompt)
        if prompt == nil { return false }
        prompt.pairing, prompt.serial = p, p.serial
        prompt.title_len = copy(prompt.title[:], p.title[:p.title_len])
        prompt.text_len = copy(prompt.text[:], text)
        if thread.create_and_start_with_data(prompt, pair_prompt_thread, self_cleanup = true) == nil {
            free(prompt)
            return false
        }
        return true
    }
}

pair_console :: proc(data: rawptr) {
    pairing := cast(^Pairing)data
    buffer: [256]byte
    used := 0
    for {
        n, err := os.read(os.stdin, buffer[used:])
        if err != nil || n <= 0 { return }
        used += n
        for {
            newline := strings.index_byte(string(buffer[:used]), '\n')
            if newline < 0 { break }
            word := strings.trim_space(string(buffer[:newline]))
            answer := Pair_Answer.Other
            if strings.equal_fold(word, "y") || strings.equal_fold(word, "yes") { answer = .Yes }
            if strings.equal_fold(word, "n") || strings.equal_fold(word, "no") { answer = .No }
            post_pair_answer(pairing, sync.atomic_load(&pairing.serial), answer)
            copy(buffer[:], buffer[newline+1:used])
            used -= newline+1
        }
        if used == len(buffer) { used = 0 }
    }
}

start_pair_console :: proc(pairing: ^Pairing) -> bool {
    return thread.create_and_start_with_data(pairing, pair_console, self_cleanup = true) != nil
}

reset_pairing :: proc(p: ^Pairing) {
    noise.handshake_reset(&p.handshake)
    noise.cipherstates_reset(&p.cipher)
    failures, locked, serial, name, name_len := p.failures, p.locked, p.serial, p.name, p.name_len
    p^ = {}
    p.failures, p.locked, p.name, p.name_len = failures, locked, name, name_len
    sync.atomic_store(&p.serial, serial)
}

pair_failed :: proc(p: ^Pairing) {
    p.status, p.resolved = .Denied, time.tick_now()
    p.failures += 1
    if p.failures >= PAIR_FAILURES {
        p.locked = p.resolved
        fmt.println("eco: pairing paused for ten minutes after repeated failures")
    }
}

send_pair_status :: proc(udp: net.UDP_Socket, p: ^Pairing) {
    p.send_number += 1
    packet: [HEADER_SIZE+1+noise.TAG_SIZE]byte
    write_header(packet[:], .Pair_Reply, p.id, p.send_number)
    status := [1]byte{u8(p.status)}
    if noise.cipherstates_set_n(&p.cipher, true, p.send_number) != .Ok { return }
    if _, sealed := noise.seal_message(&p.cipher, packet[:HEADER_SIZE], status[:], packet[HEADER_SIZE:]); sealed != .Ok {
        return
    }
    _, _ = net.send_udp(udp, packet[:], p.remote)
}

receive_pairing :: proc(server: ^Server, udp: net.UDP_Socket, packet: []byte, from: net.Endpoint) {
    header, ok := parse_header(packet)
    if !ok { return }
    local := udp == server.network.udp.socket
    #partial switch header.kind {
    case .Find_Code: receive_find(server, udp, packet, header, from, local)
    case .Pair:
        if local { receive_pair(server, udp, packet, header, from) }
    case .Code_Pair:
        // One that began goes on after the code is used, to its end.
        p := server.pairing
        begun := p.active && p.invited && p.id == header.id && udp == p.socket && same_endpoint(p.remote, from) &&
                 (header.nonce != 0 || string(packet) == string(p.first[:]))
        if begun || header.nonce == 0 && invite_route(&server.invite, header.id, from, !local, registration_address(server)) {
            receive_pair(server, udp, packet, header, from)
        }
    }
}

receive_pair :: proc(server: ^Server, udp: net.UDP_Socket, packet: []byte, header: Record, from: net.Endpoint) {
    p := server.pairing
    if header.nonce == 0 {
        if len(packet) != PAIR_FIRST { return }
        if p.active {
            if p.id == header.id && !p.completed && same_endpoint(from, p.remote) &&
               string(packet) == string(p.first[:]) {
                _, _ = net.send_udp(udp, p.reply[:p.reply_len], from)
                return
            }
            // A resolved request lingers only to report its outcome; a new one replaces it. So does the computer
            // that has the code of the owner any other, which anybody can send.
            if (!p.completed || p.status == .Pending) && (p.invited || header.kind != .Code_Pair) { return }
            when ODIN_OS != .Linux { if p.completed && !server.controlled { close_pair_approval(string(p.title[:p.title_len])) } }
        }
        if p.failures >= PAIR_FAILURES && header.kind != .Code_Pair {
            if time.tick_since(p.locked) < PAIR_COOLDOWN { return }
            p.failures = 0
        }
        reset_pairing(p)
        started := noise.handshake_init(&p.handshake, false, packet[:16], &server.own, nil, PAIR_SUITE) == .Ok
        if started && header.kind == .Code_Pair { pair_bind(&p.handshake, server.invite.key[:], packet[:16]) }
        if !started ||
           !pair_read_first(&p.handshake, packet[HEADER_SIZE:], &p.commit) {
            reset_pairing(p)
            return
        }
        random_bytes(p.nonce[:])
        write_header(p.reply[:], .Pair_Reply, header.id, 0)
        reply, status := pair_write_nonce(&p.handshake, p.nonce[:], p.name[:p.name_len], p.reply[HEADER_SIZE:])
        if status != .Handshake_Pending {
            reset_pairing(p)
            return
        }
        copy(p.first[:], packet)
        p.reply_len = HEADER_SIZE+len(reply)
        p.id, p.remote, p.address, p.started, p.active = header.id, from, from, time.tick_now(), true
        p.socket, p.invited = udp, header.kind == .Code_Pair
        if p.invited { p.invite_started, p.address = server.invite.started, server.invite.guest.from if server.invite.wan else from }
        _, _ = net.send_udp(udp, p.reply[:p.reply_len], from)
        return
    }
    if header.nonce != 1 || !p.active || p.id != header.id || !same_endpoint(from, p.remote) ||
       udp != p.socket || p.invited != (header.kind == .Code_Pair) { return }
    if p.completed {
        // The client resends its final message to ask for the outcome.
        if string(packet) == string(p.final[:p.final_len]) { send_pair_status(udp, p) }
        return
    }
    if len(packet) < PAIR_FINAL_MIN || len(packet) > PAIR_FINAL_MAX { return }
    n_i: [32]byte
    label_len, check := pair_read_final(&p.handshake, packet[HEADER_SIZE:], p.commit[:], &n_i, p.label[:])
    if check == .Invalid { return }
    if noise.handshake_split(&p.handshake, &p.cipher) != .Ok {
        reset_pairing(p)
        return
    }
    p.final_len = copy(p.final[:], packet)
    p.completed, p.started = true, time.tick_now()
    ecdh.public_key_bytes(&p.handshake.rs, p.client[:])
    if p.invited {
        v := &server.invite
        matched := v.started == p.invite_started && invite_live(v) && return_port(string(p.label[:label_len])) != 0
        server.invite = {}
        if !matched {
            noise.handshake_reset(&p.handshake)
            pair_failed(p)
            send_pair_status(udp, p)
            return
        }
    }
    if check == .Mismatch {
        noise.handshake_reset(&p.handshake)
        pair_failed(p)
        fmt.println("eco: pairing rejected because the client did not open its commitment")
        send_pair_status(udp, p)
        return
    }
    p.code = pair_session_code(&p.handshake, n_i[:], p.nonce[:]) if !p.invited else {}
    noise.handshake_reset(&p.handshake)
    p.label_len = label_len
    sync.atomic_store(&p.serial, p.serial+1)
    p.title_len = len(fmt.bprintf(p.title[:], "eco pairing %s", string(p.code[:]) if !p.invited else hex_key(p.client)[:8]))
    if !server.controlled && !start_pair_approval(p) { p.status, p.resolved = .Denied, time.tick_now() }
    send_pair_status(udp, p)
}

tick_pair :: proc(server: ^Server) {
    p := server.pairing
    if !p.active { return }
    if !p.completed {
        if time.tick_since(p.started) >= PAIR_HANDSHAKE { reset_pairing(p) }
        return
    }
    if p.status != .Pending {
        if time.tick_since(p.resolved) >= PAIR_LINGER { reset_pairing(p) }
        return
    }
    posted := sync.atomic_exchange(&p.answer, 0)
    answer := Pair_Answer(posted & 0xff) if posted >> 8 == p.serial else .None
    switch {
    case !pair_pending(p):
        pair_failed(p)
        when ODIN_OS != .Linux { if !server.controlled { close_pair_approval(string(p.title[:p.title_len])) } }
        fmt.println("eco: pairing request timed out")
    case answer == .Yes:
        label := string(p.label[:p.label_len])
        if return_port(label) != 0 { label = strings.split_n(label,":",3,context.temp_allocator)[2] }
        p.resolved = time.tick_now()
        if trust_put(server.clients, trust_entry(p.client[:], label), false) {
            p.status, p.failures = .Approved, 0
            fmt.printfln("eco: paired %s", label)
        } else {
            p.status = .Denied
            fmt.eprintln("eco: cannot store the client in", server.clients)
        }
    case answer == .No:
        pair_failed(p)
        fmt.println("eco: pairing denied")
    case answer == .Other:
        fmt.println("eco: answer y or n")
    }
}

// The IP comes from the authenticated pairing, never from a peer-supplied host string.
return_port :: proc(label: string) -> int {
    if !strings.has_prefix(label,"both:") { return 0 }
    parts := strings.split_n(label,":",3,context.temp_allocator)
    if len(parts) != 3 { return 0 }
    port,ok := decimal_seconds(parts[1])
    return int(port) if ok && port <= 65535 else 0
}

remember_return_host :: proc(s: ^Server, p: ^Pairing, port: int) -> bool {
    home := eco_home()
    path := fmt.tprintf("%s/server.key",home)
    device: ecdh.Private_Key
    defer ecdh.private_key_clear(&device)
    if !load_private(path,&device) { return false }
    a,b: [32]byte
    ecdh.private_key_public_bytes(&device,a[:])
    ecdh.private_key_public_bytes(&s.own,b[:])
    if a != b || a == p.client { return false }
    ep := p.address
    ep.port = port
    if p.socket == s.network.outside.socket && s.relayed { ep = free_address({ep}, p.client) }
    addr := net.endpoint_to_string(ep,context.temp_allocator)
    if len(addr)>TRUST_LABEL_MAX { return false }
    pin: [32]byte
    known := servers_path()
    if trust_find_label(known,addr,pin[:]) && pin != p.client { return false }
    alias := strings.split_n(string(p.label[:p.label_len]),":",3,context.temp_allocator)[2]
    fallback := fmt.tprintf("pc-%s",hex_key(p.client)[:12])
    if !valid_name(alias) || alias=="peer" { alias = fallback }
    hosts,ok := load_hosts(fmt.tprintf("%s/hosts.conf",home))
    if !ok { return false }
    for host in hosts {
        if host.name==alias && host.address!=addr { alias = fallback }
    }
    for host in hosts {
        if host.name==alias && host.address!=addr { return false }
        if host.address==addr && host.key==path && pin==p.client { return true }
    }
    if !trust_put(known,trust_entry(p.client[:],addr),true) { return false }
    return host_cli({"add",alias,addr,path}) == 0
}

remember_guest :: proc(key: [32]byte, label: string) -> bool {
    key := key
    path := policy_path()
    lock := config_lock(path)
    if lock < 0 { return false }
    defer close_fd(&lock)
    policy,ok := load_policy(path)
    if !ok { return false }
    clients := fmt.tprintf("%s/clients",eco_home())
    if peer_index(&policy,key) >= 0 && trust_permits(clients,key[:]) { return true }
    set_peer(&policy,key)
    return save_policy(path,&policy) && trust_put(clients,trust_entry(key[:],label),false)
}

pair_client :: proc(address: string, name: string, port := 0, invite: Invite_Code = {}, lan := net.Endpoint{}, lan_port := 0) -> int {
    address := address
    name := name
    endpoint, ok := net.parse_endpoint(address)
    if !ok || endpoint.port <= 0 || endpoint.port > 65535 { return error_exit("expected a numeric IP:port") }
    own: ecdh.Private_Key
    defer ecdh.private_key_clear(&own)
    seed: [32]byte
    key_path := os.get_env("ECO_KEY", context.temp_allocator)
    loaded := read_private_seed(key_path, seed[:]) && ecdh.private_key_set_bytes(&own, .X25519, seed[:])
    identity := tp.key_pair_from(seed) if loaded else tp.Key_Pair{}
    crypto.zero_explicit(&seed, len(seed))
    if !loaded { return error_exit("set ECO_KEY to a private key file created by keygen") }
    known := servers_path()
    if known == "" { return error_exit("cannot locate the home directory; set ECO_HOME") }

    shared: tp.Udp
    if !tp.udp_open(&shared, tp.address_any6(0) if family(endpoint) == .IP6 else tp.address_ip4(0, 0, 0, 0, 0)) {
        return error_exit("cannot open UDP")
    }
    defer tp.udp_close(&shared)
    udp := shared.socket
    udp_fd := eco_socket_fd(uintptr(udp))
    if udp_fd < 0 || eco_fd_setup(udp_fd, 1) < 0 { return error_exit("cannot configure UDP socket") }

    sid: [8]byte
    random_bytes(sid[:])
    id := get_u64(sid[:]) | 1
    path, by_hub: net.Endpoint // the way that brought an answer, and the one through the coordinator
    found: Found_Peer
    defer crypto.zero_explicit(&found, size_of(found))
    kind := Packet_Kind.Pair
    if invite != {} {
        kind = .Code_Pair
        ok = false
        diagnostics: Discovery
        found, ok = find_lan_invite(udp, udp_fd, lan, lan_port, id, invite, &diagnostics)
        if !ok { found, ok = find_wan_invite(&shared, udp_fd, lan, identity, id, invite, &diagnostics) }
        if !ok { return error_exit(discovery_error(diagnostics)) }
        if found.key == identity.public { return error_exit("this invitation belongs to this computer") }
        endpoint, by_hub = found.at, found.hub
        saved := endpoint if by_hub.port == 0 else free_address({endpoint}, found.key)
        address = net.endpoint_to_string(saved, context.temp_allocator)
        if pin := client_peer(address); pin != "" && pin != hex_key(found.key) {
            return error_exit("this address already belongs to a different paired computer")
        }
    }
    n_i, n_r: [32]byte
    random_bytes(n_i[:])
    first: [PAIR_FIRST]byte
    write_header(first[:], kind, id, 0)
    handshake: noise.Handshake_State
    defer noise.handshake_reset(&handshake)
    if noise.handshake_init(&handshake, true, first[:16], &own, nil, PAIR_SUITE) != .Ok {
        return error_exit("cannot start pairing")
    }
    if invite != {} { pair_bind(&handshake, found.secret[:], first[:16]) }
    if _, written := pair_write_first(&handshake, n_i[:], first[HEADER_SIZE:]); !written {
        return error_exit("cannot start pairing")
    }

    packet: [tp.PACKET_BYTES+1]byte
    server_name: [PAIR_LABEL_MAX]byte
    server_name_len := 0
    retry: time.Tick
    sent := false
    start := time.tick_now()
    for server_name_len == 0 && time.tick_since(start) < PAIR_HANDSHAKE && eco_stopping() == 0 {
        if retry == {} || time.tick_since(retry) >= 250*time.Millisecond {
            if send_probe(udp, first[:], endpoint) { sent = true }
            if by_hub.port != 0 && send_probe(udp, first[:], by_hub) { sent = true }
            retry = time.tick_now()
        }
        if eco_wait(udp_fd, 100) == 0 { continue }
        n, from, recv_err := net.recv_udp(udp, packet[:])
        if recv_err != nil || !same_endpoint(from, endpoint) && (by_hub.port == 0 || !same_endpoint(from, by_hub)) || n < PAIR_REPLY_MIN || n > PAIR_REPLY_MAX { continue }
        header, valid := parse_header(packet[:n])
        if !valid || header.kind != .Pair_Reply || header.id != id || header.nonce != 0 { continue }
        server_name_len, _ = pair_read_nonce(&handshake, packet[HEADER_SIZE:n], .Handshake_Pending, &n_r, server_name[:])
        path = from
    }
    if server_name_len == 0 {
        if !sent { return error_exit("local UDP send failed during pairing. Check the address and network interface.") }
        return error_exit("no pairing reply (no response). Check the address, server and UDP firewall. " + DIRECT_HINT)
    }

    final: [PAIR_FINAL_MAX]byte
    write_header(final[:], kind, id, 1)
    label := name
    if port != 0 {
        local := machine_name()
        label = fmt.tprintf("both:%d:%s",port,local if valid_name(local) else "peer")
    }
    message, status := pair_write_nonce(&handshake, n_i[:], transmute([]byte)label, final[HEADER_SIZE:])
    if status != .Handshake_Complete { return error_exit("pairing handshake failed") }
    final_len := HEADER_SIZE+len(message)
    cipher: noise.Cipher_States
    defer noise.cipherstates_reset(&cipher)
    if noise.handshake_split(&handshake, &cipher) != .Ok { return error_exit("pairing handshake failed") }
    code := pair_session_code(&handshake, n_i[:], n_r[:])
    server_key: [32]byte
    ecdh.public_key_bytes(&handshake.rs, server_key[:])
    if invite != {} && found.key != server_key { return error_exit("invitation identity changed") }
    if invite != {} && name == "" {
        hosts, valid := load_hosts(fmt.tprintf("%s/hosts.conf", eco_home()))
        if !valid { return error_exit("cannot read computer names") }
        unique: bool
        name, unique = new_host_name(hosts[:], string(server_name[:server_name_len]), server_key)
        if !unique { return error_exit("choose a new computer name") }
    }
    // Who is there knows the code, so there is nothing to compare.
    if invite != {} { fmt.printfln("%s%s", PAIR_WAITS, string(server_name[:server_name_len])) }
    else {
        fmt.printfln("verification code %s from %s; approve it on the server if it shows the same code",
                     string(code[:]), string(server_name[:server_name_len]))
    }

    last: u64
    retry = {}
    start = time.tick_now()
    for time.tick_since(start) < PAIR_WAIT+PAIR_HANDSHAKE && eco_stopping() == 0 {
        if retry == {} || time.tick_since(retry) >= 500*time.Millisecond {
            _, _ = net.send_udp(udp, final[:final_len], path)
            retry = time.tick_now()
        }
        if eco_wait(udp_fd, 100) == 0 { continue }
        n, from, recv_err := net.recv_udp(udp, packet[:])
        if recv_err != nil || !same_endpoint(from, path) || n != HEADER_SIZE+1+noise.TAG_SIZE { continue }
        header, valid := parse_header(packet[:n])
        if !valid || header.kind != .Pair_Reply || header.id != id || header.nonce <= last { continue }
        if noise.cipherstates_set_n(&cipher, false, header.nonce) != .Ok { continue }
        plain: [1]byte
        if _, opened := noise.open_message(&cipher, packet[:HEADER_SIZE], packet[HEADER_SIZE:n], plain[:]); opened != .Ok {
            continue
        }
        last = header.nonce
        switch Pair_Status(plain[0]) {
        case .Pending:
        case .Approved, .Both:
            if (port != 0) != (Pair_Status(plain[0]) == .Both) {
                return error_exit("pairing directions did not match")
            }
            if port != 0 && !remember_guest(server_key,name) {
                return error_exit("cannot save return device")
            }
            if !trust_put(known, trust_entry(server_key[:], address), true) {
                return error_exit("cannot store the server in", known)
            }
            if invite != {} && host_cli({"add", name, address, key_path}) != 0 {
                return error_exit("cannot save paired computer")
            }
            fmt.printfln("paired with %s, server key %s", address, string(hex.encode(server_key[:], context.temp_allocator)))
            if name != "" { fmt.printfln("paired\t%s\t%s", name, hex_key(server_key)) }
            return 0
        case .Denied:
            return error_exit("pairing denied, expired or paused on the server")
        case:
            return error_exit("invalid pairing reply")
        }
    }
    if eco_stopping() != 0 { return 130 }
    return error_exit("pairing timed out")
}
