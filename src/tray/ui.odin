package tray

import "core:c"
import "core:fmt"
import "core:math"
import "core:os"
import "core:strings"
import s "vendor:sdl3"
import t "vendor:sdl3/ttf"
import eco ".."

Box :: struct {x, y, w, h: int}
Hit :: struct {rect: Box, intent: Intent}

bg :: 0x0b1415
panel :: 0x122022
line :: 0x2b4041
ink :: 0xf1faf8
muted :: 0xa1b7b6
accent :: 0x48edc4
control_bg :: 0x1b2e30
hover_bg :: 0x294344
warn :: 0xffc26d
danger :: 0xff9c9c

open_fonts :: proc(a: ^App) -> bool {
    paths := []string{eco.env("ECO_TRAY_FONT"), "/usr/share/fonts/inter/InterVariable.ttf",
        "/usr/share/fonts/Adwaita/AdwaitaSans-Regular.ttf",
        "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf", "/usr/share/fonts/TTF/DejaVuSans.ttf",
        "/usr/share/fonts/noto/NotoSans-Regular.ttf", "/usr/share/fonts/noto/NotoSans[wght].ttf", "/usr/share/fonts/google-noto/NotoSans-Regular.ttf",
        "/usr/share/fonts/TTF/Hack-Regular.ttf"}
    when ODIN_OS == .Darwin { paths = {paths[0], "/System/Library/Fonts/Helvetica.ttc"} }
    when ODIN_OS == .Windows { paths = {paths[0], fmt.tprintf("%s/Fonts/segoeui.ttf", eco.env("WINDIR"))} }
    for path in paths {
        if path == "" || !os.exists(path) { continue }
        for &font in a.fonts {
            font = t.OpenFont(z(path), 15)
            if font == nil { return false }
            t.SetFontHinting(font, .LIGHT)
        }
        return true
    }
    return false
}

inside :: proc(r: Box, x, y: int) -> bool {
    return x >= r.x && x < r.x+r.w && y >= r.y && y < r.y+r.h
}

px :: proc(a: ^App, n: int) -> f32 { return f32(n)*a.scale }

fill :: proc(a: ^App, r: Box, color: u32, round := false, radius := 7) {
    if r.y+r.h < 0 || r.y > a.height { return }
    _ = s.SetRenderDrawColor(a.renderer, u8(color>>16), u8(color>>8), u8(color), 255)
    box := s.FRect{px(a,r.x), px(a,r.y), px(a,r.w), px(a,r.h)}
    if round {
        rad := int(px(a,min(radius,r.w/2,r.h/2)))
        for i in 0..<rad {
            dy := f32(rad-i)-0.5
            dx := math.round(f32(rad)-math.sqrt(f32(rad*rad)-dy*dy))
            row := s.FRect{box.x+dx, box.y+f32(i), box.w-2*dx, 1}
            _ = s.RenderFillRect(a.renderer, &row)
            row.y = box.y+box.h-f32(i+1)
            _ = s.RenderFillRect(a.renderer, &row)
        }
        box.y += f32(rad)
        box.h -= f32(2*rad)
        if box.h <= 0 { return }
    }
    _ = s.RenderFillRect(a.renderer, &box)
}

text :: proc(a: ^App, r: Box, label: string, color: u32 = ink, font := 1, center := false) {
    if label == "" || r.w <= 0 || r.y+r.h < 0 || r.y > a.height { return }
    f := a.fonts[font]
    value := label
    n: c.size_t
    limit := i32(px(a,r.w))
    if t.MeasureString(f, raw_data(value), uint(len(value)), limit, nil, &n) && int(n) < len(value) {
        if !t.MeasureString(f, raw_data(value), uint(len(value)), max(1,limit-18), nil, &n) { return }
        value = fmt.tprintf("%s…", value[:n])
    }
    txt := t.CreateText(a.engine, f, raw_data(value), uint(len(value)))
    if txt == nil { return }
    defer t.DestroyText(txt)
    _ = t.SetTextColor(txt, u8(color>>16), u8(color>>8), u8(color), 255)
    w, h: i32
    _ = t.GetTextSize(txt, &w, &h)
    x := px(a,r.x)
    if center { x += f32((limit-w)/2) }
    _ = t.DrawRendererText(txt, x, px(a,r.y)+f32((i32(px(a,r.h))-h)/2))
}

hit_area :: proc(a: ^App, rect: Box, intent: Intent) -> bool {
    r := rect
    if a.top != 0 {
        end := min(r.y+r.h, a.height-44)
        r.y = max(r.y, a.top)
        r.h = end-r.y
        if r.h <= 0 { return false }
    }
    append(&a.hits, Hit{r, intent})
    return inside(r,a.mx,a.my)
}

button :: proc(a: ^App, r: Box, label: string, intent: Intent, color: u32 = ink, active := false) {
    hover := hit_area(a,r,intent)
    if active || hover || color == ink {
        fill(a,r,(0x90ffdf if hover else accent) if active else (hover_bg if hover else control_bg),true,9)
    }
    text(a, {r.x+5,r.y,r.w-10,r.h}, label, bg if active else color, 1, true)
}

field :: proc(a: ^App, r: Box, target: ^string, hint: string) {
    _ = hit_area(a,r,{kind=.Edit, field=target})
    focused := a.focus == target
    fill(a, r, accent if focused else line, true)
    fill(a, {r.x+1,r.y+1,r.w-2,r.h-2}, 0x24423f if focused && a.selected else panel, true)
    value := target^
    if focused && !a.selected { value = fmt.tprintf("%s|", value) }
    text(a, {r.x+11,r.y,r.w-22,r.h}, value if value != "" else hint, ink if value != "" else muted)
}

segment :: proc(a: ^App, r: Box, labels: []string, selected: int, kind: Action) {
    fill(a,r,control_bg,true,10)
    for label, i in labels {
        x := r.x+3+i*(r.w-6)/len(labels)
        width := r.x+3+(i+1)*(r.w-6)/len(labels)-x
        part := Box{x,r.y+3,width,r.h-6}
        hover := hit_area(a,part,{kind=kind,index=i})
        if selected == i || hover { fill(a,part,0x28524a if selected==i else hover_bg,true) }
        text(a,part,label,accent if i==selected else ink,0,true)
    }
}

toggle :: proc(a: ^App, r: Box, label: string, intent: Intent, on: bool) {
    hover := hit_area(a,r,intent)
    x,y := r.x+r.w-54,r.y+r.h/2-10
    text(a,{r.x+18,r.y,r.w-78,r.h},label,accent if hover else ink)
    fill(a,{x,y,36,20}, accent if on else 0x506667,true,10)
    fill(a,{x+(19 if on else 3),y+3,14,14},bg if on else ink,true)
}

heading :: proc(a: ^App, y: int, label: string, action := "", intent := Intent{}, primary := false) {
    text(a,{36,y,a.width-234,42},label,ink,2)
    if action != "" { button(a,{a.width-184,y,148,40},action,intent,muted,primary) }
}

row :: proc(a: ^App, y: int, title, subtitle, value: string, intent: Intent) {
    w := a.width
    r := Box{36,y,w-72,76}
    hover := hit_area(a,r,intent)
    if hover { fill(a,r,panel,true,10) }
    text(a,{52,y+10,w-340,30},title,accent if hover else ink)
    text(a,{52,y+40,w-140,24},subtitle,muted,0)
    text(a,{w-282,y+10,190,30},value,muted,0,true)
    text(a,{w-78,y+15,26,42},"›",accent if hover else muted,2,true)
    fill(a,{52,y+75,w-104,1},line)
}

settings_page :: proc(a: ^App, y0: int) -> int {
    y,w := y0,a.width
    local := a.page == .Server
    heading(a,y,"Server settings" if local else "Local terminal","Cancel",{kind=.Settings})
    y += 74
    if local {
        text(a,{36,y,152,40},"Listen address",muted)
        field(a,{200,y,w-236,40},&a.draft_address,"IP:port")
        y += 54
    }
    text(a,{36,y,156,40},"Root directory" if local else "Terminal",muted)
    field(a,{200,y,w-236,40},&a.draft_path,"Absolute path" if local else "Terminal and options")
    y += 58
    if local { text(a,{36,y,w-72,24},"Keep private files outside shared folders.",muted,0) }
    else { text(a,{36,y,w-72,24},"Ctrl+] detaches. Your terminal may keep scrollback.",muted,0) }
    button(a,{w-208,y+48,172,40},"Save and restart" if local && a.server!=nil else "Save",
           {kind=.Save},ink,true)
    return y+112
}

server_page :: proc(a: ^App, y0: int) -> int {
    if a.settings { return settings_page(a,y0) }
    y,w := y0,a.width
    running := a.server != nil
    external := a.status.mode != "" && !running
    heading(a,y,"This computer","" if external else ("Stop server" if running else "Start server"),
            {kind=.Server},!running)
    y += 58
    if external {
        text(a,{36,y,w-72,38},"Managed outside Eco Control",muted)
    } else {
        row(a,y,"Server settings",fmt.tprintf("%s    ·    %s",a.cfg.address,a.cfg.root),"",{kind=.Settings})
    }
    y += 92
    text(a,{36,y,150,40},"Access mode")
    selected := 0
    for mode,i in modes { if a.cfg.mode == mode { selected = i } }
    segment(a,{w-466,y,430,40},{"Read","Write","Tunnel","Run"},selected,.Mode)
    y += 68
    fill(a,{36,y,w-72,54},panel,true,12)
    toggle(a,{36,y,w-72,54},"Remote agent access",{kind=.Expose},running && a.status.mode=="Run")
    y += 62
    if selected == 3 {
        text(a,{36,y,w-72,24},"Full PC access includes your desktop and commands as your user.",warn,0)
    }
    y += 50
    text(a,{36,y,w-72,26},"Startup",muted,0)
    y += 34
    fill(a,{36,y,w-72,108},panel,true,12)
    toggle(a,{36,y,w-72,54},"Open Eco at login",{kind=.Login},a.login)
    fill(a,{54,y+54,w-108,1},line)
    toggle(a,{36,y+54,w-72,54},"Start server when Eco opens",{kind=.Auto},a.cfg.server)
    return y+112
}

right_names :: [?]string{"Read","Write","Run","Tunnel","View only","GPU"}

rights_summary :: proc(mask: u8) -> string {
    if mask == eco.CAP_READ { return "Read only" }
    if mask == eco.CAP_READ|eco.CAP_WRITE { return "Read & write" }
    result := ""
    for label,i in right_names {
        if mask & (u8(1)<<uint(i)) != 0 {
            result = label if result == "" else fmt.tprintf("%s, %s",result,label)
        }
    }
    return result
}

rights_editor :: proc(a: ^App, y0: int, intent: Intent, revoke := false) -> int {
    y,w := y0,a.width
    text(a,{36,y,132,42},"Access")
    segment(a,{176,y,w-212,42},{"Read only","Read & write","Custom"},
            2 if a.custom else (0 if a.rights==1 else 1),.Access)
    y += 60
    if a.custom {
        width := (w-212)/2
        fill(a,{176,y,width*2,138},panel,true,12)
        for label,i in right_names {
            if u8(1)<<uint(i) == eco.CAP_VIEW { continue }
            x := 176+width*(i/3)
            pos := 1 if i==5 else i%3
            if pos != 0 { fill(a,{x+16,y+46*pos,width-32,1},line) }
            bit := u8(1)<<uint(i)
            title := "GPU (requires Run)" if bit == eco.CAP_GPU && a.rights & eco.CAP_RUN == 0 else label
            toggle(a,{x,y+46*pos,width,46},title,{kind=.Right,index=i},a.rights & bit != 0)
        }
        y += 156
    }
    if intent.kind == .Grant {
        text(a,{36,y,132,42},"Grant for")
        durations := ttl_labels
        segment(a,{176,y,w-212,42},durations[:],a.ttl,.TTL)
        y += 58
    }
    if a.rights & eco.CAP_TUNNEL != 0 {
        text(a,{36,y,w-72,24},"Tunnel access extends beyond this folder.",warn,0)
        y += 30
    }
    if a.rights == 0 {
        text(a,{36,y,w-72,24},"Select at least one permission.",warn,0)
        y += 30
    }
    fill(a,{36,y+8,w-72,1},line)
    y += 28
    if intent.kind == .Preset {
        button(a,{28,y,148,40},"Stop sharing",{kind=.Remove,key=intent.value},danger)
    } else if revoke {
        button(a,{28,y,148,40},"Revoke access",{kind=.Revoke,key=intent.key,value=intent.value},danger)
    }
    if a.rights != 0 {
        button(a,{w-200,y,164,40},"Save changes" if intent.kind==.Preset else "Save access",intent,ink,true)
    }
    return y+64
}

shares_page :: proc(a: ^App, y0: int) -> int {
    y,w := y0,a.width
    back := Intent{kind=.Page,index=int(Page.Shares)}
    if a.adding {
        heading(a,y,"Share a folder","Cancel",back)
        y += 72
        text(a,{36,y,126,42},"Folder name",muted)
        field(a,{176,y,w-212,42},&a.share,"Name guests will request")
        y += 60
        text(a,{36,y,126,42},"Local path",muted)
        field(a,{176,y,w-332,42},&a.folder,"Local folder path")
        button(a,{w-146,y,110,42},"Browse",{kind=.Browse})
        text(a,{176,y+60,w-212,26},"Choose each guest’s permissions in Devices.",muted,0)
        button(a,{w-200,y+112,164,40},"Share folder",{kind=.Add},ink,true)
        return y+182
    }
    if share := eco.find_share(&a.policy,a.grant); share != nil {
        heading(a,y,share.name,"All folders",back)
        text(a,{36,y+44,w-72,26},share.path,muted,0)
        text(a,{36,y+94,w-72,28},"New requests",accent)
        text(a,{176,y+94,w-212,28},"Each request can be approved once or always.",muted,0)
        return rights_editor(a,y+142,{kind=.Preset,value=share.name})
    }
    heading(a,y,"Shared folders","Add folder",{kind=.New},true)
    y += 72
    if len(a.policy.shares)==0 {
        text(a,{36,y,w-72,36},"Add a folder so guests can request it by name.",muted)
        return y+52
    }
    for share in a.policy.shares {
        info := rights_summary(share.mask)
        if len(info)>28 { info = "Custom" }
        row(a,y,share.name,share.path,info,{kind=.Select,value=share.name})
        y += 76
    }
    return y+16
}

time_left :: proc(expiry, now: u64) -> string {
    if expiry == 0 { return "No expiry" }
    if expiry <= now { return "Expired" }
    minutes := (expiry-now+59)/60
    if minutes >= 1440 && minutes%1440 == 0 { return fmt.tprintf("%dd left",minutes/1440) }
    if minutes >= 1440 { return fmt.tprintf("%dd %dh left",minutes/1440,minutes%1440/60) }
    if minutes >= 60 && minutes%60 == 0 { return fmt.tprintf("%dh left",minutes/60) }
    if minutes >= 60 { return fmt.tprintf("%dh %dm left",minutes/60,minutes%60) }
    return fmt.tprintf("%d min left",minutes)
}

agent_grant_row :: proc(a: ^App, y: int, grant: eco.Agent_Grant, once: bool) {
    duration := "This connection" if once else time_left(grant.expiry,eco.unix_now())
    share := grant.share if grant.share != "" else "Any granted folder"
    stats := "Limits hidden" if grant.no_usage else "Limits shared"
    text(a,{36,y,a.width-260,26},fmt.tprintf("%s   ·   %s",share,grant.providers))
    text(a,{36,y+27,a.width-260,24},fmt.tprintf("%s   ·   %s",duration,stats),muted,0)
    if once {
        button(a,{a.width-220,y+6,184,38},"End agent access",
               {kind=.Answer,key=fmt.tprintf("end-agents\t%s",a.peer)},danger)
    } else {
        button(a,{a.width-220,y+6,184,38},"Revoke agents",{kind=.RevokeAgents,key=a.peer},danger)
    }
}

device_page :: proc(a: ^App, y0: int, peer: ^eco.Trust_Entry, trusted: bool) -> int {
    y,w := y0,a.width
    key := a.peer
    if share := eco.find_share(&a.policy,a.grant); !trusted && share != nil {
        heading(a,y,share.name,"Back to device",{kind=.Select,key=key})
        text(a,{36,y+48,w-72,30},fmt.tprintf("Access for %s    ·    %s",eco.trust_label(peer),key[:12]),accent)
        return rights_editor(a,y+110,{kind=.Grant,key=key,value=share.name},
                             eco.rule_index(&a.policy,peer.key,share.name)>=0)
    }
    heading(a,y,eco.trust_label(peer),"All devices",{kind=.Page,index=int(Page.Devices)})
    text(a,{36,y+44,w-72,26},fmt.tprintf("%s   ·   %s", "Trusted" if trusted else "Guest",key[:12]),muted,0)
    y += 92
    if scope := a.status.once[key]; scope != "" {
        text(a,{36,y,w-260,38},fmt.tprintf("This session    ·    %s",scope),accent)
        button(a,{w-220,y,184,38},"End session access",{kind=.Answer,key=fmt.tprintf("end-once\t%s",key)},danger)
        y += 52
    }
    if i := eco.peer_index(&a.policy,peer.key); i>=0 && a.policy.peers[i].view_only {
        text(a,{36,y,w-260,38},"View only allowed",accent)
        button(a,{w-220,y,184,38},"Revoke view",{kind=.RevokeView,key=key},danger)
        y += 52
    }
    if i := eco.peer_index(&a.policy,peer.key); i>=0 && !trusted && !a.policy.peers[i].view_only {
        grant := a.policy.peers[i].agents
        alias := ""
        for h in a.hosts {
            if a.peer_by_address[h.address] == key { alias = h.name; break }
        }
        once := a.status.agent_once[key]
        if grant != {} || alias != "" || once != {} {
            text(a,{36,y,w-72,26},"Agents on this computer",accent)
            y += 32
            if once != {} {
                agent_grant_row(a,y,once,true)
            } else if grant != {} {
                agent_grant_row(a,y,grant,false)
            } else if a.confirm_agents {
                text(a,{36,y,w-72,26},"This guest can send prompts, spend quota and see subscription limits.",warn,0)
                y += 34
                text(a,{36,y,132,42},"Guest folder")
                field(a,{176,y,w-212,42},&a.manual_share,"Any folder this guest shares with you")
                y += 54
                labels := agent_labels
                text(a,{36,y,132,42},"Duration")
                segment(a,{176,y,w-212,42},labels[1:],a.manual_period,.ManualPeriod)
                y += 54
                button(a,{36,y,120,38},"Cancel",{kind=.Select,key=key})
                if a.manual_share == "" || eco.valid_name(a.manual_share) {
                    button(a,{w-220,y,184,38},"Allow all three",{kind=.AllowAgents,key=key,value=alias},ink,true)
                } else {
                    text(a,{176,y,w-212,38},"Enter a folder name as shown in Eco, without its path.",warn,0)
                }
            } else {
                text(a,{36,y,w-260,38},"Codex, Claude Code and Antigravity")
                button(a,{w-220,y,184,38},"Share agents…",{kind=.ConfirmAgents,key=key})
            }
            y += 64
        }
    }
    if trusted {
        text(a,{36,y,w-72,32},"Trusted devices have access up to the server’s access mode.",muted)
        y += 54
    } else {
        text(a,{36,y,w-72,26},"Folder access",accent)
        y += 32
        if len(a.policy.shares)==0 { text(a,{36,y,w-72,42},"Add a folder in Folders first.",muted); y += 54 }
        for share in a.policy.shares {
            access, expiry := "No access", "Grant access"
            if j := eco.rule_index(&a.policy,peer.key,share.name); j >= 0 {
                rule := a.policy.rules[j]
                access, expiry = rights_summary(rule.mask), time_left(rule.expiry,eco.unix_now())
            }
            row(a,y,share.name,access,expiry,{kind=.Select,key=key,value=share.name})
            y += 76
        }
    }
    y += 22
    button(a,{36,y,168,40},"Make guest" if trusted else "Make trusted",
           {kind=.Role,key=key,value="guest" if trusted else "trusted"})
    button(a,{w-196,y,160,40},"Revoke device",{kind=.Forget,key=key},danger)
    return y+64
}

is_trusted :: proc(a: ^App, peer: ^eco.Trust_Entry) -> bool {
    i := eco.peer_index(&a.policy,peer.key)
    return !a.policy.enabled || (i>=0 && a.policy.peers[i].trusted)
}

devices_page :: proc(a: ^App, y0: int) -> int {
    y,w := y0,a.width
    if a.peer != "" {
        for &peer in a.peers {
            if a.peer==eco.hex_key(peer.key) && eco.trust_active(&peer,eco.unix_now()) {
                return device_page(a,y0,&peer,is_trusted(a,&peer))
            }
        }
    }
    if a.adding || a.host != "" { return remote_page(a,y0) }
    heading(a,y,"Devices","Pair computer",{kind=.New},true)
    y += 62
    for h in a.hosts {
        both := a.peer_by_address[h.address]!=""
        selected := a.current==h.name || strings.has_prefix(a.current,fmt.tprintf("%s/",h.name))
        address := h.address if h.share=="" else fmt.tprintf("%s   /   %s",h.address,h.share)
        label := "Two-way" if both else "Connect"
        if selected { label = fmt.tprintf("%s   ·   Default",label) }
        row(a,y,h.name,address,label,{kind=.Host,key=h.name})
        y += 76
    }
    for &peer in a.peers {
        if !eco.trust_active(&peer,eco.unix_now()) { continue }
        key := eco.hex_key(peer.key)
        if a.paired[key] { continue }
        trusted := is_trusted(a,&peer)
        sessions := a.status.sessions[key]
        info := fmt.tprintf("%s   ·   %d %s",key[:12],sessions,"session" if sessions==1 else "sessions")
        row(a,y,eco.trust_label(&peer),info,"Trusted" if trusted else "Guest",{kind=.Select,key=key})
        y += 76
    }
    if y == y0+62 { text(a,{36,y,w-72,36},"No paired devices yet.",muted); y += 44 }
    if len(a.jobs)>0 { y += 28; text(a,{36,y,w-72,38},"Active jobs",ink,2); y += 46 }
    for job in a.jobs {
        row(a,y,fmt.tprintf("%s   %s","Terminal" if job.tty else "Job",job.id[:12]),
            fmt.tprintf("Owner   %s",job.owner[:12]),"Details",{kind=.Inspect,key=job.path})
        y += 76
        if job.path==a.inspected {
            text(a,{36,y,w-72,32},job.owner,muted,0)
            text(a,{36,y+32,w-240,38},job.path,muted,0)
            button(a,{w-184,y+32,148,38},"Stop job",{kind=.Kill,key=job.path},danger)
            y += 78
        }
    }
    return y+16
}

pair_by_code :: proc(a: ^App, y0: int, busy: bool) -> int {
    y, w := y0, a.width
    if a.status.invitation != "" {
        code, seconds := a.status.invitation, a.status.seconds
        fill(a, {36, y, w-72, 116}, panel, true, 12)
        text(a, {56, y+14, w-306, 26}, "Internet invitation" if code[0] == 'W' else "Local network invitation", accent, 0)
        text(a, {56, y+48, w-306, 42}, code, ink, 2)
        text(a, {w-225, y+14, 166, 26}, fmt.tprintf("Expires in %d:%02d", seconds/60, seconds%60), muted, 0, true)
        button(a, {w-225, y+50, 166, 38}, "Cancel code", {kind = .Answer, key = "invite\tcancel"}, danger)
        text(a, {36, y+132, w-72, 26}, "On the other computer, open Devices > Pair computer > Enter code.", ink, 0)
        text(a, {36, y+162, w-72, 26}, "Compare the verification digits on both screens before approving.", muted, 0)
        return y+204
    }
    if a.status.pending.code != "" {
        text(a, {36, y, w-72, 36}, "Check both screens and respond to the request above.", muted)
        return y+56
    }
    if a.pair_mode == 0 {
        text(a, {36, y, w-72, 34}, "Where is the other computer?", ink)
        y += 48
        row(a, y, "Same network", "Find this computer on your LAN without a coordinator.", "Create LAN code",
            {kind = .Answer, key = "invite\tlan"})
        row(a, y+76, "Another network", "Both devices need access to the same Eco coordinator.", "Create internet code",
            {kind = .Answer, key = "invite\tinternet"})
        text(a, {36, y+172, w-72, 26}, "Each code works once and expires in five minutes. Pairing grants guest access only.", muted, 0)
        return y+216
    }
    if busy { return y }
    text(a, {36, y, 140, 42}, "Code", muted)
    field(a, {176, y, w-212, 42}, &a.invite_input, "Eight characters from the other computer")
    y += 58
    text(a, {36, y, 140, 42}, "Name", muted)
    field(a, {176, y, w-212, 42}, &a.alias, "Optional name for this computer in Devices")
    y += 62
    text(a, {36, y, w-254, 40}, "You’ll verify the pairing on the other computer.", muted, 0)
    button(a, {w-196, y, 160, 40}, "Connect", {kind = .Join}, ink, true)
    return y+56
}

remote_page :: proc(a: ^App, y0: int) -> int {
    if a.settings { return settings_page(a,y0) }
    y,w := y0,a.width
    back := Intent{kind=.Page,index=int(Page.Devices)}
    busy := a.task.process != nil
    if a.adding {
        heading(a, y, "Pair a computer", "Cancel" if busy else "All devices", {kind = .Cancel} if busy else back)
        y += 72
        both := a.server != nil && a.status.mode != ""
        if both {
            if a.status.invitation == "" && a.status.pending.code == "" && !busy {
                segment(a, {36, y, w-72, 44}, {"Create code", "Enter code", "IP address"}, a.pair_mode, .PairMode)
                y += 68
            }
            if a.pair_mode != 2 || a.status.invitation != "" || a.status.pending.code != "" {
                y = pair_by_code(a, y, busy)
            }
        }
        if !both || a.pair_mode == 2 && a.status.invitation == "" && a.status.pending.code == "" {
            text(a, {36, y, 140, 42}, "Name", muted)
            field(a, {176, y, w-212, 42}, &a.alias, "Computer alias")
            y += 60
            text(a, {36, y, 140, 42}, "Address", muted)
            field(a, {176, y, w-212, 42}, &a.address, "IP:port")
            if !busy {
                text(a, {36, y+68, w-256, 40}, "Each side approves access separately." if both else "Start your server to pair by code.", muted, 0)
                button(a, {w-200, y+68, 164, 40}, "Pair both ways" if both else "Pair", {kind = .Pair}, ink, true)
            }
            y += 130
        }
    } else if a.host != "" {
        heading(a,y,a.host,"All devices",back)
        y += 46
        for h in a.hosts {
            if h.name != a.host { continue }
            address := h.address if h.share=="" else fmt.tprintf("%s   /   %s",h.address,h.share)
            text(a,{36,y,w-270,30},address,muted,0)
            selected := a.current==h.name || strings.has_prefix(a.current,fmt.tprintf("%s/",h.name))
            if selected { text(a,{w-184,y,148,30},"Default",accent,0,true) }
            else { button(a,{w-184,y,148,32},"Set default",{kind=.Default,key=h.name},accent) }
            y += 58
            button(a,{36,y,176,42},"Control desktop",{kind=.Control,key=h.name},ink,true)
            button(a,{224,y,128,42},"View only",{kind=.View,key=h.name})
            button(a,{364,y,132,42},"Remote shell",{kind=.Shell,key=h.name})
            button(a,{w-184,y,148,42},"Close" if a.request_host==h.name else "Request access",
                   {kind=.Shares,key=h.name},accent)
            y += 72
            if a.request_host==h.name {
                button(a,{36,y,162,40},"Request full PC",{kind=.PC,key=h.name})
                text(a,{216,y,w-252,40},"Includes the desktop and command execution.",muted,0)
                y += 54
                if h.share=="" {
                    field(a,{36,y,w-414,40},&a.request_name,"Folder name")
                    button(a,{w-366,y,140,40},"Use folder",{kind=.Scope,key=h.name})
                    button(a,{w-212,y,176,40},"Request access",{kind=.Request,key=h.name},ink,true)
                } else {
                    text(a,{36,y,w-280,40},fmt.tprintf("Using %s",h.share))
                    button(a,{w-212,y,176,40},"Clear selection",{kind=.Scope,key=h.name,value="clear"})
                }
                y += 64
            }
            fill(a,{36,y,w-72,1},line)
            y += 26
            text(a,{36,y,150,42},"Remote agent")
            segment(a,{188,y,w-460,42},{"GPT","Gemini","Claude"},int(a.cfg.agent),.Provider)
            button(a,{w-248,y,212,42},"Open agent terminal",{kind=.Agent,key=h.name})
            y += 54
            button(a,{24,y,178,38},"Terminal settings",{kind=.Settings},muted)
            if a.task.kind==.Agent && a.task.host==h.name && !busy {
                id := strings.trim_space(string(a.task.bytes[:a.task.used]))
                if hex_id(id,32) { button(a,{w-248,y,212,38},"Resume session",{kind=.Attach,key=h.name,value=id},accent) }
            }
            y += 54
            if key := a.peer_by_address[h.address]; key != "" {
                y = remote_agents(a,y,h.name,key)
                if a.quotas.process == nil {
                    row(a,y,"Subscription limits for T3","Start a local HTTP source on 127.0.0.1:" + QUOTA_PORT,
                        "Start source",{kind=.Quotas,key=h.name})
                } else {
                    text(a,{36,y,w-310,38},fmt.tprintf("Limits from %s",a.quotas.host),accent)
                    text(a,{36,y+34,w-72,26},QUOTA_URL,muted,0)
                    if strings.contains(string(a.quotas.bytes[:a.quotas.used]),QUOTA_URL) {
                        button(a,{w-288,y,122,38},"Copy URL",{kind=.CopyQuotaURL,key=a.quotas.host})
                    }
                    button(a,{w-154,y,118,38},"Stop source",{kind=.Quotas,key=a.quotas.host},danger)
                }
                y += 76
                row(a,y,"Access to this computer","Manage permissions and sessions","",{kind=.Select,key=key})
                y += 76
            }
            break
        }
    }
    if a.task.kind == .RequestAgents && a.task.host == a.host && !a.adding { return y+16 }
    if busy && !a.adding { button(a,{w-164,y,128,36},"Cancel",{kind=.Cancel},danger) }
    if busy || a.task.host == a.host || a.adding && (a.task.kind == .Pair || a.task.kind == .Join) {
        if busy && a.task.kind == .Join {
            if code := verification_digits(a.result); code != "" {
                fill(a, {36, y, w-72, 116}, panel, true, 12)
                text(a, {56, y+14, w-112, 32}, "Compare these digits before approving on the other computer.", muted, 0)
                text(a, {56, y+48, w-112, 44}, code, ink, 2)
                return y+132
            }
        }
        result := a.result
        for part in strings.split_iterator(&result,"\n") {
            if part=="" { continue }
            value,_ := strings.replace_all(part,"\t","    ",context.temp_allocator)
            text(a,{36,y,w-210,32},value,muted,0)
            y += 32
        }
    }
    return y+16
}

remote_agents :: proc(a: ^App, y0: int, host, key: string) -> int {
    y,w := y0,a.width
    text(a,{36,y,w-394,40},"Agents for T3 Code",accent)
    button(a,{w-368,y,178,40},"Close" if a.choosing_agent_folder else "Request agents",
           {kind=.RequestAgents,key=host},ink,!a.choosing_agent_folder)
    button(a,{w-178,y,142,40},"List agents",{kind=.DiscoverAgents,key=host})
    y += 50
    if a.choosing_agent_folder {
        pub,ok := eco.parse_peer(key)
        i := eco.peer_index(&a.policy,pub)
        any_folder := false
        if ok && i>=0 && !a.policy.peers[i].trusted && !a.policy.peers[i].view_only {
            for share in a.policy.shares {
                grant := eco.share_grant(&a.policy,pub,share.name,eco.unix_now())
                if grant.mask == 0 { continue }
                if !any_folder {
                    text(a,{36,y,w-72,28},"Choose a folder on this computer to send the request.",muted,0)
                    y += 30
                    any_folder = true
                }
                row(a,y,share.name,fmt.tprintf("%s   ·   %s",rights_summary(grant.mask),
                    time_left(grant.expiry,eco.unix_now())),"Send request",
                    {kind=.RequestAgents,key=host,value=share.name})
                y += 76
            }
        }
        if !any_folder {
            row(a,y,"Grant folder access first","Use a guest device and share one of your local folders.",
                "Manage access",{kind=.Select,key=key})
            y += 76
        }
    } else if a.task.kind == .RequestAgents && a.task.host == host && a.result != "" {
        waiting := a.task.process != nil
        text(a,{36,y,w-202 if waiting else w-72,36},a.result,muted,0)
        if waiting { button(a,{w-154,y,118,36},"Cancel",{kind=.Cancel},danger) }
        y += 42
    }
    if !a.choosing_agent_folder { fill(a,{36,y+4,w-72,1},line) }
    return y+10
}

agent_approval :: proc(a: ^App, q: Share_Request) -> int {
    agent_choices(a,q.ticket)
    w := a.width
    fill(a,{0,74,w,242},0x112e29)
    text(a,{28,82,w-258,26},fmt.tprintf("%s requests agents for %s",q.label,q.name),accent)
    text(a,{w-220,82,192,26},fmt.tprintf("Key   %s",q.key[:12]),muted,0)
    text(a,{28,111,w-56,24},"Selected agents can use your subscriptions. Project tools run on the requesting computer.",ink,0)
    step := (w-238)/3
    for name,i in ([?]string{"Codex","Claude Code","Antigravity"}) {
        active := a.agent_mask & (u8(1)<<uint(i)) != 0
        button(a,{28+i*step,144,step-8,38},name,{kind=.AgentChoice,index=i},ink,active)
    }
    toggle(a,{w-212,144,202,38},"Share limits",{kind=.AgentChoice,index=3},a.agent_mask & 8 != 0)
    labels := agent_labels
    text(a,{28,197,112,42},"Duration")
    segment(a,{144,197,w-172,42},labels[:],a.agent_period,.AgentPeriod)
    value := agent_answer(q,a.agent_mask,a.agent_period)
    if value == "" {
        text(a,{28,256,w-310,38},"Choose at least one agent.",warn,0)
    } else {
        note := "Until this connection closes"
        if a.agent_period == len(agent_periods)-1 { note = "Until you revoke access" }
        else if a.agent_period != 0 { note = "Starts now and survives reconnection" }
        text(a,{28,256,w-348,38},note,muted,0)
        actions := agent_actions
        button(a,{w-308,256,176,38},actions[a.agent_period],{kind=.Answer,key=value},ink,true)
    }
    button(a,{w-120,256,92,38},"Deny",{kind=.Answer,key=fmt.tprintf("reject-agents\t%s",q.ticket)},danger)
    return 316
}

// On low-density windows sample glyphs and curved edges at twice the output resolution.
begin_canvas :: proc(a: ^App, w, h, pw, ph: i32) -> bool {
    double := pw < 2*w && ph < 2*h && i64(pw)*i64(ph) <= 2560*1440
    if a.canvas != nil && (!double || a.canvas.w != 2*pw || a.canvas.h != 2*ph) {
        s.DestroyTexture(a.canvas)
        a.canvas = nil
    }
    if !double { return false }
    if a.canvas == nil {
        a.canvas = s.CreateTexture(a.renderer, .ARGB8888, .TARGET, 2*pw, 2*ph)
        if a.canvas == nil { return false }
        _ = s.SetTextureScaleMode(a.canvas, .LINEAR)
    }
    return s.SetRenderTarget(a.renderer, a.canvas)
}

draw :: proc(a: ^App) {
    w,h,pw,ph: i32
    _ = s.GetWindowSize(a.window, &w, &h)
    _ = s.GetRenderOutputSize(a.renderer, &pw, &ph)
    w,h = i32(math.round(f32(w)/a.window_scale)), i32(math.round(f32(h)/a.window_scale))
    if w <= 0 || pw <= 0 || h <= 0 || ph <= 0 { return }
    sampled := begin_canvas(a,w,h,pw,ph)
    if sampled { pw *= 2 }
    scale := f32(pw)/f32(w)
    if scale != a.scale {
        a.scale = scale
        for size, i in ([]int{14,15,24}) { _ = t.SetFontSize(a.fonts[i], px(a,size)) }
    }
    a.width, a.height, a.top = int(w), int(h), 0
    a.hits = make([dynamic]Hit, context.temp_allocator)
    fill(a, {0,0,a.width,a.height}, bg)
    logo := s.FRect{px(a,26),px(a,16),px(a,112),px(a,40)}
    _ = s.RenderTexture(a.renderer, a.icon.logo, nil, &logo)
    fill(a, {0,72,a.width,1}, line)
    step := min(106,(a.width-352)/4)
    for name, i in ([]string{"Server", "Folders", "Devices"}) {
        r := Box{152+i*step,8,step,56}
        append(&a.hits, Hit{r, {kind=.Page,index=i}})
        selected := int(a.page) == i
        color: u32 = ink if inside(r,a.mx,a.my) else muted
        text(a, r, name, accent if selected else color, 1, true)
        if selected { fill(a, {r.x+12,70,r.w-24,3}, accent) }
    }
    state := "Stopped"
    if a.status.mode != "" { state = fmt.tprintf("Running  ·  %s", a.status.mode) }
    else if a.server != nil { state = "Starting..." }
    running := a.status.mode != ""
    width := 164 if running else 114
    x := a.width-28-width
    fill(a, {x,19,width,34}, 0x10392f if running else panel, true, 17)
    fill(a, {x+15,32,8,8}, a.icon.color, true)
    text(a, {x+26,19,width-36,34}, state, accent if running else muted, 0, true)
    top := 74
    if p := a.status.pending; p.code != "" {
        fill(a, {0,74,a.width,110}, 0x322a20)
        both := eco.return_port(p.label) != 0
        name := strings.split_n(p.label,":",3,context.temp_allocator)[2] if both else p.label
        text(a, {28,78,a.width-230,23}, fmt.tprintf("Verify   %s",name), warn)
        text(a, {28,101,a.width-230,21}, p.address, ink, 0)
        text(a, {a.width-190,80,162,40}, p.code, warn, 2, true)
        if both {
            button(a,{28,128,184,38},"Pair both ways",{kind=.Answer,key=decision(p,"both")},ink,true)
            button(a,{224,128,92,38},"Deny",{kind=.Answer,key=decision(p,"deny")},danger)
            text(a,{338,128,a.width-360,38},"Access requires separate approval.",muted,0)
        } else {
            for role, i in ([]string{"trusted","guest","deny"}) {
                labels := [?]string{"Allow full PC","Pair as guest","Deny"}
                button(a, {28+i*212,128,202,38}, labels[i], {kind=.Answer,key=decision(p,role)}, danger if i==2 else ink)
            }
        }
        top = 184
    } else if a.status.access.agents {
        top = agent_approval(a,a.status.access)
    } else if q := a.status.access; q.ticket != "" {
        fill(a, {0,74,a.width,148}, 0x112e29)
        text(a, {28,82,a.width-258,26}, fmt.tprintf("%s requests access",q.label), accent)
        text(a, {a.width-220,82,192,26}, fmt.tprintf("Key   %s",q.key[:12]), muted, 0)
        title,info,rights := fmt.tprintf("Folder   %s",q.name),q.folder,rights_summary(q.mask)
        if q.name == eco.REQUEST_PC {
            title,info,rights = "Full PC","Control your desktop, use the clipboard, access files and run commands as you.",""
        } else if q.name == eco.REQUEST_VIEW {
            title,info,rights = "View only","See and capture your screen. No keyboard, mouse or clipboard access.",""
        }
        text(a, {28,108,a.width-56,26}, title)
        if q.mask != 0 {
            text(a, {28,134,a.width-56,24}, info, muted, 0)
            text(a, {28,168,a.width-458,36}, rights, warn, 0)
            button(a, {a.width-420,168,152,36}, "Allow once",
                   {kind=.Answer,key=fmt.tprintf("allow-share\t%s\tonce",q.ticket)}, ink,true)
            button(a, {a.width-256,168,138,36}, "Always allow",
                   {kind=.Answer,key=fmt.tprintf("allow-share\t%s\talways",q.ticket)})
        } else {
            text(a, {28,138,a.width-56,24}, "Unknown folder. Add it in Folders or deny the request.", warn, 0)
        }
        button(a, {a.width-106,168,78,36}, "Deny", {kind=.Answer,key=fmt.tprintf("reject-share\t%s",q.ticket)}, danger)
        top = 222
    }
    msg := a.load_error if a.load_error != "" else a.message
    if msg != "" { text(a, {36,a.height-40,a.width-72,32},msg,muted,0,true) }
    a.top = top
    clip := s.Rect{0,i32(px(a,top)),pw,i32(px(a,a.height-44-top))}
    _ = s.SetRenderClipRect(a.renderer, &clip)
    y := top+24-a.scroll
    switch a.page {
    case .Server: y = server_page(a,y)
    case .Shares: y = shares_page(a,y)
    case .Devices: y = devices_page(a,y)
    }
    a.bottom = max(0,y+a.scroll-a.height+44)
    if a.scroll > a.bottom { a.scroll, a.dirty = a.bottom, true }
    if a.bottom > 0 {
        height := a.height-top-44
        thumb := max(20,height*height/(height+a.bottom))
        fill(a, {a.width-8,top+(height-thumb)*a.scroll/a.bottom,4,thumb}, muted)
    }
    _ = s.SetRenderClipRect(a.renderer, nil)
    if sampled {
        _ = s.SetRenderTarget(a.renderer, nil)
        _ = s.RenderTexture(a.renderer, a.canvas, nil, nil)
    }
    _ = s.RenderPresent(a.renderer)
}
