package transport

import "core:net"

// The IPv4 gateway of the interface that reaches the internet.
@(private)
portmap_gateway :: proc() -> Address {
    local, _ := address_to_endpoint(address_local(.IP4, 1))
    interfaces, err := net.enumerate_interfaces()
    if err != nil { return {} }
    defer net.destroy_interfaces(interfaces)
    for face in interfaces {
        for lease in face.unicast {
            if lease.address != local.address { continue }
            for gateway in face.gateways {
                if ip, ok := gateway.(net.IP4_Address); ok && ip != {} { return address_ip4(ip[0], ip[1], ip[2], ip[3], 5351) }
            }
        }
    }
    return {}
}
