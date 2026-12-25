package eco

import "core:c"
import "core:fmt"
import "core:os"
import "core:sync"
import "core:strings"
import "core:testing"

// ECO_HOME is of the whole process, and tests run at the same time.
@(private) home_mu: sync.Mutex

@(test)
workspaces_are_shares_that_eco_owns :: proc(t: ^testing.T) {
    dir, e := os.make_directory_temp("", "eco-workspace-*", context.temp_allocator)
    testing.expect(t, e == nil)
    if e != nil { return }
    defer _ = os.remove_all(dir)
    // No other test of this package looks for the home of Eco.
    sync.mutex_guard(&home_mu)
    _ = os.set_env("ECO_HOME", dir)
    defer _ = os.unset_env("ECO_HOME")

    guest, owner: [32]byte = 1, 2
    name := "workspace-0123456789ab"
    head := fmt.tprintf("%sworkspace\t%s\trwx\n", POLICY_HEADER, name)
    text := fmt.tprintf("%speer\t%s\tguest\tnone\npeer\t%s\tfull\tnone\ngrant\t%s\t%s\trwxn\n", head, hex_key(guest), hex_key(owner), hex_key(guest), name)
    p, ok := parse_policy(text)
    testing.expect(t, ok)
    if !ok { return }
    path := fmt.tprintf("%s/workspaces/%s", dir, name)
    testing.expect_value(t, policy_text(&p), text)
    testing.expect_value(t, policy_text(&p, "", "share"), fmt.tprintf("share\t%s\t%s\trwx\tworkspace\n", name, path))
    testing.expect_value(t, share_grant(&p, guest, name), Grant{path, 0, WORKSPACE_RIGHTS|CAP_NET})
    // Not even full access gets a tunnel out of one.
    testing.expect_value(t, share_grant(&p, owner, name).mask, WORKSPACE_RIGHTS|CAP_GPU)
    for bad in ([]string{"workspace\tw\n", "workspace\tw\trwxt\n", "workspace\tw\trwxv\n", "workspace\tw\trwxc\n",
                         "workspace\tw\t\n", "workspace\tw\trwx\t0\n", "workspace\t../w\trwx\n", "workspace\t.\trwx\n",
                         "workspace\tw\trwx\t/etc\n", fmt.tprintf("workspace\t%s\trwx\n", name),
                         fmt.tprintf("share\t%s\t%s\tr\n", name, dir), fmt.tprintf("peer\t%s\tguest\tnone\ngrant\t%s\t%s\trwt\n", hex_key(guest), hex_key(guest), name)}) {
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
