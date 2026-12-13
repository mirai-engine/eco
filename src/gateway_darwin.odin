package eco

import "core:c"
import "core:net"

// Adapted from Mirai net/portmap_darwin.odin (MIT, The Mirai Authors).
foreign import portmap_system "system:System"
foreign portmap_system {
    @(link_name="sysctl")
    portmap_sysctl :: proc(name: [^]c.int, n: c.uint, buf: rawptr, size: ^c.size_t,
                            value: rawptr, length: c.size_t) -> c.int ---
}

portmap_gateway :: proc(_: net.Endpoint) -> net.Endpoint {
    mib := [6]c.int{4, 17, 0, 2, 1, 0} // NET_RT_DUMP for IPv4
    bytes: [65536]byte
    length := c.size_t(len(bytes))
    if portmap_sysctl(raw_data(mib[:]), 6, &bytes, &length, nil, 0) != 0 || length > len(bytes) { return {} }
    offset := 0
    for offset+92 <= int(length) {
        b := bytes[offset:int(length)]
        size := int(get_u16(b))
        if size < 92 || size > len(b) { return {} }
        offset += size
        if get_u32(b[8:])&3 != 3 || get_u32(b[12:])&3 != 3 { continue }
        // The destination and gateway are the first two aligned sockaddrs.
        if size < 100 || b[92] < 8 || b[93] != 2 || get_u32(b[96:]) != 0 { continue }
        i := 92+((int(b[92])+3)&~3)
        if i+8 > size || b[i] < 8 || b[i+1] != 2 || get_u32(b[i+4:]) == 0 { continue }
        ip: net.IP4_Address
        copy(ip[:], b[i+4:i+8])
        return {address = ip, port = 5351}
    }
    return {}
}
