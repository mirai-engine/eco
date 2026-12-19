package eco

import "core:os"

agent_exec :: proc(argv: []string) -> int {
    child, err := os.process_start({command = argv[:], stdin = os.stdin, stdout = os.stdout, stderr = os.stderr})
    if err != nil { return error_exit("cannot start eco-agents") }
    state, wait_err := os.process_wait(child)
    if wait_err != nil { return error_exit("cannot wait for eco-agents") }
    return state.exit_code
}
