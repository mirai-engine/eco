package eco

import "core:c"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"

// A sandbox workspace is a folder that Eco makes, empty and private, when an invite for it is used. It is a share
// like any other from then on: the same sandbox and the same checks, and nothing else of ECO_HOME is inside.
WORKSPACE_PREFIX :: "workspace-"
WORKSPACE_RIGHTS :: CAP_READ | CAP_WRITE | CAP_RUN
WORKSPACE_DEPTH :: 100 // directories in one another that Eco deletes, each of them open meanwhile
WORKSPACE_PASSES :: 64

workspace_path :: proc(name: string) -> string {
    home := eco_home()
    return fmt.tprintf("%s/workspaces/%s", home, name) if home != "" else ""
}

// Never one that is already there, as it could hold the files of somebody else.
create_workspace :: proc(name: string) -> bool {
    path := workspace_path(name)
    if path == "" || !valid_name(name) || os.exists(path) { return false }
    parent := strings.clone_to_cstring(path[:len(path)-len(name)-1], context.temp_allocator)
    return eco_ensure_private_dir(parent) == 1 && eco_ensure_private_dir(strings.clone_to_cstring(path, context.temp_allocator)) == 1
}

// The access ended before this. What still runs there gets some seconds to be stopped, as it may hold its files.
remove_workspace :: proc(name: string) -> bool {
    path := workspace_path(name)
    if path == "" || !valid_name(name) { return false }
    if !os.exists(path) { return true }
    root := eco_root(strings.clone_to_cstring(path[:len(path)-len(name)-1], context.temp_allocator))
    if root < 0 { return false }
    defer _ = eco_close(root)
    leaf := strings.clone_to_cstring(name, context.temp_allocator)
    for attempt in 0..<25 {
        if attempt > 0 { time.sleep(200*time.Millisecond) }
        if remove_tree(root, leaf) { return true }
    }
    return false
}

// A guest chose every name in there, and could be changing them. Each step goes from an open directory to an entry
// of it without following a link, so nothing outside can go.
remove_tree :: proc(parent: c.int, name: cstring, depth := 0) -> bool {
    if eco_remove_any(parent, name) == 0 { return true }
    if depth == WORKSPACE_DEPTH { return false }
    // A listing may skip entries while others go, so it takes another look until nothing is left.
    for _ in 0..<WORKSPACE_PASSES {
        dir := eco_open(parent, name, 1)
        if dir < 0 { return false }
        list := eco_directory(dir)
        if list == nil { _ = eco_close(dir); return false }
        whole := true
        for {
            entry: [1025]byte
            n := eco_dir_next(list, raw_data(entry[:]), len(entry)-1)
            whole &&= n >= 0
            if n <= 0 { break }
            whole &&= remove_tree(dir, cstring(&entry[0]), depth+1)
        }
        eco_dir_close(list)
        if !whole { return false }
        if eco_remove_any(parent, name) == 0 { return true }
    }
    return false
}
