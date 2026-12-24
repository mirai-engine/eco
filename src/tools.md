# Remote tools over MCP

Run a separate Eco process for each host and scope you want an MCP client to use. It speaks
MCP 2025-06-18 over standard input and output. No provider SDK or additional runtime is needed.
All nine tools require a direct path. Check `eco --host lab route` for `udp` before use.

1. Use an existing [paired host and share](README.md). Check the selection and permissions
   with `eco --host lab --share work whoami` and `eco --host lab shares`.
2. Configure your MCP client to launch the local Eco executable with these arguments.
   Adjust the executable path, host alias and share for your machine.

   ```json
   {
     "command": "/usr/local/bin/eco",
     "args": ["--host", "lab", "--share", "work", "tools"]
   }
   ```

3. For Computer Use, launch `eco --host lab tools` with an alias that has no default share.
   The remote host needs the [desktop helper](README.md#desktop-control) and Run mode.
   Permission to watch allows inspection and capture. Permission to control allows input, including
   actions in any focused application. Without full access, Eco Control has to be open there.
   Only connect trusted clients. Screenshots and file contents can be sent to the model provider by
   your MCP client.

`--host` is mandatory. The shell selection and saved default cannot choose the host. An alias's
default share applies unless overridden by `--share`. The server rejects `--pc`. Each call checks
the effective target, including the client identity and pinned peer. If it changes or cannot be
resolved, restart the tools process after verifying the selection. Tool arguments cannot choose
another host or scope. The remote server checks existing grants on the same operations as the
CLI. Tool discovery does not imply permission. No tool requests access or runs shell commands.

## Tools

| Name | Arguments | Result or action |
| --- | --- | --- |
| `eco_list` | `path` | JSON array of names as text, up to 1,024 entries. Use `.` for the root. |
| `eco_read` | `path` | UTF-8 file contents up to 64 KiB, verified with BLAKE3. |
| `eco_write` | `path`, `text` | Create or replace a file with up to 64 KiB of UTF-8. |
| `eco_screen_info` | none | Monitor layout and pointer position as JSON text. |
| `eco_screenshot` | optional `monitor` | JSON metadata and an MCP PNG image. Defaults to the primary monitor. |
| `eco_move` | `x`, `y` | Move the pointer to a pixel in the latest screenshot. |
| `eco_click` | `x`, `y`, optional `button` | Click once. Buttons are `left` (default), `right` and `middle`. |
| `eco_key` | `spec` | Press one key or chord such as `Enter` or `Ctrl+Shift+t`. |
| `eco_type` | `text` | Type 1–4,096 UTF-8 bytes in the focused window. |

A share exposes only the first three tools. Paths are relative to the remote root or share.
String arguments exclude NUL. Monitor IDs and coordinates are integers. Capture before moving
or clicking. Coordinates start at the top left of the returned image, whose longest edge is
at most 1,280 pixels. Eco sends the captured monitor and layout with each pointer action.
Capture again after changing the display layout.

## Transport and checks

Send one UTF-8 JSON-RPC message per line with a maximum of 512 KiB including the newline.
A larger request closes the server. Send `initialize` and `notifications/initialized` before
`tools/list` or `tools/call`. Calls are sequential. The server accepts `ping`, ignores unknown
notifications and exits on EOF. There is no streaming or cancellation. Tool failures return
`isError: true` with a text explanation. Invalid messages and unknown tools return JSON-RPC
errors. If the connection fails or a call times out, inspect the remote state before retrying
a write or input action.

After building Eco, run `python3 src/tools_test.py` on Linux or macOS. It creates temporary
identities, starts private loopback servers and exercises the desktop protocol with a fake
helper. It never controls a real desktop.

On Linux, build the desktop helper and run `python3 -B src/desktop_x11_test.py` with Xvfb
installed. This exercises MCP with the native helper on an isolated two-monitor display and
checks the screenshot pixels and actual pointer, button and keyboard events.
