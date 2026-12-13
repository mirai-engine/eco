package eco

import "core:net"
import "core:os"
import "core:strconv"
import "core:strings"

// Adapted from Mirai net/portmap_linux.odin (MIT, The Mirai Authors).
portmap_gateway :: proc(_: net.Endpoint) -> net.Endpoint {
    f, err := os.open("/proc/net/route")
    if err != nil { return {} }
    defer os.close(f)
    buf: [65536]byte
    used := 0
    for used < len(buf) {
        n, e := os.read(f, buf[used:])
        used += n
        if n == 0 || e != nil { break }
    }
    if used == len(buf) { return {} }
    table := string(buf[:used])
    best := max(u64)
    gateway: net.Endpoint
    for line in strings.split_lines_iterator(&table) {
        fields: [8]string
        count := 0
        row := line
        for field in strings.fields_iterator(&row) {
            if count == len(fields) { break }
            fields[count] = field
            count += 1
        }
        if count < 8 || fields[1] != "00000000" || fields[7] != "00000000" { continue }
        ip, a := strconv.parse_u64(fields[2], 16)
        flags, b := strconv.parse_u64(fields[3], 16)
        metric, c := strconv.parse_u64(fields[6], 10)
        if !a || !b || !c || flags&3 != 3 || ip == 0 || metric >= best { continue }
        gateway = {address = net.IP4_Address{u8(ip), u8(ip>>8), u8(ip>>16), u8(ip>>24)}, port = 5351}
        best = metric
    }
    return gateway
}
