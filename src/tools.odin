#+feature dynamic-literals
package eco

import "core:bufio"
import "core:c"
import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"
import "core:unicode/utf8"
import "deps:blake3"
import dw "desktop_wire"

TOOLS_TEXT_MAX :: 64*1024
TOOLS_LINE_MAX :: 512*1024

Tools :: struct {
    alias, share, socket: string,
    catalog: []Tool,
    initialized, ready, changed: bool,
    screen: dw.Meta,
}

Tool :: struct {
    name, description: string,
    fields: [3]string,
}

TOOLS :: []Tool{
    {"eco_list", "List remote names as a JSON array. Use . for the root.", {"path", "", ""}},
    {"eco_read", "Read a remote UTF-8 file up to 64 KiB.", {"path", "", ""}},
    {"eco_write", "Create or replace a remote UTF-8 file up to 64 KiB.", {"path", "text", ""}},
    {"eco_screen_info", "List remote monitors and pointer position.", {}},
    {"eco_screenshot", "Capture a remote monitor (default primary) as PNG.", {"monitor", "", ""}},
    {"eco_move", "Move to a pixel in the latest screenshot.", {"x", "y", ""}},
    {"eco_click", "Click a pixel in the latest screenshot (default left).", {"x", "y", "button"}},
    {"eco_key", "Press one remote key or chord, e.g. Ctrl+Shift+t.", {"spec", "", ""}},
    {"eco_type", "Type 1 to 4096 UTF-8 bytes into the focused remote window.", {"text", "", ""}},
}

tool_list :: proc(server: ^Tools) -> json.Object {
    list := json.Array{}
    for tool in server.catalog {
        properties := json.Object{}
        required := json.Array{}
        for key in tool.fields {
            if key == "" { break }
            property := json.Object{"type" = "string"}
            switch key {
            case "x", "y", "monitor":
                property["type"] = "integer"
                property["minimum"] = json.Integer(0)
                if key == "monitor" { property["maximum"] = json.Integer(dw.DESKTOP_MONITORS_MAX) }
            case "button":
                property["enum"] = json.Array{"left", "right", "middle"}
            }
            properties[key] = property
            if key != "monitor" && key != "button" { append(&required, key) }
        }
        schema := json.Object{"type" = "object", "properties" = properties,
                             "additionalProperties" = false, "required" = required}
        append(&list, json.Object{"name" = tool.name, "description" = tool.description,
                                 "inputSchema" = schema})
    }
    return json.Object{"tools" = list}
}

tool_arguments :: proc(tool: Tool, args: json.Object) -> bool {
    remaining := len(args)
    for key in tool.fields {
        if key == "" { break }
        value, exists := args[key]
        if !exists && (key == "monitor" || key == "button") { continue }
        if key == "monitor" || key == "x" || key == "y" {
            n, ok := value.(json.Integer)
            if !ok || n < 0 || n > dw.DESKTOP_DIM_MAX { return false }
            if key == "monitor" && n > dw.DESKTOP_MONITORS_MAX { return false }
        } else {
            s, ok := value.(string)
            if !ok || strings.index_byte(s, 0) >= 0 { return false }
            if key == "button" {
                if _, valid := dw.parse_button(s); !valid { return false }
            }
        }
        remaining -= 1
    }
    return remaining == 0
}

tool_call :: proc(server: ^Tools, name: string, args: json.Object) -> (string, string, string) {
    // The scoped socket includes the resolved address, identity, peer, grant and share.
    current, ok := resolve_target(server.alias, server.share, true)
    if !ok || current.socket != server.socket || server.changed {
        server.changed = true
        return "", "", "Eco target changed or unavailable. Restart the tools server."
    }
    path, _ := args["path"].(string)
    text, _ := args["text"].(string)
    op: Op
    desktop: []string
    switch name {
    case "eco_read": op = .Read
    case "eco_list": op = .List
    case "eco_write": op = .Write
    case "eco_screen_info": desktop = {"info"}
    case "eco_screenshot":
        server.screen = {}
        monitor, _ := args["monitor"].(json.Integer)
        desktop = {"capture", "--format", "png", "--monitor", fmt.tprint(monitor)}
    case "eco_click", "eco_move":
        m := server.screen
        x, y := args["x"].(json.Integer), args["y"].(json.Integer)
        if m.layout == 0 || x >= i64(m.image_width) || y >= i64(m.image_height) {
            return "", "", "Use coordinates inside the latest eco_screenshot."
        }
        button, _ := args["button"].(string)
        desktop = {name[len("eco_"):], "--layout", fmt.tprint(m.layout), "--monitor",
                   fmt.tprint(m.monitor), "--", fmt.tprint(x), fmt.tprint(y), button}
        if "button" not_in args { desktop = desktop[:len(desktop)-1] }
    case "eco_key": desktop = {"key", "--", args["spec"].(string)}
    case "eco_type": desktop = {"type", "--", text}
    case: return "", "", "unknown tool"
    }
    payload := transmute([]byte)path
    if len(desktop) > 0 {
        req, err := dw.parse_cli(desktop)
        if err != "" { return "", "", err }
        op, payload = Op(req.call), req.payload
    } else if len(path) == 0 || len(path) >= MESSAGE_MAX || len(text) > TOOLS_TEXT_MAX {
        return "", "", "invalid path length or file exceeds 64 KiB"
    }
    return tool_exchange(server, op, payload, transmute([]byte)text)
}

tool_exchange :: proc(server: ^Tools, op: Op, payload, input: []byte) ->
                      (text, image, error: string) {
    fd := dial_local()
    if fd < 0 { return "", "", "Eco client unavailable" }
    defer close_fd(&fd)
    if err := send_command(fd, op, payload); err != "" { return "", "", err }
    output := make([dynamic]byte)
    entries := json.Array{}
    limit := TOOLS_TEXT_MAX
    if op == .Desktop_Capture { limit = dw.DESKTOP_CAPTURE_MAX+dw.DESKTOP_META_SIZE }
    verified, uploaded := false, false
    start := time.tick_now()
    buffer: [MESSAGE_MAX]byte
    for {
        wait := 30*time.Second-time.tick_since(start)
        events := c.int(POLL_READ)
        if wait <= 0 || eco_stopping() != 0 {
            return "", "", "Eco timeout or interruption. Remote outcome may be unknown."
        }
        ready := eco_poll(&fd, &events, 1, c.int(wait/time.Millisecond))
        if ready < 0 { return "", "", "cannot wait for Eco response" }
        if ready == 0 { continue }
        reply := read_local(fd, buffer[:])
        if reply == nil { return "", "", "connection lost. Remote outcome may be unknown." }
        body := reply[1:]
        #partial switch Op(reply[0]) {
        case .Failure:
            if len(body) == 0 || !utf8.valid_string(string(body)) {
                return "", "", "remote failure"
            }
            return "", "", strings.clone(string(body))
        case .Ready:
            if op != .Write || uploaded { return "", "", "unexpected upload" }
            for i := 0; i < len(input); i += MESSAGE_MAX-1 {
                if !send_local(fd, .Upload, input[i:min(len(input), i+MESSAGE_MAX-1)]) {
                    return "", "", "upload stopped"
                }
            }
            digest := blake3.hash(input)
            if !send_local(fd, .Commit, digest[:]) { return "", "", "commit failed" }
            uploaded = true
        case .Entry:
            if op != .List || len(entries) >= 1024 || !utf8.valid_string(string(body)) {
                return "", "", "invalid directory entry or more than 1024 entries"
            }
            append(&entries, strings.clone(string(body)))
        case .Info, .Stdout:
            if len(body) == 0 || verified || len(output)+len(body) > limit ||
               (op != .Read && op != .Desktop_Capture && op != .Desktop_Query) ||
               (Op(reply[0]) == .Info && (op != .Desktop_Capture || len(output) != 0)) {
                return "", "", "invalid or oversized output"
            }
            append(&output, ..body)
        case .Digest:
            digest := blake3.hash(output[:])
            if op != .Read || verified || string(digest[:]) != string(body) {
                return "", "", "BLAKE3 verification failed"
            }
            verified = true
        case .Done:
            if len(body) != 4 || get_u32(body) != 0 { return "", "", "remote operation failed" }
            #partial switch op {
            case .List:
                result, err := json.unparse(entries, {spec = .JSON})
                if err != nil { return "", "", "cannot encode list" }
                return result, "", ""
            case .Read:
                if !verified { return "", "", "missing file digest" }
                if !utf8.valid_string(string(output[:])) { return "", "", "invalid UTF-8 file" }
                return string(output[:]), "", ""
            case .Write:
                if !uploaded { return "", "", "missing upload" }
            case .Desktop_Query:
                info, valid := dw.parse_info(output[:])
                if !valid { return "", "", "invalid desktop info" }
                return dw.format_info(&info, dw.DESKTOP_DEFAULT_DIM), "", ""
            case .Desktop_Capture:
                request, _ := dw.decode_capture(payload)
                request.max_bytes = dw.DESKTOP_CAPTURE_MAX
                if err := dw.check_capture(request, output[:]); err != "" { return "", "", err }
                data, err := base64.encode(output[dw.DESKTOP_META_SIZE:])
                if err != nil { return "", "", "cannot encode screenshot" }
                server.screen, _ = dw.parse_meta(output[:dw.DESKTOP_META_SIZE])
                return dw.format_meta(server.screen), data, ""
            }
            return "ok", "", ""
        case: return "", "", "unexpected Eco response"
        }
    }
}

tool_error :: proc(id: json.Value, code: json.Integer, message: string) -> json.Object {
    return json.Object{"jsonrpc" = "2.0", "id" = id,
                       "error" = json.Object{"code" = code, "message" = message}}
}

tool_message :: proc(server: ^Tools, line: []byte) -> json.Object {
    if strings.index_byte(string(line), 0) >= 0 || !utf8.valid_string(string(line)) {
        return tool_error(nil, -32700, "Parse error")
    }
    value, err := json.parse(line, .JSON, true)
    if err != nil { return tool_error(nil, -32700, "Parse error") }
    request, _ := value.(json.Object)
    method, _ := request["method"].(string)
    id, has_id := request["id"]
    rpc, _ := request["jsonrpc"].(string)
    _, str_id := id.(string)
    _, num_id := id.(json.Integer)
    if rpc != "2.0" || method == "" || (has_id && !str_id && !num_id) {
        return tool_error(nil, -32600, "Invalid Request")
    }
    if !has_id {
        if method == "notifications/initialized" && server.initialized { server.ready = true }
        return nil
    }
    params, valid := request["params"].(json.Object)
    if "params" in request && !valid { return tool_error(id, -32602, "Invalid params") }
    result := json.Object{}
    switch method {
    case "ping":
    case "initialize":
        if server.initialized { return tool_error(id, -32600, "Already initialized") }
        version, _ := params["protocolVersion"].(string)
        if version == "" { return tool_error(id, -32602, "Expected protocolVersion") }
        result = json.Object{
            "protocolVersion" = "2025-06-18",
            "capabilities" = json.Object{"tools" = json.Object{}},
            "serverInfo" = json.Object{"name" = "eco", "version" = "1"},
        }
        server.initialized = true
    case "tools/list", "tools/call":
        if !server.ready { return tool_error(id, -32002, "Server not initialized") }
        if method == "tools/list" { result = tool_list(server); break }
        name, _ := params["name"].(string)
        args, ok := params["arguments"].(json.Object)
        if "arguments" in params && !ok {
            return tool_error(id, -32602, "Expected arguments object")
        }
        found := false
        for tool in server.catalog {
            if name != tool.name { continue }
            if !tool_arguments(tool, args) {
                return tool_error(id, -32602, "Invalid tool arguments")
            }
            found = true
        }
        if !found { return tool_error(id, -32602, "Unknown tool") }
        text, data, error := tool_call(server, name, args)
        content := json.Array{json.Object{"type" = "text", "text" = error if error != "" else text}}
        if data != "" {
            append(&content, json.Object{"type" = "image", "mimeType" = "image/png", "data" = data})
        }
        result = json.Object{"content" = content, "isError" = error != ""}
    case: return tool_error(id, -32601, "Method not found")
    }
    return json.Object{"jsonrpc" = "2.0", "id" = id, "result" = result}
}

tools_cli :: proc(args: []string, alias, share: string) -> int {
    if len(args) != 0 || alias == "" || share == REQUEST_PC {
        return error_exit("usage: eco --host NAME [--share NAME] tools")
    }
    target, ok := resolve_target(alias, share, true)
    pin: [32]byte
    _, granted := client_grant()
    if !ok || target.socket != env("ECO_SOCKET") || target.identity == "" ||
       !decode_key(target.pin, pin[:]) || !granted {
        return error_exit("expected a configured host with client identity and pinned peer")
    }
    server := Tools{alias = alias, share = share, catalog = TOOLS,
                    socket = strings.clone(target.socket)}
    if target.share != "" { server.catalog = server.catalog[:3] }
    defer delete(server.socket)
    reader: bufio.Reader
    bufio.reader_init(&reader, os.to_reader(os.stdin), TOOLS_LINE_MAX)
    defer bufio.reader_destroy(&reader)
    // Only the binding, handshake state and screenshot geometry survive each message.
    context.allocator = context.temp_allocator
    for {
        free_all(context.temp_allocator)
        line, err := bufio.reader_read_slice(&reader, '\n')
        if err == .EOF { return 0 }
        if err != nil { return error_exit("cannot read MCP request or line exceeds 512 KiB") }
        response := tool_message(&server, line)
        if response == nil { continue }
        data, encode_err := json.unparse(response, {spec = .JSON})
        if encode_err != nil { return error_exit("cannot encode MCP response") }
        for len(data) > 0 {
            n, write_err := os.write(os.stdout, transmute([]byte)data)
            if write_err != nil || n == 0 { return 125 }
            data = data[n:]
        }
        if n, _ := os.write(os.stdout, []byte{'\n'}); n != 1 { return 125 }
    }
}
