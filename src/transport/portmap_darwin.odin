package transport

import "core:sys/darwin"
import "core:sys/posix"

// The IPv4 gateway of the default route, from the kernel's routing table.
@(private)
portmap_gateway :: proc() -> Address {
    mib := [?]i32{4, 17, 0, i32(posix.AF.INET), 1, 0} // CTL_NET, PF_ROUTE, 0, AF_INET, NET_RT_DUMP
    table: [64 << 10]u8
    length := uint(len(table))
    if darwin.syscall_sysctl(&mib[0], len(mib), &table, &length, nil, 0) != 0 || length > len(table) { return {} }
    HEADER :: 92 // size_of(rt_msghdr)
    rest := table[:length]
    for len(rest) > HEADER {
        size := int((^u16)(&rest[0])^)
        if size < HEADER || size > len(rest) { return {} }
        message := rest[:size]
        rest = rest[size:]
        flags, present := (^u32)(&message[8])^, (^u32)(&message[12])^
        // Up, through a gateway, and with a destination and a gateway.
        if flags & 3 != 3 || present & 3 != 3 { continue }
        names := message[HEADER:]
        if len(names) < 16 { continue }
        // The default route's destination is zero, cut to the length it says.
        for b in names[2:clamp(int(names[0]), 2, 16)] { if b != 0 { names = nil; break } }
        if names == nil { continue }
        names = names[max((int(names[0])+3) & ~int(3), 4):]
        if len(names) >= 8 && names[0] >= 8 && names[1] == u8(posix.AF.INET) {
            return address_ip4(names[4], names[5], names[6], names[7], 5351)
        }
    }
    return {}
}
