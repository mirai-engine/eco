package eco

import "core:c"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

@(test)
workspaces_are_shares_that_eco_owns :: proc(t: ^testing.T) {
    dir, e := os.make_directory_temp("", "eco-workspace-*", context.temp_allocator)
    testing.expect(t, e == nil)
    if e != nil { return }
    defer _ = os.remove_all(dir)
    // No other test of this package looks for the home of Eco.
    _ = os.set_env("ECO_HOME", dir)
    defer _ = os.unset_env("ECO_HOME")

    guest, owner: [32]byte = 1, 2
    name := "workspace-0123456789ab"
    head := fmt.tprintf("%sworkspace\t%s\trwx\t0\n", POLICY_HEADER, name)
    text := fmt.tprintf("%speer\t%s\tguest\npeer\t%s\ttrusted\ngrant\t%s\t%s\trwxn\t100\n", head, hex_key(guest), hex_key(owner), hex_key(guest), name)
    p, ok := parse_policy(text)
    testing.expect(t, ok)
    if !ok { return }
    path := fmt.tprintf("%s/workspaces/%s", dir, name)
    testing.expect_value(t, policy_text(&p), text)
    testing.expect_value(t, policy_text(&p, "", "share"), fmt.tprintf("share\t%s\t%s\trwx\t0\tworkspace\n", name, path))
    testing.expect_value(t, share_grant(&p, guest, name, 99), Grant{path, 100, WORKSPACE_RIGHTS|CAP_NET})
    testing.expect_value(t, share_grant(&p, guest, name, 100), Grant{})
    // Not even full access gets a tunnel out of one.
    testing.expect_value(t, share_grant(&p, owner, name, 0).mask, SHARE_ALL&~CAP_TUNNEL)
    for bad in ([]string{"workspace\tw\n", "workspace\tw\trwx\n", "workspace\tw\trwxt\t0\n", "workspace\tw\trwxv\t0\n",
                         "workspace\tw\t\t0\n", "workspace\tw\trwx\t5\n", "workspace\t../w\trwx\t0\n", "workspace\t.\trwx\t0\n",
                         "workspace\tw\trwx\t0\t/etc\n", fmt.tprintf("workspace\t%s\trwx\t0\n", name),
                         fmt.tprintf("share\t%s\t%s\n", name, dir), fmt.tprintf("peer\t%s\tguest\ngrant\t%s\t%s\trwt\t0\n", hex_key(guest), hex_key(guest), name)}) {
        _, parsed := parse_policy(fmt.tprintf("%s%s", head, bad))
        testing.expectf(t, !parsed, "accepted %q", bad)
    }

    // Eco takes no directory that is already there, and deletes none but its own.
    testing.expect(t, create_workspace(name) && !create_workspace(name))
    testing.expect(t, !create_workspace("../out") && !remove_workspace("..") && !remove_workspace("../workspaces"))
    testing.expect(t, eco_check_private_dir(strings.clone_to_cstring(path, context.temp_allocator)) == 1)
    kept := fmt.tprintf("%s/kept", dir)
    testing.expect(t, os.write_entire_file(kept, "mine") == nil && os.write_entire_file(fmt.tprintf("%s/file", path), "x") == nil)
    testing.expect(t, os.make_directory(fmt.tprintf("%s/folder", path)) == nil && os.write_entire_file(fmt.tprintf("%s/folder/file", path), "x") == nil)
    when ODIN_OS != .Windows { // where a link needs a privilege
        testing.expect(t, os.symlink(kept, fmt.tprintf("%s/link", path)) == nil && os.symlink(dir, fmt.tprintf("%s/folder/up", path)) == nil)
    }
    testing.expect(t, remove_workspace(name) && !os.exists(path) && os.exists(kept))
    testing.expect(t, remove_workspace(name), "one that is gone is no failure")
}
