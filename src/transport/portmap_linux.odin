package transport

import "core:os"
import "core:strconv"
import "core:strings"

// The IPv4 gateway of the default route with the lowest metric.
@(private)
portmap_gateway :: proc() -> (gateway: Address) {
    data, err := os.read_entire_file_from_path("/proc/net/route", context.allocator)
    if err != nil { return }
    defer delete(data)
    best := max(u64)
    text := string(data)
    for line in strings.split_lines_iterator(&text) {
        line := line
        fields: [8]string
        count := 0
        for field in strings.fields_iterator(&line) {
            if count < len(fields) { fields[count] = field; count += 1 }
        }
        if count < len(fields) || fields[1] != "00000000" || fields[7] != "00000000" { continue }
        ip := strconv.parse_u64(fields[2], 16) or_continue
        flags := strconv.parse_u64(fields[3], 16) or_continue
        metric := strconv.parse_u64(fields[6], 10) or_continue
        if flags & 3 != 3 || ip == 0 || metric >= best { continue }
        gateway = address_ip4(u8(ip), u8(ip >> 8), u8(ip >> 16), u8(ip >> 24), 5351)
        best = metric
    }
    return
}
