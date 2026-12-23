package eco

import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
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

@(test)
relay_forgets_who_is_revoked :: proc(t: ^testing.T) {
    dir, err := os.make_directory_temp("", "eco-hub-*", context.temp_allocator)
    testing.expect(t, err == nil)
    defer _ = os.remove_all(dir)
    hub := new(Relay_Hub)
    defer free(hub)
    hub.clients = fmt.tprintf("%s/peers", dir)
    kept, revoked: [32]byte = 1, 2
    entry := trust_entry(revoked[:], "revoked")
    testing.expect(t, trust_put(hub.clients, trust_entry(kept[:], "kept"), false) && trust_put(hub.clients, entry, false))
    hub.peers[0], hub.peers[1] = {id = 1, key = kept}, {id = 2, key = revoked}
    relay_expire(hub)
    testing.expect(t, hub.peers[0].id == 1 && hub.peers[1].id == 2)
    entry.revoked = true
    testing.expect(t, trust_put(hub.clients, entry, false))
    hub.checked = {}
    relay_expire(hub)
    testing.expect(t, hub.peers[0].id == 1 && hub.peers[1].id == 0)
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
