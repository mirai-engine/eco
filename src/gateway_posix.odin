#+build linux, darwin
package eco

import "core:net"
import "core:sys/posix"

route_connect :: proc(probe: net.UDP_Socket, ip: net.IP4_Address, port: int) -> bool {
    addr := posix.sockaddr_in{sin_family = .INET, sin_port = u16be(port)}
    when ODIN_OS == .Darwin { addr.sin_len = size_of(addr) }
    for i in 0..<4 { ([^]byte)(&addr.sin_addr)[i] = ip[i] }
    if posix.connect(posix.FD(probe), (^posix.sockaddr)(&addr), size_of(addr)) != .OK { return false }
    return true
}
