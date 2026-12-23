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

// Word-wrapped text for messages that must not be cut short. Returns its height.
paragraph :: proc(a: ^App, x, y, w: int, label: string, color: u32 = muted, font := 0) -> int {
    if label == "" || w <= 0 { return 0 }
    f := a.fonts[font]
    // Looser lines only here. The setting would move single-line labels off center.
    skip := t.GetFontLineSkip(f)
    t.SetFontLineSkip(f, skip*5/4)
    defer t.SetFontLineSkip(f, skip)
    txt := t.CreateText(a.engine, f, raw_data(label), uint(len(label)))
    if txt == nil { return 0 }
    defer t.DestroyText(txt)
    _ = t.SetTextWrapWidth(txt, i32(px(a,w)))
    _ = t.SetTextColor(txt, u8(color>>16), u8(color>>8), u8(color), 255)
    tw, th: i32
    _ = t.GetTextSize(txt, &tw, &th)
    height := int(math.ceil(f32(th)/max(a.scale,0.1)))
    if y+height >= 0 && y <= a.height { _ = t.DrawRendererText(txt, px(a,x), px(a,y)) }
    return height
}

paragraph_height :: proc(a: ^App, w: int, label: string) -> int { return paragraph(a,0,-100000,w,label) }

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

section :: proc(a: ^App, y: int, label: string) -> int {
    text(a,{36,y,a.width-72,26},label,accent)
    return y+34
}

option :: proc(a: ^App, y: int, title, subtitle: string, intent: Intent, on: bool) {
    w := a.width
    hover := hit_area(a,{36,y,w-72,62},intent)
    text(a,{54,y+9,w-190,24},title,accent if hover else ink)
    text(a,{54,y+33,w-190,20},subtitle,muted,0)
    fill(a,{w-90,y+21,36,20}, accent if on else 0x506667,true,10)
    fill(a,{w-90+(19 if on else 3),y+24,14,14},bg if on else ink,true)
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
    heading(a,y,"Advanced" if local else "Local terminal","Cancel",{kind=.Settings})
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

current_mode :: proc(a: ^App) -> int {
    return mode_index(a.status.mode if a.status.mode != "" else a.cfg.mode)
}

// The part of a permission that this computer's limit for all devices holds back.
limited_rights :: proc(a: ^App, rights: u8) -> u8 { return rights &~ mode_rights(current_mode(a)) }

device_rights :: proc(a: ^App, peer: ^eco.Peer) -> u8 {
    if peer.trusted { return eco.SHARE_ALL }
    rights := eco.CAP_VIEW if peer.view_only else 0
    now := eco.unix_now()
    for rule in a.policy.rules {
        if rule.key == peer.key && (rule.expiry == 0 || rule.expiry > now) { rights |= rule.mask }
    }
    return rights
}

// Raising the limit also unlocks permissions that other devices already have.
also_unlocked :: proc(a: ^App, mode: int, except: string) -> string {
    names := ""
    for &entry in a.peers {
        i := eco.peer_index(&a.policy,entry.key)
        if i < 0 || eco.hex_key(entry.key) == except || !eco.trust_active(&entry,eco.unix_now()) { continue }
        if limited_rights(a,device_rights(a,&a.policy.peers[i])) & mode_rights(mode) == 0 { continue }
        name := device_name(a,&entry)
        names = name if names == "" else fmt.tprintf("%s, %s",names,name)
    }
    return names
}

// "This also raises" for an approval that includes the change, "Raising it" next to its own button.
raise_note :: proc(a: ^App, mode: int, except: string, included := true) -> string {
    labels := mode_labels
    others := also_unlocked(a,mode,except)
    lead := fmt.tprintf("This also raises this computer’s limit to “%s”" if included else "Raising it to “%s”",labels[mode])
    if others == "" {
        return fmt.tprintf("%s. No other device gains access.",lead) if included else fmt.tprintf("%s gives no other device access.",lead)
    }
    return fmt.tprintf("%s%s what you already allowed to %s.",lead,", which unlocks" if included else " also unlocks",others)
}

device_name :: proc(a: ^App, peer: ^eco.Trust_Entry) -> string {
    key := eco.hex_key(peer.key)
    for h in a.hosts { if a.peer_by_address[h.address] == key { return h.name } }
    return eco.trust_label(peer)
}

access_summary :: proc(a: ^App, peer: ^eco.Trust_Entry) -> string {
    i := eco.peer_index(&a.policy,peer.key)
    if i < 0 { return "Full access" if is_trusted(a,peer) else "No access" }
    parts := make([dynamic]string,context.temp_allocator)
    if is_trusted(a,peer) {
        append(&parts,"Full access" if peer.expires_at == 0 else fmt.tprintf("Full access, %s",time_left(peer.expires_at,eco.unix_now())))
    }
    if a.policy.peers[i].view_only { append(&parts,"Watch screen") }
    folders, now := 0, eco.unix_now()
    for rule in a.policy.rules {
        if rule.key == peer.key && (rule.expiry == 0 || rule.expiry > now) { folders += 1 }
    }
    if folders > 0 { append(&parts,"1 folder" if folders == 1 else fmt.tprintf("%d folders",folders)) }
    key := eco.hex_key(peer.key)
    if eco.agent_active(a.policy.peers[i].agents,now) || a.status.agent_once[key] != {} { append(&parts,"Agents") }
    if a.status.once[key] != "" { append(&parts,"This session") }
    return strings.join(parts[:],", ",context.temp_allocator) if len(parts) > 0 else "No access"
}

// macOS keeps two switches of its own. Mention them only when a device needs them.
mac_permissions :: proc(a: ^App, y0: int, watch, control: bool) -> int {
    y,w := y0,a.width
    if ODIN_OS != .Darwin || !a.mac_known || !watch || current_mode(a) != len(modes)-1 { return y }
    screen, input := !a.mac_screen, control && !a.mac_input
    if !screen && !input { return y }
    height := 74+(50 if screen else 0)+(50 if input else 0)
    fill(a,{36,y,w-72,height},0x322a20,true,12)
    text(a,{54,y+12,w-108,26},"macOS also has to allow this",warn)
    text(a,{54,y+38,w-108,22},"Until you turn it on, no device can see or control this screen.",ink,0)
    y += 70
    for missing, i in ([]bool{screen,input}) {
        if !missing { continue }
        text(a,{54,y,w-300,38},"Show this screen" if i == 0 else "Use the mouse and keyboard")
        button(a,{w-244,y,190,38},"Open System Settings" if a.mac_asked[i] else "Allow…",
               {kind=.MacAllow,key="screen" if i == 0 else "input",index=i},ink,true)
        y += 50
    }
    return y0+height+14
}

advanced_page :: proc(a: ^App, y0: int) -> int {
    y,w := settings_page(a,y0)+12,a.width
    fill(a,{36,y,w-72,1},line)
    y = section(a,y+20,"Limit for all devices")
    labels, mode := mode_labels, current_mode(a)
    segment(a,{36,y,w-72,42},labels[:],mode,.Mode)
    y += 54
    y += paragraph(a,36,y,w-72,"A limit, not a permission. Each device can still do only what you allow it, and this can hold it back further. Changing it restarts the connections.")
    if names := also_unlocked(a,len(modes)-1,""); names != "" {
        y += 8+paragraph(a,36,y+8,w-72,fmt.tprintf("Holding back permissions you gave to %s.",names),warn)
    }
    return relay_section(a,y+28)+20
}

server_page :: proc(a: ^App, y0: int) -> int {
    if a.settings { return advanced_page(a,y0) }
    y,w := y0,a.width
    external := a.status.mode != "" && a.server == nil
    on := a.server != nil || external
    heading(a,y,"This computer")
    y += 58
    fill(a,{36,y,w-72,62},panel,true,12)
    if external {
        text(a,{54,y,w-108,62},"Accepting connections. Started outside Eco Control.",muted)
    } else {
        option(a,y,"Allow connections to this computer",
               "Each device has only the permissions you give it below." if on else "Off. You can still use your other computers.",
               {kind=.Server},on)
    }
    watch, control := screen_devices(a)
    y = mac_permissions(a,y+78,watch,control)
    y = section(a,y+6,"What you allow each device")
    listed := false
    for &peer in a.peers {
        if !eco.trust_active(&peer,eco.unix_now()) { continue }
        key := eco.hex_key(peer.key)
        state := "Connected" if a.status.sessions[key] > 0 else "Not connected"
        if i := eco.peer_index(&a.policy,peer.key); i >= 0 && limited_rights(a,device_rights(a,&a.policy.peers[i])) != 0 {
            state = fmt.tprintf("%s   ·   Held back by the limit for all devices",state)
        }
        row(a,y,device_name(a,&peer),state,access_summary(a,&peer),{kind=.Select,key=key})
        y += 76
        listed = true
    }
    if !listed {
        text(a,{36,y,w-72,30},"No devices yet. Pair one in Devices.",muted)
        y += 38
    }
    y = section(a,y+22,"Startup")
    fill(a,{36,y,w-72,54},panel,true,12)
    toggle(a,{36,y,w-72,54},"Open Eco at login",{kind=.Login},a.login)
    y += 70
    if !external {
        row(a,y,"Advanced","Address, shared root and limit for all devices","",{kind=.Settings})
        y += 76
    }
    return y+16
}

right_names :: [?]string{"Read","Write","Run","Tunnel","Watch screen","GPU"}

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
    if intent.kind == .Grant && a.rights != 0 {
        name := a.host_label
        y += 10+paragraph(a,36,y,w-72,fmt.tprintf("Whoever uses %s can open this folder too, not only its agents. Give access to people you trust.",name))
        if limited_rights(a,a.rights) != 0 {
            mode, labels := mode_for(a.rights,current_mode(a)), mode_labels
            y += 8+paragraph(a,36,y,w-72,fmt.tprintf("This computer is limited to “%s”, which holds back part of this. %s",
                             labels[current_mode(a)],raise_note(a,mode,intent.key,false)),warn)
            button(a,{36,y,148,38},"Raise limit",{kind=.Raise,index=mode})
            y += 46
        }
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
        field(a,{176,y,w-212,42},&a.share,"Name other devices will see")
        y += 60
        text(a,{36,y,126,42},"Local path",muted)
        field(a,{176,y,w-332,42},&a.folder,"Local folder path")
        button(a,{w-146,y,110,42},"Browse",{kind=.Browse})
        text(a,{176,y+60,w-212,26},"Nobody gets access yet. You choose that for each device.",muted,0)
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
        text(a,{36,y,w-72,36},"Add a folder to share it with a device.",muted)
        return y+52
    }
    for share in a.policy.shares {
        info := rights_summary(share.mask)
        if len(info)>14 { info = "Custom" }
        devices, now := 0, eco.unix_now()
        for rule in a.policy.rules {
            if rule.name == share.name && (rule.expiry == 0 || rule.expiry > now) { devices += 1 }
        }
        used := "No device has access" if devices == 0 else ("1 device has access" if devices == 1 else fmt.tprintf("%d devices have access",devices))
        row(a,y,share.name,fmt.tprintf("%s   ·   %s",used,share.path),fmt.tprintf("Requests: %s",info),{kind=.Select,value=share.name})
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
    share := grant.share if grant.share != "" else "Any folder"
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

confirm_box :: proc(a: ^App, y, h: int, label: string, intent: Intent) {
    w := a.width
    button(a,{54,y+h-52,110,38},"Cancel",{kind=.Select,key=intent.key})
    button(a,{w-254,y+h-52,200,38},label,intent,ink,true)
}

device_page :: proc(a: ^App, y0: int, peer: ^eco.Trust_Entry, trusted: bool) -> int {
    y,w := y0,a.width
    key, name := a.peer, device_name(a,peer)
    a.host_label = name
    if share := eco.find_share(&a.policy,a.grant); !trusted && share != nil {
        heading(a,y,share.name,"Back to device",{kind=.Select,key=key})
        text(a,{36,y+48,w-72,30},fmt.tprintf("What you allow %s in this folder",name),accent)
        return rights_editor(a,y+96,{kind=.Grant,key=key,value=share.name},
                             eco.rule_index(&a.policy,peer.key,share.name)>=0)
    }
    alias := ""
    for h in a.hosts {
        if a.peer_by_address[h.address] == key { alias = h.name; break }
    }
    heading(a,y,fmt.tprintf("What you allow %s",name),"Back" if alias != "" else "All devices",
            {kind=.Host,key=alias} if alias != "" else {kind=.Page,index=int(Page.Devices)})
    text(a,{36,y+42,w-72,26},fmt.tprintf("On this computer, only for this device   ·   Key %s",key[:12]),muted,0)
    y += 84
    if scope := a.status.once[key]; scope != "" {
        text(a,{36,y,w-260,38},fmt.tprintf("Allowed for this session    ·    %s",scope),accent)
        button(a,{w-220,y,184,38},"End session access",{kind=.Answer,key=fmt.tprintf("end-once\t%s",key)},danger)
        y += 52
    }
    i := eco.peer_index(&a.policy,peer.key)
    guest := i >= 0 && !trusted
    view := guest && a.policy.peers[i].view_only
    grant := a.policy.peers[i].agents if i >= 0 else eco.Agent_Grant{}
    fill(a,{36,y,w-72,62 if trusted else 125},panel,true,12)
    option(a,y,"Full access","Control the screen, open files and run commands as you.",
           {kind=.Full,key=key,index=int(trusted)},trusted)
    y += 62
    if !trusted {
        fill(a,{54,y,w-108,1},line)
        option(a,y+1,"Watch the screen","See and capture it, without controlling it.",{kind=.Watch,key=key,index=int(view)},view)
        y += 63
    }
    if a.confirm == .Full || a.confirm == .Watch {
        full := a.confirm == .Full
        note := fmt.tprintf("%s will be able to control this screen, use the clipboard, open your files and run commands as your user, until you turn this off.",name) if full else
                fmt.tprintf("%s will be able to see and capture everything on this screen, until you turn this off.",name)
        if full && eco.peer_has_rules(&a.policy,peer.key) {
            note = fmt.tprintf("%s This replaces its folder permissions.",note)
        }
        if limited_rights(a,eco.SHARE_ALL if full else eco.CAP_VIEW) != 0 {
            note = fmt.tprintf("%s %s",note,raise_note(a,len(modes)-1,key))
        }
        y += 12
        height := 80+paragraph_height(a,w-108,note)
        fill(a,{36,y,w-72,height},0x322a20,true,12)
        _ = paragraph(a,54,y+16,w-108,note,warn)
        confirm_box(a,y,height,"Give full access" if full else "Allow watching",
                    {kind=.GiveFull if full else .GiveWatch,key=key})
        y += height
    } else if i >= 0 && limited_rights(a,device_rights(a,&a.policy.peers[i])) != 0 {
        mode, labels := mode_for(device_rights(a,&a.policy.peers[i]),current_mode(a)), mode_labels
        y += 12
        y += 8+paragraph(a,36,y,w-72,fmt.tprintf("This computer is limited to “%s”, which holds back part of what you allowed. %s",
                         labels[current_mode(a)],raise_note(a,mode,key,false)),warn)
        button(a,{36,y,148,38},"Raise limit",{kind=.Raise,index=mode})
        y += 42
    }
    y = mac_permissions(a,y+14,trusted || view,trusted)+10
    if trusted {
        y += paragraph(a,36,y,w-72,"This includes every folder and the screen. Turn it off to choose them one by one.")+22
    } else {
        y = section(a,y,"Folders")
        if len(a.policy.shares)==0 {
            text(a,{36,y,w-260,38},"No shared folders on this computer.",muted)
            button(a,{w-220,y,184,38},"Share a folder…",{kind=.NewShare})
            y += 54
        }
        for share in a.policy.shares {
            access, expiry := "No access", "Allow…"
            if j := eco.rule_index(&a.policy,peer.key,share.name); j >= 0 {
                rule := a.policy.rules[j]
                access, expiry = rights_summary(rule.mask), time_left(rule.expiry,eco.unix_now())
            }
            row(a,y,share.name,access,expiry,{kind=.Select,key=key,value=share.name})
            y += 76
        }
        y += 22
    }
    if i >= 0 {
        y = section(a,y,"Your agents")
        once := a.status.agent_once[key]
        if once != {} {
            agent_grant_row(a,y,once,true)
        } else if grant != {} {
            agent_grant_row(a,y,grant,false)
        } else if a.confirm == .Agents {
            y += 10+paragraph(a,36,y,w-72,fmt.tprintf("%s can send prompts, spend your quota and see your subscription limits. The agents work on its files, not on this computer.",name),warn)
            text(a,{36,y,132,42},"Its folder")
            segment(a,{176,y,w-212,42},{"Any folder","Only one folder"},int(a.manual_one),.ManualFolder)
            y += 54
            if a.manual_one {
                field(a,{176,y,w-212,42},&a.manual_share,"Folder name as shown in Eco there")
                y += 54
            }
            labels := agent_labels
            text(a,{36,y,132,42},"Duration")
            segment(a,{176,y,w-212,42},labels[1:],a.manual_period,.ManualPeriod)
            y += 54
            button(a,{36,y,120,38},"Cancel",{kind=.Select,key=key})
            if a.manual_share != "" && alias == "" {
                text(a,{176,y,w-212,38},"Pair both ways to choose one folder, or leave it empty.",warn,0)
            } else if !a.manual_one || eco.valid_name(a.manual_share) {
                // A device that paired in one direction has no name here, only its key.
                button(a,{w-220,y,184,38},"Allow all three",
                       {kind=.AllowAgents,key=key,value=alias if alias != "" else key},ink,true)
            } else {
                text(a,{176,y,w-212,38},"Enter a folder name as shown in Eco, without its path.",warn,0)
            }
        } else {
            text(a,{36,y,w-260,38},"Codex, Claude Code and Antigravity")
            button(a,{w-220,y,184,38},"Let it use them…",{kind=.ConfirmAgents,key=key})
        }
        y += 56
    }
    fill(a,{36,y+8,w-72,1},line)
    y += 24
    button(a,{w-196,y,160,40},"Remove device",{kind=.Forget,key=key},danger)
    return y+60
}

is_trusted :: proc(a: ^App, peer: ^eco.Trust_Entry) -> bool {
    i := eco.peer_index(&a.policy,peer.key)
    return !a.policy.enabled || (i>=0 && a.policy.peers[i].trusted)
}

host_address :: proc(h: eco.Host) -> string {
    address := "Through the coordinator" if strings.has_prefix(h.address,eco.UNATTENDED_NOWHERE) else h.address
    return address if h.share=="" else fmt.tprintf("%s   /   %s",address,h.share)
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
    if a.inviting { return invite_page(a,y0) }
    if a.adding || a.host != "" { return remote_page(a,y0) }
    heading(a,y,"Devices","Pair computer",{kind=.New},true)
    button(a,{w-340,y,148,40},"Invite friend",{kind=.Invite})
    if len(a.hosts)+len(a.peers) > 0 { text(a,{w-332,y+46,286,24},"You allow it",muted,0,true) }
    y += 74
    for h in a.hosts {
        both := a.peer_by_address[h.address]!=""
        selected := a.current==h.name || strings.has_prefix(a.current,fmt.tprintf("%s/",h.name))
        address := host_address(h)
        if selected { address = fmt.tprintf("%s   ·   Default",address) }
        label := "Can’t connect"
        if both {
            for &peer in a.peers {
                if eco.hex_key(peer.key) == a.peer_by_address[h.address] { label = access_summary(a,&peer) }
            }
        }
        row(a,y,h.name,address,label,{kind=.Host,key=h.name})
        y += 76
    }
    for &peer in a.peers {
        if !eco.trust_active(&peer,eco.unix_now()) { continue }
        key := eco.hex_key(peer.key)
        if a.paired[key] { continue }
        info := fmt.tprintf("Connects to this computer only   ·   Key %s",key[:12])
        row(a,y,eco.trust_label(&peer),info,access_summary(a,&peer),{kind=.Select,key=key})
        y += 76
    }
    if y == y0+74 { text(a,{36,y,w-72,36},"No paired devices yet.",muted); y += 44 }
    if open_invites(a) > 0 { y = invite_rows(a,y+22) }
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
        text(a, {36, y+172, w-72, 26}, "Each code works once and expires in five minutes. Pairing alone gives no access.", muted, 0)
        return y+216
    }
    if busy { return y }
    return redeem_section(a, y)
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
            // An invite needs no server here.
            if !both && !busy { y = redeem_section(a, section(a, y, "Or use an invite you received")) }
        }
    } else if a.host != "" {
        heading(a,y,a.host,"All devices",back)
        y += 46
        for h in a.hosts {
            if h.name != a.host { continue }
            text(a,{36,y,w-270,30},host_address(h),muted,0)
            selected := a.current==h.name || strings.has_prefix(a.current,fmt.tprintf("%s/",h.name))
            if selected { text(a,{w-184,y,148,30},"Default",accent,0,true) }
            else { button(a,{w-184,y,148,32},"Set default",{kind=.Default,key=h.name},accent) }
            y += 58
            y = joined_banner(a,y,h.name)
            y = connect_section(a,y,h,busy)
            if key := a.peer_by_address[h.address]; key != "" {
                y = remote_agents(a,y,h.name,key)
                y = section(a,y+14,fmt.tprintf("What you allow %s on this computer",h.name))
                for &peer in a.peers {
                    if eco.hex_key(peer.key) != key { continue }
                    row(a,y,access_summary(a,&peer),"Screen, folders and your agents","Change",{kind=.Select,key=key})
                }
                y += 84
            } else {
                // One that paired in this direction only can still lend its agents.
                offered := remote_allowed(a,h.name).agents != "" || a.joined == h.name
                for entry in a.t3 { offered ||= entry.host == h.name }
                if offered { y = remote_agents(a,y,h.name,"") }
                y = section(a,y+6,fmt.tprintf("What you allow %s on this computer",h.name))
                text(a,{36,y,w-72,30},"Nothing. It can’t connect to this computer.",muted)
                y += 42
            }
            break
        }
    }
    if agent_task(a.task.kind) && a.task.host == a.host && !a.adding { return y+16 }
    if busy && !a.adding { button(a,{w-164,y,128,36},"Cancel",{kind=.Cancel},danger) }
    if busy || a.task.host == a.host || a.adding && (a.task.kind == .Pair || a.task.kind == .Join || a.task.kind == .Redeem) {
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
            y += 10+paragraph(a,36,y,w-210 if busy else w-72,value)
        }
    }
    return y+16
}

agent_task :: proc(kind: Remote) -> bool {
    return kind == .RequestAgents || kind == .DiscoverAgents || kind == .T3Add || kind == .T3Remove
}

remote_allowed :: proc(a: ^App, host: string) -> Allowed {
    return parse_allowed(a.allowed) if a.allowed_host == host else Allowed{}
}

// Say what the owner of the other computer decided, in one line.
allowed_line :: proc(a: ^App, host: string, r: Allowed) -> string {
    if a.allowed_host != host || !a.allowed_known { return fmt.tprintf("Checking what %s allows you…",host) }
    if !r.known { return fmt.tprintf("%s did not answer. It may be off, or run an older Eco.",host) }
    line := ""
    if r.full { line = fmt.tprintf("%s gives you full access.",host) }
    else {
        parts := make([dynamic]string,context.temp_allocator)
        if r.view { append(&parts,"watch its screen") }
        if len(r.folders) == 1 { append(&parts,fmt.tprintf("use its folder %s",r.folders[0].name)) }
        else if len(r.folders) > 1 { append(&parts,fmt.tprintf("use %d of its folders",len(r.folders))) }
        if len(parts) == 0 { return fmt.tprintf("%s has not given you access. You can ask, and its owner decides.",host) }
        line = fmt.tprintf("%s lets you %s.",host,strings.join(parts[:]," and ",context.temp_allocator))
    }
    if r.limit != len(modes)-1 && (r.full || r.view) {
        labels := mode_labels
        line = fmt.tprintf("%s It is limited to “%s” for now.",line,labels[r.limit])
    }
    return line
}

connect_section :: proc(a: ^App, y0: int, h: eco.Host, busy: bool) -> int {
    y,w := section(a,y0,fmt.tprintf("Connect to %s",h.name)),a.width
    r := remote_allowed(a,h.name)
    y += 12+paragraph(a,36,y,w-72,allowed_line(a,h.name,r))
    // Before an answer the buttons keep their plain names. Using one asks when needed.
    ask := r.known
    button(a,{36,y,176,42},"Ask to control" if ask && !r.full else "Control screen",{kind=.Control,key=h.name},ink,!ask || r.full)
    button(a,{224,y,168,42},"Ask to watch" if ask && !r.view else "Watch screen",{kind=.View,key=h.name},ink,ask && r.view && !r.full)
    commands := !ask || r.full
    for folder in r.folders { commands ||= folder.name == h.share && folder.rights & eco.CAP_RUN != 0 }
    folders := Intent{kind=.Shares,key=h.name}
    folders_label := "Close" if a.request_host==h.name else "Ask for a folder…"
    if commands { button(a,{404,y,144,42},"Open terminal",{kind=.Shell,key=h.name}) }
    else { button(a,{404,y,168,42},folders_label,folders) }
    y += 62
    if h.share != "" {
        text(a,{36,y,w-270,34},fmt.tprintf("Terminal and files use only its folder %s.",h.share),muted,0)
        button(a,{w-226,y,190,34},"Stop using folder",{kind=.Scope,key=h.name,value="clear"},accent)
        y += 46
    } else if commands && !r.full {
        button(a,{w-226,y,190,34},folders_label,folders,accent)
        y += 46
    }
    if a.request_host==h.name && !r.full && h.share=="" {
        field(a,{36,y,w-414,40},&a.request_name,"Name of one of its folders")
        button(a,{w-366,y,140,40},"Use folder",{kind=.Scope,key=h.name})
        button(a,{w-212,y,176,40},"Ask for folder",{kind=.Request,key=h.name},ink,true)
        y += 58
    }
    if commands {
        text(a,{36,y,150,42},"Run an agent there")
        segment(a,{188,y,w-406,42},{"GPT","Gemini","Claude"},int(a.cfg.agent),.Provider)
        button(a,{w-206,y,170,42},"Open agent",{kind=.Agent,key=h.name})
        y += 48
        text(a,{36,y,w-242,34},fmt.tprintf("Works on the files of %s, in a terminal.",h.name),muted,0)
        button(a,{w-206,y,170,34},"Terminal settings",{kind=.Settings},muted)
        if a.task.kind==.Agent && a.task.host==h.name && !busy {
            id := strings.trim_space(string(a.task.bytes[:a.task.used]))
            if hex_id(id,32) {
                y += 40
                button(a,{w-206,y,170,38},"Resume session",{kind=.Attach,key=h.name,value=id},accent)
            }
        }
        y += 52
    }
    return y
}

provider_names :: proc(value: string) -> string {
    names := make([dynamic]string,context.temp_allocator)
    for part in strings.split(value,",",context.temp_allocator) {
        switch part {
        case "codex": append(&names,"Codex")
        case "claude": append(&names,"Claude Code")
        case "agy": append(&names,"Antigravity")
        }
    }
    return strings.join(names[:],", ",context.temp_allocator)
}

remote_agents :: proc(a: ^App, y0: int, host, key: string) -> int {
    y,w := y0,a.width
    fill(a,{36,y,w-72,1},line)
    y = section(a,y+18,fmt.tprintf("Use the agents of %s in T3 Code",host))
    pub,_ := eco.parse_peer(key)
    r := remote_allowed(a,host)
    info := fmt.tprintf("They use the accounts of %s and work on a folder of this computer.",host)
    if r.agents != "" {
        until := "" if r.agents_left == 0 else fmt.tprintf(" %s.",time_left(eco.unix_now()+r.agents_left,eco.unix_now()))
        info = fmt.tprintf("%s lets you use %s on %s.%s",host,provider_names(r.agents),
                           fmt.tprintf("your folder %s",r.agents_folder) if r.agents_folder != "" else "any folder of this computer",until)
    }
    y += 12+paragraph(a,36,y,w-72,info)
    added := T3_Entry{}
    for entry in a.t3 { if entry.host == host { added = entry } }
    x := 36
    given := r.agents != "" || a.joined == host
    if !given && key != "" {
        button(a,{x,y,176,40},"Close" if a.choosing_agent_folder else "Ask to use agents",
               {kind=.RequestAgents,key=host},ink,!a.choosing_agent_folder)
        x += 188
    }
    if given || !r.known {
        button(a,{x,y,178,40},"Add to T3 Code" if added == {} else "Update T3 Code",{kind=.T3Add,key=host},ink,given && added == {})
        x += 190
        button(a,{x,y,178,40},"Check availability",{kind=.DiscoverAgents,key=host},muted)
    }
    y += 52
    if added != {} {
        text(a,{36,y,w-272,38},fmt.tprintf("In T3 Code   ·   %s%s",fmt.tprintf("Folder %s",added.share) if added.share != "" else "Any folder",
             "   ·   Limits shown while Eco is open" if added.usage else ""),muted,0)
        button(a,{w-226,y,190,38},"Remove from T3 Code",{kind=.T3Remove,key=host},danger)
        y += 46
    }
    if a.choosing_agent_folder && r.agents == "" {
        any_folder := false
        for share in a.policy.shares {
            grant := eco.share_grant(&a.policy,pub,share.name,eco.unix_now())
            if grant.mask == 0 { continue }
            if !any_folder {
                text(a,{36,y,w-72,28},"Which folder of this computer will they work on?",ink,0)
                y += 30
                any_folder = true
            }
            row(a,y,share.name,"Included in its full access" if grant.mask == eco.SHARE_ALL else
                fmt.tprintf("%s   ·   %s",rights_summary(grant.mask),time_left(grant.expiry,eco.unix_now())),"Send request",
                {kind=.RequestAgents,key=host,value=share.name})
            y += 76
        }
        if !any_folder {
            row(a,y,"Share a folder first",fmt.tprintf("Choose which folder %s can use.",host),"Choose folder",
                {kind=.NewShare} if len(a.policy.shares) == 0 else {kind=.Select,key=key})
            y += 76
        }
    }
    if agent_task(a.task.kind) && a.task.host == host && a.result != "" && !a.choosing_agent_folder {
        waiting := a.task.process != nil
        if waiting { button(a,{w-154,y,118,36},"Cancel",{kind=.Cancel},danger) }
        result, top := a.result, y
        for part in strings.split_lines_iterator(&result) {
            value,_ := strings.replace_all(part,"\t","    ",context.temp_allocator)
            y += 6+paragraph(a,36,y+8,w-202 if waiting else w-72,value,ink)
        }
        y = max(y+16,top+44)
    }
    return y
}

agent_approval :: proc(a: ^App, q: Share_Request) -> int {
    agent_choices(a,q.ticket)
    w := a.width
    fill(a,{0,74,w,242},0x112e29)
    text(a,{28,82,w-258,26},fmt.tprintf("%s wants to use your agents on its folder %s",q.label,q.name),accent)
    text(a,{w-220,82,192,26},fmt.tprintf("Key   %s",q.key[:12]),muted,0)
    text(a,{28,111,w-56,24},"They use your subscriptions. Files and commands stay on the other computer.",ink,0)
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

access_request :: proc(a: ^App, q: Share_Request) -> int {
    w := a.width
    full, view := q.name == eco.REQUEST_PC, q.name == eco.REQUEST_VIEW
    title, info := fmt.tprintf("%s wants to use the folder %s",q.label,q.name), q.folder
    rights, always := rights_summary(q.mask), "Always allow"
    if full {
        title, rights = fmt.tprintf("%s wants full access to this computer",q.label), ""
        info = "Control the screen, use the clipboard, open your files and run commands as you."
        always = "Always allow full access"
    } else if view {
        title, rights = fmt.tprintf("%s wants to watch this screen",q.label), ""
        info = "See and capture everything on it, without controlling it."
        always = "Always allow watching"
    }
    note := ""
    limited := q.mask != 0 && limited_rights(a,q.mask) != 0
    if limited && (full || view) {
        note = raise_note(a,len(modes)-1,q.key)
    } else if limited {
        labels := mode_labels
        note = fmt.tprintf("This computer is limited to “%s”, so part of this will not work until you raise it.",labels[current_mode(a)])
    }
    extra := 0 if note == "" else paragraph_height(a,w-56,note)+4
    fill(a,{0,74,w,148+extra},0x112e29)
    text(a,{28,82,w-258,28},title,accent)
    text(a,{w-220,82,192,26},fmt.tprintf("Key   %s",q.key[:12]),muted,0)
    if q.mask == 0 {
        text(a,{28,116,w-56,24},"Unknown folder. Add it in Folders or deny the request.",warn,0)
    } else {
        text(a,{28,112,w-56,24},info,ink if full || view else muted,0)
        if note != "" { _ = paragraph(a,28,142,w-56,note,warn) }
    }
    y := 168+extra
    if q.mask != 0 {
        text(a,{28,y,w-500,36},rights,warn,0)
        save := fmt.tprintf("allow-share\t%s\talways",q.ticket)
        if limited && (full || view) {
            // The restart ends this connection, so there is no session to allow once.
            button(a,{w-346,y,226,36},always,{kind=.RaiseAnswer,key=save},ink,true)
        } else {
            button(a,{w-460,y,126,36},"Allow once",{kind=.Answer,key=fmt.tprintf("allow-share\t%s\tonce",q.ticket)},ink,true)
            button(a,{w-324,y,204,36},always,{kind=.Answer,key=save})
        }
    }
    button(a,{w-106,y,78,36},"Deny",{kind=.Answer,key=fmt.tprintf("reject-share\t%s",q.ticket)},danger)
    return 222+extra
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

// Everything inside the window, at the current size and scale.
draw_frame :: proc(a: ^App) {
    a.hits = make([dynamic]Hit, context.temp_allocator)
    fill(a, {0,0,a.width,a.height}, bg)
    logo := s.FRect{px(a,26),px(a,16),px(a,112),px(a,40)}
    _ = s.RenderTexture(a.renderer, a.icon.logo, nil, &logo)
    fill(a, {0,72,a.width,1}, line)
    step := min(106,(a.width-352)/4)
    for name, i in ([]string{"This PC", "Folders", "Devices"}) {
        r := Box{152+i*step,8,step,56}
        append(&a.hits, Hit{r, {kind=.Page,index=i}})
        selected := int(a.page) == i
        color: u32 = ink if inside(r,a.mx,a.my) else muted
        text(a, r, name, accent if selected else color, 1, true)
        if selected { fill(a, {r.x+12,70,r.w-24,3}, accent) }
    }
    state := "Off"
    if a.status.mode != "" { state = "On" }
    else if a.server != nil { state = "Starting…" }
    running := a.status.mode != ""
    width := 92 if running || a.server == nil else 114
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
            text(a,{338,128,a.width-360,38},"Pairing gives no access. You choose that next.",muted,0)
        } else {
            for role, i in ([]string{"guest","trusted","deny"}) {
                labels := [?]string{"Pair, no access yet","Pair with full access","Deny"}
                button(a, {28+i*212,128,202,38}, labels[i], {kind=.Answer,key=decision(p,role)}, danger if i==2 else ink, i==0)
            }
        }
        top = 184
    } else if a.status.access.agents {
        top = agent_approval(a,a.status.access)
    } else if q := a.status.access; q.ticket != "" {
        top = access_request(a,q)
    }
    msg := a.load_error if a.load_error != "" else a.message
    if msg != "" { text(a, {36,a.height-40,a.width-72,32},msg,muted,0,true) }
    a.top = top
    clip := s.Rect{0,i32(px(a,top)),i32(px(a,a.width)),i32(px(a,a.height-44-top))}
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
    draw_frame(a)
    if sampled {
        _ = s.SetRenderTarget(a.renderer, nil)
        _ = s.RenderTexture(a.renderer, a.canvas, nil, nil)
    }
    _ = s.RenderPresent(a.renderer)
}
