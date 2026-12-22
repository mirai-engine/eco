package tray

import "core:strings"
import "core:testing"
import eco ".."

@(test)
tail_discovery_filters_and_sorts :: proc(t: ^testing.T) {
    status :: `{"BackendState":"Running",
        "Self":{"Online":true,"HostName":"self","TailscaleIPs":["100.64.0.7"]},
        "Peer":{
            "p":{"Online":true,"HostName":"My Desktop","DNSName":"work.tail.test.","TailscaleIPs":["fd7a::1","100.127.3.4"]},
            "q":{"Online":true,"HostName":"lab","TailscaleIPs":["100.64.0.1"]},
            "r":{"Online":false,"HostName":"offline","TailscaleIPs":["100.64.0.2"]},
            "s":{"Online":true,"HostName":"bad","TailscaleIPs":["192.168.0.1","100.128.0.1","100.63.0.3","100.64.0.1:333"]},
            "t":{"Online":true,"HostName":"v6","TailscaleIPs":["fd7a::2"]}
        }}`
    d: Tail_Discovery
    defer tail_clear(&d)
    d.peers,d.message = tail_peers(transmute([]byte)string(status))
    testing.expect(t,len(d.peers)==2)
    if len(d.peers)!=2 { return }
    testing.expect(t,d.peers[0] == Tail_Peer{"lab","100.64.0.1"})
    testing.expect(t,d.peers[1] == Tail_Peer{"work","100.127.3.4"})
}

@(test)
tail_unavailable :: proc(t: ^testing.T) {
    for raw in ([]string{"bad", `{"BackendState":"NeedsLogin"}`, `{"BackendState":"Running","Peer":null}`}) {
        d: Tail_Discovery
        d.peers,d.message = tail_peers(transmute([]byte)raw)
        testing.expect(t,len(d.peers)==0 && d.message!="")
        tail_clear(&d)
    }
}

@(test)
tail_choose_only_fills_form :: proc(t: ^testing.T) {
    a := App{page=.Devices, adding=true, pair_mode=3}
    defer delete(a.address)
    defer delete(a.alias)
    defer delete(a.message)
    defer delete(a.result)
    choice := Intent{kind=.TailChoose,key="build",value="100.64.0.1"}
    dispatch(&a,choice)
    testing.expect(t,a.pair_mode==2 && a.alias=="build" && a.address=="100.64.0.1:8443")
    testing.expect(t,a.task.process==nil && a.server==nil)
    a.hosts = []eco.Host{{name="build", address="192.168.1.2:8443"}}
    a.pair_mode = 3
    dispatch(&a,choice)
    testing.expect(t,a.alias=="" && strings.contains(a.message,"already in use"))
}
