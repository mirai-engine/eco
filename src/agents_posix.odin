#+build !windows
package eco

import "core:sys/posix"
import "core:strings"

agent_exec :: proc(argv: []string) -> int {
    words := make([]cstring, len(argv)+1, context.temp_allocator)
    for arg, i in argv { words[i] = strings.clone_to_cstring(arg, context.temp_allocator) }
    _ = posix.execv(words[0], raw_data(words))
    return error_exit("cannot start eco-agents")
}
