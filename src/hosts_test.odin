package eco

import "core:fmt"
import "core:testing"

@(test)
hosts_round_trip_and_validation :: proc(t: ^testing.T) {
    key := "C:/my key" when ODIN_OS == .Windows else "/my key"
    text := fmt.tprintf("lab\t127.0.0.1:8443\t%s\talpha\nnode\t[::1]:1\t\t\n", key)
    hosts, ok := parse_hosts(text)
    testing.expect(t, ok && len(hosts) == 2)
    testing.expect_value(t, hosts_text(hosts[:]), text)
    for malformed in ([]string{"lab\t127.0.0.1:80", "lab\t127.0.0.1:80\t\t\textra",
                               "lab\t127.0.0.1:0\t\t", "lab\t127.0.0.1:65536\t\t",
                               "lab\thost:42\t\t", "lab\t127.0.0.1:3\tkey\t",
                               "lab\t127.0.0.1:3\t\t../secret", "a/b\t127.0.0.1:3\t\t",
                               fmt.tprintf("%s%s", text, text)}) {
        _, parsed := parse_hosts(malformed)
        testing.expectf(t, !parsed, "accepted %q", malformed)
    }
}

@(test)
use_parsing_and_shell_quoting :: proc(t: ^testing.T) {
    host, share, ok := split_target("lab/alpha")
    testing.expect(t, ok && host == "lab" && share == "alpha")
    host, share, ok = split_target("lab")
    testing.expect(t, ok && host == "lab" && share == "")
    for bad in ([]string{"", "/", "/a", "a/", "a/b/c", "a/..", "a b", "a/\x00", "--clear"}) {
        _, _, parsed := split_target(bad)
        testing.expectf(t, !parsed, "accepted %q", bad)
    }
    testing.expect_value(t, shell_quote("one'two $key"), `'one'\''two $key'`)
}
