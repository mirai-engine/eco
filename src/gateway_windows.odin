package eco

import "core:net"
import win "core:sys/windows"

// Adapted from Mirai net/portmap_windows.odin (MIT, The Mirai Authors).
portmap_gateway :: proc(coordinator: net.Endpoint) -> net.Endpoint {
    local := route_ip(coordinator)
    if local == {} { return {} }
    interfaces, err := net.enumerate_interfaces()
    if err != nil { return {} }
    defer net.destroy_interfaces(interfaces)
    for iface in interfaces {
        if .Up not_in iface.link.state { continue }
        for addr in iface.unicast {
            ip, ok := addr.address.(net.IP4_Address)
            if !ok || ip != local { continue }
            for gateway in iface.gateways {
                if gw, v4 := gateway.(net.IP4_Address); v4 && gw != {} {
                    return {address = gw, port = 5351}
                }
            }
        }
    }
    return {}
}

route_connect :: proc(probe: net.UDP_Socket, ip: net.IP4_Address, port: int) -> bool {
    addr := win.sockaddr_in{sin_family = u16(win.AF_INET), sin_port = u16be(port)}
    for i in 0..<4 { ([^]byte)(&addr.sin_addr)[i] = ip[i] }
    if win.connect(win.SOCKET(probe), (^win.SOCKADDR_STORAGE_LH)(&addr), size_of(addr)) != 0 { return false }
    return true
}
