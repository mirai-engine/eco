package tray

import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:os"
import "core:slice"
import "core:strings"
import s "vendor:sdl3"
import eco ".."

// Tailscale supplies addresses only. A selection always goes through Eco's
// existing IP form, pairing code comparison and per-device permissions.
Tail_Peer :: struct { name, ip: string }
Tail_Discovery :: struct {
    process: ^s.Process,
    deadline: u64,
    data: []byte,
    used: int,
    peers: [dynamic]Tail_Peer,
    message: string,
}

tail_clear :: proc(d: ^Tail_Discovery) {
    stop(&d.process)
    for p in d.peers { delete(p.name); delete(p.ip) }
    delete(d.peers)
    delete(d.data)
    d^ = {}
}

tail_peers :: proc(data: []byte) -> (list: [dynamic]Tail_Peer, message: string) {
    result, err := json.parse(data, .JSON, false, context.temp_allocator)
    root, ok := result.(json.Object)
    if err != nil || !ok { return nil, "Could not read Tailscale status." }
    state, _ := root["BackendState"].(string)
    if state != "Running" { return nil, "Open Tailscale, sign in and connect, then refresh." }
    peers, _ := root["Peer"].(json.Object)
    for _, item in peers {
        peer, valid := item.(json.Object)
        if !valid { continue }
        online, _ := peer["Online"].(bool)
        if !online { continue }
        dns, _ := peer["DNSName"].(string)
        name, _ := peer["HostName"].(string)
        if at := strings.index_byte(dns, '.'); at > 0 { name = dns[:at] }
        ips, _ := peer["TailscaleIPs"].(json.Array)
        for value in ips {
            ip, _ := value.(string)
            if strings.contains(ip, ":") { continue }
            addr, parsed := net.parse_ip4_address(ip)
            if !parsed || addr[0] != 100 || addr[1] < 64 || addr[1] > 127 { continue }
            if !eco.valid_name(name) { name = fmt.tprintf("peer-%d-%d-%d",addr[1],addr[2],addr[3]) }
            append(&list, Tail_Peer{strings.clone(name), strings.clone(ip)})
            break
        }
    }
    if len(list) == 0 { return nil, "No other computers online. Connect the other computer to the same Tailscale network, then refresh." }
    slice.sort_by(list[:], proc(a,b: Tail_Peer) -> bool { return a.name < b.name })
    return list, "Choose an online device. Open Eco on it and allow connections before pairing."
}

tail_refresh :: proc(a: ^App) {
    d := &a.tail
    tail_clear(d)
    paths: []string
    when ODIN_OS == .Darwin {
        paths = {"/Applications/Tailscale.app/Contents/MacOS/Tailscale", "/opt/homebrew/bin/tailscale", "/usr/local/bin/tailscale"}
    } else when ODIN_OS == .Windows {
        paths = { `C:\Program Files\Tailscale\tailscale.exe` }
    } else {
        paths = {"/usr/bin/tailscale", "/usr/local/bin/tailscale", "/snap/bin/tailscale"}
    }
    for path in paths {
        if !os.exists(path) { continue }
        d.process = spawn(a, .Tailscale, {path, "status", "--json"})
        if d.process != nil { break }
    }
    if d.process == nil {
        d.message = "Tailscale CLI not found. Install Tailscale or enter the other computer’s IP address manually."
        return
    }
    d.deadline = s.GetTicks()+5000
    d.data = make([]byte, 4*1024*1024)
    d.message = "Looking for online Tailscale devices…"
}

poll_tail :: proc(a: ^App, now: u64) {
    d := &a.tail
    if d.process == nil { return }
    code: c.int
    done := s.WaitProcess(d.process, false, &code)
    stream := s.GetProcessOutput(d.process)
    for stream != nil && d.used < len(d.data) {
        n := s.ReadIO(stream, &d.data[d.used], uint(int(len(d.data))-d.used))
        if n == 0 { break }
        d.used += int(n)
    }
    if !done && now < d.deadline && d.used < len(d.data) { return }
    if done { s.DestroyProcess(d.process); d.process = nil }
    else { stop(&d.process) }
    if d.used == len(d.data) { d.message = "Tailscale status too large. Use IP address instead." }
    else if !done || code != 0 { d.message = "Tailscale did not respond. Open Tailscale, connect and refresh." }
    else { d.peers, d.message = tail_peers(d.data[:d.used]) }
    delete(d.data)
    d.data = nil
    a.dirty = true
}

tail_page :: proc(a: ^App, y0: int) -> int {
    y := y0
    if a.tail.process == nil {
        button(a,{a.width-162,y,126,36},"Refresh",{kind=.PairMode,index=3})
    }
    y += max(44,paragraph(a,36,y,a.width-216,a.tail.message))+12
    for peer in a.tail.peers {
        row(a,y,peer.name,peer.ip,"Select",{kind=.TailChoose,key=peer.name,value=peer.ip})
        y += 76
    }
    return y+16
}
