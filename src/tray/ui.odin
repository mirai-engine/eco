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
Badge :: struct {glyph: Glyph, label: string, fg, bg: u32}

bg         :: 0x0b1415
panel      :: 0x122022
panel_alt  :: 0x16282a
line       :: 0x2b4041
ink        :: 0xf1faf8
muted      :: 0xa1b7b6
accent     :: 0x48edc4
accent_bg  :: 0x10392f
warn_bg    :: 0x322a20
control_bg :: 0x1b2e30
hover_bg   :: 0x294344
warn       :: 0xffc26d
danger     :: 0xff9c9c
dot_off    :: 0x506667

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

text_width :: proc(a: ^App, label: string, font := 0) -> int {
    if label == "" || a.fonts[font] == nil { return 0 }
    w, h: c.int
    if !t.GetStringSize(a.fonts[font], raw_data(label), c.size_t(len(label)), &w, &h) { return len(label)*8 }
    return int(math.ceil(f32(w)/max(a.scale, 0.1)))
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

icon_button :: proc(a: ^App, r: Box, glyph: Glyph, label: string, intent: Intent, color: u32 = ink, active := false) {
    hover := hit_area(a, r, intent)
    if active || hover || color == ink {
        fill(a, r, (0x90ffdf if hover else accent) if active else (hover_bg if hover else control_bg), true, 9)
    }
    fg := bg if active else color
    if glyph == .None {
        text(a, {r.x+6, r.y, r.w-12, r.h}, label, fg, 1, true)
        return
    }
    tw := text_width(a, label, 1)
    total := 14 + 7 + tw
    sx := r.x + max(10, (r.w - total)/2)
    draw_glyph(a, glyph, sx, r.y + (r.h-14)/2, 14, fg)
    text(a, {sx+21, r.y, r.x+r.w-sx-26, r.h}, label, fg, 1)
}

badge_width :: proc(a: ^App, b: Badge) -> int {
    tw := text_width(a, b.label, 0)
    icon_w := 13 + (5 if b.label != "" else 0) if b.glyph != .None else 0
    return 16 + icon_w + tw
}

draw_badge :: proc(a: ^App, x, y, h: int, b: Badge) -> int {
    bw := badge_width(a, b)
    fill(a, {x, y, bw, h}, b.bg, true, h/2)
    cx := x + 8
    if b.glyph != .None {
        draw_glyph(a, b.glyph, cx, y + (h-13)/2, 13, b.fg)
        cx += 18
    }
    if b.label != "" {
        text(a, {cx, y, bw - (cx - x) - 6, h}, b.label, b.fg, 0)
    }
    return bw
}

draw_badges_right :: proc(a: ^App, right_x, y, h: int, badges: []Badge) -> int {
    x := right_x
    for i := len(badges) - 1; i >= 0; i -= 1 {
        bw := badge_width(a, badges[i])
        x -= bw
        _ = draw_badge(a, x, y, h, badges[i])
        x -= 6
    }
    return x
}

draw_badges_left :: proc(a: ^App, start_x, y, h: int, badges: []Badge) -> int {
    x := start_x
    for b in badges {
        x += draw_badge(a, x, y, h, b) + 6
    }
    return x
}

compact_badge_width :: proc(a: ^App, b: Badge) -> int {
    tw := text_width(a, b.label, 0)
    icon_w := 12 + (4 if b.label != "" else 0) if b.glyph != .None else 0
    return 12 + icon_w + tw
}

draw_compact_badge :: proc(a: ^App, x, y, h: int, b: Badge) -> int {
    bw := compact_badge_width(a, b)
    fill(a, {x, y, bw, h}, b.bg, true, h/2)
    cx := x + 6
    if b.glyph != .None {
        draw_glyph(a, b.glyph, cx, y + (h-12)/2, 12, b.fg)
        cx += 16
    }
    if b.label != "" {
        text(a, {cx, y, bw - (cx - x) - 4, h}, b.label, b.fg, 0)
    }
    return bw
}

draw_badges_clipped :: proc(a: ^App, start_x, y, max_w, h: int, badges: []Badge) -> int {
    if len(badges) == 0 {
        text(a, {start_x, y, max_w, h}, "—", dot_off, 0)
        return start_x + 16
    }
    x, end_x := start_x, start_x + max_w
    for b, i in badges {
        bw := compact_badge_width(a, b)
        more := len(badges) - i
        overflow_w := 30 if more > 1 else 0
        if i > 0 && x + bw + overflow_w > end_x {
            _ = draw_compact_badge(a, x, y, h, {.None, fmt.tprintf("+%d", more), muted, control_bg})
            return end_x
        }
        if x + bw > end_x {
            avail := max(36, end_x - x)
            fill(a, {x, y, avail, h}, b.bg, true, h/2)
            cx := x + 6
            if b.glyph != .None {
                draw_glyph(a, b.glyph, cx, y + (h-12)/2, 12, b.fg)
                cx += 16
            }
            text(a, {cx, y, avail - (cx - x) - 4, h}, b.label, b.fg, 0)
            return end_x
        }
        x += draw_compact_badge(a, x, y, h, b) + 4
    }
    return x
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

toggle_switch :: proc(a: ^App, x, y: int, on: bool) {
    fill(a, {x, y, 36, 20}, accent if on else dot_off, true, 10)
    fill(a, {x+(19 if on else 3), y+3, 14, 14}, bg if on else ink, true)
}

toggle :: proc(a: ^App, r: Box, label: string, intent: Intent, on: bool) {
    hover := hit_area(a,r,intent)
    text(a,{r.x+18,r.y,r.w-78,r.h},label,accent if hover else ink)
    toggle_switch(a, r.x+r.w-54, r.y+r.h/2-10, on)
}

section :: proc(a: ^App, y: int, label: string) -> int {
    text(a,{36,y,a.width-72,26},label,accent)
    return y+34
}

section_icon :: proc(a: ^App, y: int, glyph: Glyph, label: string) -> int {
    draw_glyph(a, glyph, 36, y+5, 15, accent)
    text(a, {58, y, a.width-94, 26}, label, accent)
    return y+34
}

option :: proc(a: ^App, y: int, title, subtitle: string, intent: Intent, on: bool) {
    w := a.width
    hover := hit_area(a,{36,y,w-72,62},intent)
    text(a,{54,y+9,w-190,24},title,accent if hover else ink)
    text(a,{54,y+33,w-190,20},subtitle,muted,0)
    toggle_switch(a, w-90, y+21, on)
}

option_icon :: proc(a: ^App, y: int, glyph: Glyph, title, subtitle: string, intent: Intent, on: bool) {
    w := a.width
    hover := hit_area(a, {36, y, w-72, 54}, intent)
    draw_glyph(a, glyph, 54, y+18, 17, accent if on || hover else muted)
    text(a, {82, y+7, w-218, 22}, title, accent if hover else ink)
    text(a, {82, y+29, w-218, 18}, subtitle, muted, 0)
    toggle_switch(a, w-90, y+17, on)
}

heading :: proc(a: ^App, y: int, label: string, action := "", intent := Intent{}, primary := false) {
    text(a,{36,y,a.width-234,42},label,ink,2)
    if action != "" { button(a,{a.width-184,y,148,40},action,intent,muted,primary) }
}

row :: proc(a: ^App, y: int, title, subtitle, value: string, intent: Intent) {
    w := a.width
    r := Box{36,y,w-72,70}
    hover := hit_area(a,r,intent)
    if hover { fill(a,r,panel,true,10) }
    text(a,{52,y+10,w-340,28},title,accent if hover else ink)
    text(a,{52,y+38,w-140,22},subtitle,muted,0)
    text(a,{w-274,y+10,188,28},value,muted,0,true)
    draw_glyph(a, .Chevron_Right, w-68, y+27, 15, accent if hover else muted)
    fill(a,{52,y+69,w-104,1},line)
}

settings_page :: proc(a: ^App, y0: int) -> int {
    y,w := y0,a.width
    heading(a,y,"Local terminal","Cancel",{kind=.Settings})
    y += 68
    text(a,{36,y,156,40},"Terminal",muted)
    field(a,{200,y,w-236,40},&a.draft_path,"Terminal and options")
    y += 54
    text(a,{36,y,w-72,22},"Ctrl+] detaches.",muted,0)
    button(a,{w-196,y+38,160,40},"Save",{kind=.Save},ink,true)
    return y+98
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

peer_badges :: proc(a: ^App, peer: ^eco.Trust_Entry) -> []Badge {
    out := make([dynamic]Badge, context.temp_allocator)
    i := eco.peer_index(&a.policy, peer.key)
    now := eco.unix_now()
    if is_trusted(a, peer) {
        lbl := "Full" if peer.expires_at == 0 else fmt.tprintf("Full · %s", time_left(peer.expires_at, now))
        append(&out, Badge{.Monitor, lbl, accent, accent_bg})
    } else if i >= 0 {
        if a.policy.peers[i].view_only {
            append(&out, Badge{.Eye, "Screen", accent, accent_bg})
        }
        folders := 0
        first_folder := ""
        for rule in a.policy.rules {
            if rule.key == peer.key && (rule.expiry == 0 || rule.expiry > now) {
                if folders == 0 { first_folder = rule.name }
                folders += 1
            }
        }
        if folders == 1 {
            append(&out, Badge{.Folder_Open, first_folder, accent, accent_bg})
        } else if folders > 1 {
            append(&out, Badge{.Folder_Open, fmt.tprintf("%d folders", folders), accent, accent_bg})
        }
    }
    key := eco.hex_key(peer.key)
    if i >= 0 && (eco.agent_active(a.policy.peers[i].agents, now) || a.status.agent_once[key] != {}) {
        append(&out, Badge{.Spark, "Agents", accent, accent_bg})
    }
    if a.status.once[key] != "" {
        append(&out, Badge{.Clock, "Session", accent, accent_bg})
    }
    if len(out) == 0 {
        append(&out, Badge{.None, "No access", muted, control_bg})
    }
    return out[:]
}

peer_is_limited :: proc(a: ^App, peer: ^eco.Trust_Entry) -> bool {
    i := eco.peer_index(&a.policy, peer.key)
    return i >= 0 && limited_rights(a, device_rights(a, &a.policy.peers[i])) != 0
}

// macOS keeps two switches of its own. Mention them only when a device needs them.
mac_permissions :: proc(a: ^App, y0: int, watch, control: bool) -> int {
    y,w := y0,a.width
    if ODIN_OS != .Darwin || !a.mac_known || !watch || current_mode(a) != len(modes)-1 { return y }
    screen, input := !a.mac_screen, control && !a.mac_input
    if !screen && !input { return y }
    height := 74+(50 if screen else 0)+(50 if input else 0)
    fill(a,{36,y,w-72,height},warn_bg,true,12)
    draw_glyph(a, .Warn, 54, y+16, 16, warn)
    text(a,{78,y+12,w-132,26},"macOS permissions required",warn)
    text(a,{54,y+38,w-108,22},"Turn these on in System Settings to share this screen.",ink,0)
    y += 70
    for missing, i in ([]bool{screen,input}) {
        if !missing { continue }
        text(a,{54,y,w-300,38},"Screen Recording" if i == 0 else "Accessibility (mouse & keyboard)")
        button(a,{w-244,y,190,38},"Open System Settings" if a.mac_asked[i] else "Allow…",
               {kind=.MacAllow,key="screen" if i == 0 else "input",index=i},ink,true)
        y += 50
    }
    return y0+height+14
}

advanced_card :: proc(a: ^App, y0: int) -> int {
    w := a.width
    held := also_unlocked(a, len(modes)-1, "")
    labels := mode_labels
    mode := current_mode(a)

    if !a.settings {
        r := Box{36, y0, w-72, 56}
        hover := hit_area(a, r, {kind=.Settings})
        fill(a, r, hover_bg if hover else panel, true, 12)
        draw_glyph(a, .Sliders, 54, y0+20, 16, accent if hover else muted)
        text(a, {80, y0, 160, 56}, "Advanced", accent if hover else ink)
        right_x := w - 72
        if held != "" {
            right_x -= draw_badge(a, right_x - badge_width(a, {.Warn, "Limit", warn, warn_bg}), y0+15, 26, {.Warn, "Limit", warn, warn_bg}) + 10
        }
        summary := fmt.tprintf("%s  ·  %s", a.cfg.address, labels[mode])
        sw := text_width(a, summary, 0)
        text(a, {max(220, right_x - sw), y0, min(sw, right_x - 220), 56}, summary, muted, 0)
        draw_glyph(a, .Chevron_Right, w-66, y0+20, 15, accent if hover else muted)
        return y0 + 56
    }

    // Expanded inline Advanced card.
    inner_x, inner_w := 54, w - 108
    warn_text := fmt.tprintf("Holding back permissions for %s.", held) if held != "" else ""
    warn_h := (6 + paragraph_height(a, inner_w, warn_text)) if warn_text != "" else 0
    relay_h := 56 if eco.env("ECO_RELAY") != "" else 68
    total_h := 52 + 1 + 14 + 44 + 44 + 44 + 14 + 24 + 42 + 22 + warn_h + 14 + relay_h + 14

    fill(a, {36, y0, w-72, total_h}, panel, true, 12)
    header := Box{36, y0, w-72, 52}
    hover := hit_area(a, header, {kind=.Settings})
    if hover { fill(a, header, hover_bg, true, 12) }
    draw_glyph(a, .Sliders, 54, y0+18, 16, accent)
    text(a, {80, y0, 200, 52}, "Advanced", accent)
    draw_glyph(a, .Chevron_Down, w-66, y0+18, 15, accent)

    y := y0 + 52
    fill(a, {54, y, inner_w, 1}, line)
    y += 15

    text(a, {inner_x, y, 128, 36}, "Listen address", muted, 0)
    field(a, {inner_x+136, y, inner_w-136, 36}, &a.draft_address, "IP:port")
    y += 44

    text(a, {inner_x, y, 128, 36}, "Root directory", muted, 0)
    field(a, {inner_x+136, y, inner_w-136, 36}, &a.draft_path, "Absolute path")
    y += 44

    button(a, {inner_x+inner_w-164, y, 164, 34}, "Save & restart" if a.server != nil else "Save",
           {kind=.Save}, ink, true)
    y += 44

    fill(a, {inner_x, y, inner_w, 1}, line)
    y += 14

    text(a, {inner_x, y, inner_w, 22}, "Limit for all devices", accent, 0)
    y += 24
    segment(a, {inner_x, y, inner_w, 38}, labels[:], mode, .Mode)
    y += 42
    text(a, {inner_x, y, inner_w, 20}, "Caps all devices. Changing restarts connections.", muted, 0)
    y += 22
    if warn_text != "" {
        y += 6 + paragraph(a, inner_x, y, inner_w, warn_text, warn)
    }

    y += 8
    fill(a, {inner_x, y, inner_w, 1}, line)
    y += 12

    y = relay_section(a, inner_x, y, inner_w)
    return max(y0 + total_h, y + 8)
}

server_page :: proc(a: ^App, y0: int) -> int {
    y, w := y0, a.width
    external := a.status.mode != "" && a.server == nil
    heading(a, y, "Settings")
    y += 50
    if external {
        fill(a, {36, y, w-72, 46}, panel, true, 12)
        draw_dot(a, 58, y+23, 4, accent)
        text(a, {74, y, w-260, 46}, "Server managed outside Eco Control", muted, 0)
        labels := mode_labels
        _ = draw_badges_right(a, w-52, y+10, 26, []Badge{{.None, labels[current_mode(a)], accent, accent_bg}})
        y += 58
    }
    watch, control := screen_devices(a)
    y = mac_permissions(a, y, watch, control)

    // Startup card.
    fill(a, {36, y, w-72, 52}, panel, true, 12)
    hover := hit_area(a, {36, y, w-72, 52}, {kind=.Login})
    draw_glyph(a, .Power, 54, y+18, 16, accent if a.login || hover else muted)
    text(a, {80, y, w-190, 52}, "Open Eco at login", accent if hover else ink)
    toggle_switch(a, w-90, y+16, a.login)
    y += 64

    if !external {
        y = advanced_card(a, y) + 12
    }
    return y + 8
}

right_names :: [?]string{"Read","Write","Run","Tunnel","Watch screen","GPU","Network"}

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

short_rights :: proc(mask: u8) -> string {
    if mask == eco.CAP_READ { return "Read" }
    if mask == eco.CAP_READ|eco.CAP_WRITE { return "R/W" }
    if mask == eco.CAP_READ|eco.CAP_WRITE|eco.CAP_RUN { return "R/W/Run" }
    if mask == eco.WORKSPACE_RIGHTS|eco.CAP_NET { return "R/W/Run/Net" }
    s := rights_summary(mask)
    return "Custom" if len(s) > 14 else s
}

rights_editor :: proc(a: ^App, y0: int, intent: Intent, revoke := false) -> int {
    y,w := y0,a.width
    text(a,{36,y,132,42},"Access")
    segment(a,{176,y,w-212,42},{"Read only","Read & write","Custom"},
            2 if a.custom else (0 if a.rights==1 else 1),.Access)
    y += 58
    if a.custom {
        width := (w-212)/2
        fill(a,{176,y,width*2,138},panel,true,12)
        share, shown := eco.find_share(&a.policy,intent.value), 0
        for label,i in right_names {
            bit := u8(1)<<uint(i)
            if share == nil || bit & eco.share_rights(share) == 0 { continue }
            x, pos := 176+width*(shown/3), shown%3
            shown += 1
            if pos != 0 { fill(a,{x+16,y+46*pos,width-32,1},line) }
            title := fmt.tprintf("%s (needs Run)",label) if bit & (eco.CAP_GPU|eco.CAP_NET) != 0 && a.rights & eco.CAP_RUN == 0 else label
            toggle(a,{x,y+46*pos,width,46},title,{kind=.Right,index=i},a.rights & bit != 0)
        }
        y += 154
    }
    if intent.kind == .Grant {
        text(a,{36,y,132,42},"Duration")
        durations := ttl_labels
        segment(a,{176,y,w-212,42},durations[:],a.ttl,.TTL)
        y += 56
    }
    if a.rights & eco.CAP_TUNNEL != 0 {
        text(a,{36,y,w-72,24},"Tunnel extends beyond this folder.",warn,0)
        y += 28
    }
    if a.rights & (eco.CAP_NET|eco.CAP_RUN) == eco.CAP_NET|eco.CAP_RUN { y += 8+paragraph(a,36,y,w-72,NETWORK_NOTE,warn) }
    if a.rights == 0 {
        text(a,{36,y,w-72,24},"Select at least one permission.",warn,0)
        y += 28
    }
    if intent.kind == .Grant && a.rights != 0 && limited_rights(a,a.rights) != 0 {
        mode, labels := mode_for(a.rights,current_mode(a)), mode_labels
        y += 6+paragraph(a,36,y,w-72,fmt.tprintf("Limited to “%s”. %s",
                         labels[current_mode(a)],raise_note(a,mode,intent.key,false)),warn)
        button(a,{36,y,148,38},"Raise limit",{kind=.Raise,index=mode})
        y += 46
    }
    fill(a,{36,y+8,w-72,1},line)
    y += 26
    if intent.kind == .Preset && a.confirm == .Workspace {
        text(a,{36,y,w-380,40},"Delete it with all its files?",warn)
        button(a,{w-334,y,110,40},"Cancel",{kind=.Select,value=intent.value})
        button(a,{w-212,y,176,40},"Delete workspace",{kind=.Remove,value=intent.value},danger)
        return y+60
    }
    if intent.kind == .Preset {
        share := eco.find_share(&a.policy,intent.value)
        button(a,{28,y,168,40},"Delete workspace…" if share != nil && share.workspace else "Stop sharing",{kind=.Remove,value=intent.value},danger)
    } else if revoke {
        button(a,{28,y,148,40},"Unassign",{kind=.Revoke,key=intent.key,value=intent.value},danger)
    }
    if a.rights != 0 {
        button(a,{w-196,y,160,40},"Save",intent,ink,true)
    }
    return y+60
}

shares_page :: proc(a: ^App, y0: int) -> int {
    y,w := y0,a.width
    back := Intent{kind=.Page,index=int(Page.Shares)}
    if a.adding {
        heading(a,y,"Add folder","Cancel",back)
        y += 68
        text(a,{36,y,126,42},"Name",muted)
        field(a,{176,y,w-212,42},&a.share,"Folder name")
        y += 58
        text(a,{36,y,126,42},"Path",muted)
        field(a,{176,y,w-332,42},&a.folder,"Local folder path")
        button(a,{w-146,y,110,42},"Browse",{kind=.Browse})
        button(a,{w-196,y+68,160,40},"Share folder",{kind=.Add},ink,true)
        return y+132
    }
    if share := eco.find_share(&a.policy,a.grant); share != nil {
        heading(a,y,share.name,"All folders",back)
        text(a,{36,y+44,w-72,24},share.path,muted,0)
        y = section(a,y+84,"Default access for requests")
        return rights_editor(a,y+4,{kind=.Preset,value=share.name})
    }
    text(a, {36, y, w-220, 42}, "Folders", ink, 2)
    icon_button(a, {w-178, y, 142, 40}, .Plus, "Add folder", {kind=.New}, ink, true)
    y += 64
    if len(a.policy.shares)==0 {
        fill(a, {36, y, w-72, 64}, panel, true, 12)
        draw_glyph(a, .Folder, 56, y+24, 17, muted)
        text(a, {84, y, w-140, 64}, "No shared folders", muted)
        return y+80
    }
    for share in a.policy.shares {
        devices, now, detail := 0, eco.unix_now(), share.path
        if share.workspace { detail = "Sandbox workspace, nobody has access" }
        for rule in a.policy.rules {
            if rule.name != share.name || rule.expiry != 0 && rule.expiry <= now { continue }
            devices += 1
            if !share.workspace { continue }
            for &peer in a.peers { if peer.key == rule.key { detail = fmt.tprintf("Sandbox workspace of %s",device_name(a,&peer)) } }
        }
        r := Box{36, y, w-72, 68}
        hover := hit_area(a, r, {kind=.Select, value=share.name})
        if hover { fill(a, r, panel, true, 10) }
        draw_glyph(a, .Folder_Open if devices > 0 else .Folder, 52, y+25, 17, accent if devices > 0 || hover else muted)
        badges := [2]Badge{
            {.Devices, fmt.tprintf("%d", devices), accent if devices > 0 else muted, accent_bg if devices > 0 else control_bg},
            {.None, short_rights(share.mask), ink, control_bg},
        }
        left_end := draw_badges_right(a, w-74, y+21, 26, badges[:])
        text(a, {80, y+10, max(80, left_end - 88), 26}, share.name, accent if hover else ink)
        text(a, {80, y+38, max(80, left_end - 88), 20}, detail, muted, 0)
        draw_glyph(a, .Chevron_Right, w-66, y+26, 15, accent if hover else muted)
        fill(a, {52, y+67, w-104, 1}, line)
        y += 68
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
    duration := "Session" if once else time_left(grant.expiry,eco.unix_now())
    share := grant.share if grant.share != "" else "Any folder"
    stats := "Limits hidden" if grant.no_usage else "Limits shared"
    fill(a, {36, y, a.width-72, 64}, panel, true, 12)
    draw_glyph(a, .Spark, 54, y+24, 16, accent)
    text(a, {80, y+10, a.width-276, 24}, fmt.tprintf("%s  ·  %s", provider_names(grant.providers), share))
    text(a, {80, y+35, a.width-276, 20}, fmt.tprintf("%s  ·  %s", duration, stats), muted, 0)
    if once {
        button(a, {a.width-182, y+13, 130, 38}, "End",
               {kind=.Answer, key=fmt.tprintf("end-agents\t%s", a.peer)}, danger)
    } else {
        button(a, {a.width-182, y+13, 130, 38}, "Revoke", {kind=.RevokeAgents, key=a.peer}, danger)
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
        heading(a,y,share.name,"Back",{kind=.Select,key=key})
        text(a,{36,y+44,w-72,24},fmt.tprintf("%s  ·  %s",name,share.path),muted,0)
        return rights_editor(a,y+86,{kind=.Grant,key=key,value=share.name},
                             eco.rule_index(&a.policy,peer.key,share.name)>=0)
    }
    alias := ""
    for h in a.hosts {
        if a.peer_by_address[h.address] == key { alias = h.name; break }
    }
    connected := a.status.sessions[key] > 0
    draw_dot(a, 44, y+21, 5, accent if connected else dot_off)
    text(a, {58, y, w-256, 42}, name, ink, 2)
    button(a, {w-184, y, 148, 38}, "Back" if alias != "" else "All devices",
           {kind=.Host, key=alias} if alias != "" else {kind=.Page, index=int(Page.Devices)}, muted)
    draw_glyph(a, .Arrow_Left, 58, y+41, 13, accent)
    text(a, {76, y+38, w-274, 20}, fmt.tprintf("On this PC  ·  Key %s", key[:12]), muted, 0)
    y += 64

    if scope := a.status.once[key]; scope != "" {
        fill(a, {36, y, w-72, 44}, accent_bg, true, 10)
        draw_glyph(a, .Clock, 52, y+15, 15, accent)
        text(a, {76, y, w-250, 44}, fmt.tprintf("Session: %s", scope), accent, 0)
        button(a, {w-162, y+6, 112, 32}, "End", {kind=.Answer, key=fmt.tprintf("end-once\t%s", key)}, danger)
        y += 54
    }

    i := eco.peer_index(&a.policy,peer.key)
    guest := i >= 0 && !trusted
    view := guest && a.policy.peers[i].view_only
    grant := a.policy.peers[i].agents if i >= 0 else eco.Agent_Grant{}

    // Access card: Full access & Watch screen.
    fill(a, {36, y, w-72, 54 if trusted else 109}, panel, true, 12)
    option_icon(a, y, .Monitor, "Full access", "Screen, files & commands",
                {kind=.Full, key=key, index=int(trusted)}, trusted)
    y += 54
    if !trusted {
        fill(a, {54, y, w-108, 1}, line)
        option_icon(a, y+1, .Eye, "Watch screen", "View only",
                    {kind=.Watch, key=key, index=int(view)}, view)
        y += 55
    }

    if a.confirm == .Full || a.confirm == .Watch {
        full := a.confirm == .Full
        note := fmt.tprintf("%s can control this screen, clipboard, files and commands until turned off.",name) if full else
                fmt.tprintf("%s can view and capture this screen until turned off.",name)
        if full && eco.peer_has_rules(&a.policy,peer.key) {
            note = fmt.tprintf("%s Replaces folder permissions.",note)
        }
        if limited_rights(a,eco.SHARE_ALL if full else eco.CAP_VIEW) != 0 {
            note = fmt.tprintf("%s %s",note,raise_note(a,len(modes)-1,key))
        }
        y += 12
        height := 78+paragraph_height(a,w-108,note)
        fill(a,{36,y,w-72,height},warn_bg,true,12)
        _ = paragraph(a,54,y+16,w-108,note,warn)
        confirm_box(a,y,height,"Give full access" if full else "Allow watching",
                    {kind=.GiveFull if full else .GiveWatch,key=key})
        y += height
    } else if i >= 0 && limited_rights(a,device_rights(a,&a.policy.peers[i])) != 0 {
        mode, labels := mode_for(device_rights(a,&a.policy.peers[i]),current_mode(a)), mode_labels
        y += 12
        note := fmt.tprintf("Limited to “%s”. %s", labels[current_mode(a)], raise_note(a,mode,key,false))
        nh := paragraph_height(a, w-108, note)
        fill(a, {36, y, w-72, nh+68}, warn_bg, true, 12)
        _ = paragraph(a, 54, y+14, w-108, note, warn)
        button(a, {54, y+nh+22, 140, 34}, "Raise limit", {kind=.Raise, index=mode}, ink, true)
        y += nh+68
    }

    y = mac_permissions(a, y+12, trusted || view, trusted) + 6

    // Shared folders assignment section.
    draw_glyph(a, .Folder, 36, y+5, 15, accent)
    text(a, {58, y, w-260, 26}, "Shared folders", accent)
    if !trusted {
        icon_button(a, {w-170, y-3, 134, 30}, .Plus, "New folder", {kind=.NewShare}, muted)
    }
    y += 34

    if trusted {
        fill(a, {36, y, w-72, 48}, panel, true, 12)
        draw_glyph(a, .Folder_Open, 54, y+16, 16, accent)
        text(a, {80, y, w-130, 48}, "All folders included with Full access", muted, 0)
        y += 60
    } else if len(a.policy.shares) == 0 {
        fill(a, {36, y, w-72, 54}, panel, true, 12)
        draw_glyph(a, .Folder, 54, y+19, 16, muted)
        text(a, {80, y, w-270, 54}, "No shared folders", muted)
        icon_button(a, {w-184, y+9, 132, 36}, .Plus, "Add folder", {kind=.NewShare}, ink, true)
        y += 66
    } else {
        now := eco.unix_now()
        row_h :: 56
        card_h := len(a.policy.shares) * row_h
        fill(a, {36, y, w-72, card_h}, panel, true, 12)
        for share, idx in a.policy.shares {
            ry := y + idx*row_h
            if idx > 0 { fill(a, {54, ry, w-108, 1}, line) }
            j := eco.rule_index(&a.policy, peer.key, share.name)
            assigned := j >= 0 && (a.policy.rules[j].expiry == 0 || a.policy.rules[j].expiry > now)

            // Left area opens detailed rights/duration editor.
            left_rect := Box{36, ry, w-146, row_h}
            hover_left := hit_area(a, left_rect, {kind=.Select, key=key, value=share.name})
            if hover_left { fill(a, {38, ry+2, w-150, row_h-4}, hover_bg, true, 9) }

            draw_glyph(a, .Folder_Open if assigned else .Folder, 54, ry+19, 17, accent if assigned || hover_left else muted)

            right_edge := w - 122
            if assigned {
                rule := a.policy.rules[j]
                lbl := short_rights(rule.mask)
                if rule.expiry != 0 { lbl = fmt.tprintf("%s · %s", lbl, time_left(rule.expiry, now)) }
                bw := badge_width(a, {.None, lbl, accent, accent_bg})
                draw_glyph(a, .Chevron_Right, right_edge-16, ry+21, 13, accent if hover_left else muted)
                _ = draw_badge(a, right_edge - 22 - bw, ry+15, 26, {.None, lbl, accent, accent_bg})
                right_edge -= 28 + bw
            } else if hover_left {
                lbl := "Edit"
                bw := text_width(a, lbl, 0)
                draw_glyph(a, .Chevron_Right, right_edge-16, ry+21, 13, accent)
                text(a, {right_edge - 22 - bw, ry, bw, row_h}, lbl, accent, 0)
                right_edge -= 28 + bw
            }

            text(a, {82, ry+7, max(80, right_edge-86), 22}, share.name, accent if hover_left else (ink if assigned else muted))
            text(a, {82, ry+30, max(80, right_edge-86), 18}, share.path, muted, 0)

            // Right toggle switch directly assigns / unassigns this folder.
            toggle_intent := Intent{kind=.Revoke, key=key, value=share.name} if assigned else Intent{kind=.QuickGrant, key=key, value=share.name}
            _ = hit_area(a, {w-110, ry, 74, row_h}, toggle_intent)
            toggle_switch(a, w-90, ry+18, assigned)
        }
        y += card_h + 14
    }

    // Agents section.
    if i >= 0 {
        y = section_icon(a, y, .Spark, "Agents")
        once := a.status.agent_once[key]
        if once != {} {
            agent_grant_row(a, y, once, true)
            y += 74
        } else if grant != {} {
            agent_grant_row(a, y, grant, false)
            y += 74
        } else if a.confirm == .Agents {
            y += 10+paragraph(a,36,y,w-72,fmt.tprintf("%s can send prompts using your quota on its own files.",name),warn)
            text(a,{36,y,132,42},"Folder")
            segment(a,{176,y,w-212,42},{"Any folder","One folder"},int(a.manual_one),.ManualFolder)
            y += 52
            if a.manual_one {
                field(a,{176,y,w-212,42},&a.manual_share,"Folder name on that device")
                y += 52
            }
            labels := agent_labels
            text(a,{36,y,132,42},"Duration")
            segment(a,{176,y,w-212,42},labels[1:],a.manual_period,.ManualPeriod)
            y += 52
            button(a,{36,y,120,38},"Cancel",{kind=.Select,key=key})
            if a.manual_share != "" && alias == "" {
                text(a,{176,y,w-212,38},"Pair both ways to pick one folder.",warn,0)
            } else if !a.manual_one || eco.valid_name(a.manual_share) {
                button(a,{w-220,y,184,38},"Allow all three",
                       {kind=.AllowAgents,key=key,value=alias if alias != "" else key},ink,true)
            } else {
                text(a,{176,y,w-212,38},"Enter a valid folder name.",warn,0)
            }
            y += 52
        } else {
            fill(a, {36, y, w-72, 58}, panel, true, 12)
            draw_glyph(a, .Spark, 54, y+21, 16, muted)
            text(a, {80, y, w-270, 58}, "Codex · Claude Code · Antigravity", muted, 0)
            button(a, {w-184, y+10, 132, 38}, "Allow…", {kind=.ConfirmAgents, key=key})
            y += 70
        }
    }

    fill(a, {36, y+6, w-72, 1}, line)
    y += 22
    button(a, {w-196, y, 160, 40}, "Remove device", {kind=.Forget, key=key}, danger)
    return y+58
}

is_trusted :: proc(a: ^App, peer: ^eco.Trust_Entry) -> bool {
    i := eco.peer_index(&a.policy,peer.key)
    return !a.policy.enabled || (i>=0 && a.policy.peers[i].trusted)
}

host_address :: proc(h: eco.Host) -> string {
    address := "Coordinator" if strings.has_prefix(h.address,eco.UNATTENDED_NOWHERE) else h.address
    return address if h.share=="" else fmt.tprintf("%s  /  %s",address,h.share)
}

peer_badges_table :: proc(a: ^App, peer: ^eco.Trust_Entry) -> []Badge {
    badges := peer_badges(a, peer)
    if len(badges) == 1 && badges[0].glyph == .None && badges[0].label == "No access" { return nil }
    return badges
}

remote_badges :: proc(a: ^App, h: eco.Host) -> (badges: []Badge, limited: bool) {
    out := make([dynamic]Badge, context.temp_allocator)
    r := remote_allowed(a, h.name)
    probed := remote_probed(a, h.name)
    if r.known {
        if r.full {
            append(&out, Badge{.Monitor, "Full", accent, accent_bg})
        } else {
            if r.view { append(&out, Badge{.Eye, "Screen", accent, accent_bg}) }
            if len(r.folders) == 1 {
                append(&out, Badge{.Folder_Open, r.folders[0].name, accent, accent_bg})
            } else if len(r.folders) > 1 {
                append(&out, Badge{.Folder_Open, fmt.tprintf("%d folders", len(r.folders)), accent, accent_bg})
            }
        }
        if r.agents != "" { append(&out, Badge{.Spark, "Agents", accent, accent_bg}) }
        return out[:], r.limit != len(modes)-1 && (r.full || r.view)
    }
    if h.share != "" { append(&out, Badge{.Folder_Open, h.share, muted, control_bg}) }
    has_t3 := a.joined == h.name
    for entry in a.t3 { has_t3 ||= entry.host == h.name }
    if has_t3 { append(&out, Badge{.Spark, "Agents", accent, accent_bg}) }
    if len(out) == 0 {
        if probed { append(&out, Badge{.None, "Offline", muted, control_bg}) }
        else { append(&out, Badge{.Arrow_Right, "Ready", muted, control_bg}) }
    }
    return out[:], false
}

Device_Row :: struct {
    name, subtitle: string,
    connected, is_default: bool,
    here_badges: []Badge,
    here_limited: bool,
    their_badges: []Badge,
    their_limited: bool,
    intent: Intent,
}

devices_table :: proc(a: ^App, y0: int, rows: []Device_Row) -> int {
    w := a.width
    cw := w - 72
    header_h :: 36
    row_h :: 64
    card_h := header_h + len(rows) * row_h

    col1_x := 52
    col1_w := max(172, (cw - 44) * 32 / 100)
    col2_x := col1_x + col1_w + 10
    col2_w := (cw - 44 - col1_w - 20) / 2
    col3_x := col2_x + col2_w + 10
    col3_w := (w - 64) - col3_x

    fill(a, {36, y0, cw, card_h}, panel, true, 12)
    fill(a, {36, y0, cw, header_h}, panel_alt, true, 12)
    // Square off the bottom corners of the header tint strip.
    fill(a, {36, y0 + header_h - 12, cw, 12}, panel_alt)
    fill(a, {36, y0 + header_h - 1, cw, 1}, line)

    text(a, {col1_x, y0, col1_w, header_h}, "Device", muted, 0)
    draw_glyph(a, .Arrow_Left, col2_x, y0 + 11, 13, accent)
    text(a, {col2_x + 18, y0, col2_w - 18, header_h}, "On this PC", muted, 0)
    draw_glyph(a, .Arrow_Right, col3_x, y0 + 11, 13, accent)
    text(a, {col3_x + 18, y0, col3_w - 18, header_h}, "On their PC", muted, 0)

    for dr, idx in rows {
        ry := y0 + header_h + idx * row_h
        if idx > 0 { fill(a, {52, ry, cw - 32, 1}, line) }
        r := Box{36, ry, cw, row_h}
        hover := hit_area(a, r, dr.intent)
        if hover { fill(a, {38, ry + 2, cw - 4, row_h - 4}, hover_bg, true, 8) }

        dot_color: u32 = accent if dr.connected else (warn if dr.here_limited else dot_off)
        draw_dot(a, col1_x + 4, ry + 22, 4, dot_color)

        nw := text_width(a, dr.name, 1)
        name_max := max(70, col1_w - 18 - (60 if dr.is_default else 0))
        text(a, {col1_x + 16, ry + 9, name_max, 24}, dr.name, accent if hover else ink)
        if dr.is_default {
            _ = draw_compact_badge(a, col1_x + 16 + min(nw, name_max) + 6, ry + 11, 20, {.None, "Default", accent, accent_bg})
        }
        text(a, {col1_x + 16, ry + 35, max(70, col1_w - 18), 18}, dr.subtitle, muted, 0)

        // Direction 1: what this device can access on THIS PC.
        here_w := col2_w - (20 if dr.here_limited else 0)
        end2 := draw_badges_clipped(a, col2_x, ry + 20, here_w, 24, dr.here_badges)
        if dr.here_limited { draw_glyph(a, .Warn, min(end2 + 2, col2_x + col2_w - 15), ry + 25, 14, warn) }

        // Direction 2: what THIS PC can access on THEIR PC.
        their_w := col3_w - (20 if dr.their_limited else 0)
        end3 := draw_badges_clipped(a, col3_x, ry + 20, their_w, 24, dr.their_badges)
        if dr.their_limited { draw_glyph(a, .Warn, min(end3 + 2, col3_x + col3_w - 15), ry + 25, 14, warn) }

        draw_glyph(a, .Chevron_Right, w - 58, ry + 25, 14, accent if hover else muted)
    }
    return y0 + card_h + 12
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
    text(a, {36, y, w-340, 42}, "Devices", ink, 2)
    button(a, {w-312, y, 128, 40}, "Invite", {kind=.Invite})
    icon_button(a, {w-174, y, 138, 40}, .Plus, "Pair", {kind=.New}, ink, true)
    y += 60

    rows := make([dynamic]Device_Row, context.temp_allocator)
    for h in a.hosts {
        key := a.peer_by_address[h.address]
        both := key != ""
        selected := a.current==h.name || strings.has_prefix(a.current,fmt.tprintf("%s/",h.name))
        connected := both && a.status.sessions[key] > 0
        here_badges: []Badge
        here_limited := false
        if both {
            for &peer in a.peers {
                if eco.hex_key(peer.key) == key {
                    here_badges = peer_badges_table(a, &peer)
                    here_limited = peer_is_limited(a, &peer)
                    break
                }
            }
        }
        their_badges, their_limited := remote_badges(a, h)
        append(&rows, Device_Row{
            name = h.name,
            subtitle = host_address(h),
            connected = connected,
            is_default = selected,
            here_badges = here_badges,
            here_limited = here_limited,
            their_badges = their_badges,
            their_limited = their_limited,
            intent = {kind=.Host, key=h.name},
        })
    }
    for &peer in a.peers {
        if !eco.trust_active(&peer,eco.unix_now()) { continue }
        key := eco.hex_key(peer.key)
        if a.paired[key] { continue }
        append(&rows, Device_Row{
            name = eco.trust_label(&peer),
            subtitle = key[:12],
            connected = a.status.sessions[key] > 0,
            here_badges = peer_badges_table(a, &peer),
            here_limited = peer_is_limited(a, &peer),
            intent = {kind=.Select, key=key},
        })
    }

    if len(rows) > 0 {
        y = devices_table(a, y, rows[:])
    } else {
        fill(a, {36, y, w-72, 64}, panel, true, 12)
        draw_glyph(a, .Devices, 56, y+24, 17, muted)
        text(a, {84, y, w-140, 64}, "No paired devices", muted)
        y += 76
    }
    if open_invites(a) > 0 { y = invite_rows(a,y+14) }
    if len(a.jobs)>0 { y += 18; y = section_icon(a, y, .Terminal, "Active jobs") }
    for job in a.jobs {
        row(a,y,fmt.tprintf("%s  %s","Terminal" if job.tty else "Job",job.id[:12]),
            fmt.tprintf("Owner %s",job.owner[:12]),"Details",{kind=.Inspect,key=job.path})
        y += 70
        if job.path==a.inspected {
            text(a,{36,y,w-72,28},job.owner,muted,0)
            text(a,{36,y+28,w-240,36},job.path,muted,0)
            button(a,{w-184,y+26,148,36},"Stop job",{kind=.Kill,key=job.path},danger)
            y += 72
        }
    }
    return y+16
}

pair_by_code :: proc(a: ^App, y0: int, busy: bool) -> int {
    y, w := y0, a.width
    if a.status.invitation != "" {
        code, seconds := a.status.invitation, a.status.seconds
        fill(a, {36, y, w-72, 114}, panel, true, 12)
        text(a, {56, y+14, w-306, 24}, "Internet code" if code[0] == 'W' else "LAN code", accent, 0)
        text(a, {56, y+44, w-306, 42}, code, ink, 2)
        text(a, {w-225, y+14, 166, 24}, fmt.tprintf("%d:%02d", seconds/60, seconds%60), muted, 0, true)
        button(a, {w-225, y+48, 166, 38}, "Cancel", {kind = .Answer, key = "invite\tcancel"}, danger)
        text(a, {36, y+128, w-72, 24}, "Enter this code on the other computer and match verification digits.", muted, 0)
        return y+166
    }
    if a.status.pending.code != "" {
        text(a, {36, y, w-72, 34}, "Verify digits and respond above.", muted)
        return y+50
    }
    if a.pair_mode == 0 {
        row(a, y, "Same network", "Direct LAN pairing", "LAN code",
            {kind = .Answer, key = "invite\tlan"})
        row(a, y+70, "Another network", "Uses Eco coordinator", "Internet code",
            {kind = .Answer, key = "invite\tinternet"})
        text(a, {36, y+154, w-72, 24}, "Single-use, expires in 5 min.", muted, 0)
        return y+192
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
        heading(a, y, "Pair a computer", "Cancel" if busy else "Back", {kind = .Cancel} if busy else back)
        y += 66
        both := a.server != nil && a.status.mode != ""
        if both {
            if a.status.invitation == "" && a.status.pending.code == "" && !busy {
                segment(a, {36, y, w-72, 42}, {"Create code", "Enter code", "IP address"}, a.pair_mode, .PairMode)
                y += 62
            }
            if a.pair_mode != 2 || a.status.invitation != "" || a.status.pending.code != "" {
                y = pair_by_code(a, y, busy)
            }
        }
        if !both || a.pair_mode == 2 && a.status.invitation == "" && a.status.pending.code == "" {
            text(a, {36, y, 140, 42}, "Name", muted)
            field(a, {176, y, w-212, 42}, &a.alias, "Computer alias")
            y += 58
            text(a, {36, y, 140, 42}, "Address", muted)
            field(a, {176, y, w-212, 42}, &a.address, "IP:port")
            if !busy {
                button(a, {w-200, y+62, 164, 40}, "Pair both ways" if both else "Pair", {kind = .Pair}, ink, true)
            }
            y += 120
            if !both && !busy { y = redeem_section(a, section(a, y, "Or use an invite")) }
        }
    } else if a.host != "" {
        for h in a.hosts {
            if h.name != a.host { continue }
            key := a.peer_by_address[h.address]
            connected := key != "" && a.status.sessions[key] > 0
            draw_dot(a, 44, y+21, 5, accent if connected else dot_off)
            text(a, {58, y, w-256, 42}, a.host, ink, 2)
            button(a, {w-184, y, 148, 40}, "All devices", back, muted)
            y += 46
            text(a, {58, y, w-270, 28}, host_address(h), muted, 0)
            selected := a.current==h.name || strings.has_prefix(a.current,fmt.tprintf("%s/",h.name))
            if selected { _ = draw_badges_right(a, w-36, y+2, 24, []Badge{{.None, "Default", accent, accent_bg}}) }
            else { button(a, {w-168, y-2, 132, 30}, "Set default", {kind=.Default, key=h.name}, accent) }
            y += 48
            y = joined_banner(a,y,h.name)

            // Direction 1: what this device is allowed on THIS PC.
            if key != "" {
                y = section_icon(a, y, .Arrow_Left, "On this PC")
                for &peer in a.peers {
                    if eco.hex_key(peer.key) != key { continue }
                    card := Box{36, y, w-72, 72}
                    hover := hit_area(a, card, {kind=.Select, key=key})
                    fill(a, card, hover_bg if hover else panel, true, 12)
                    _ = draw_badges_left(a, 54, y+12, 26, peer_badges(a, &peer))
                    hint := "Edit full access, screen, shared folders & agents"
                    text(a, {54, y+43, w-200, 20}, hint, muted, 0)
                    text(a, {w-138, y, 66, 72}, "Edit", accent if hover else muted, 0, true)
                    draw_glyph(a, .Chevron_Right, w-64, y+28, 15, accent if hover else muted)
                    y += 86
                    break
                }
            }

            y = connect_section(a, y, h, busy)
            if key != "" {
                y = remote_agents(a, y, h.name, key)
            } else {
                offered := remote_allowed(a,h.name).agents != "" || a.joined == h.name
                for entry in a.t3 { offered ||= entry.host == h.name }
                if offered { y = remote_agents(a, y, h.name, "") }
            }
            break
        }
    }
    if agent_task(a.task.kind) && a.task.host == a.host && !a.adding { return y+16 }
    if busy && !a.adding { button(a,{w-164,y,128,36},"Cancel",{kind=.Cancel},danger) }
    if busy || a.task.host == a.host || a.adding && (a.task.kind == .Pair || a.task.kind == .Join || a.task.kind == .Redeem) {
        if busy && a.task.kind == .Join {
            if code := verification_digits(a.result); code != "" {
                fill(a, {36, y, w-72, 112}, panel, true, 12)
                text(a, {56, y+14, w-112, 28}, "Match these digits on the other computer.", muted, 0)
                text(a, {56, y+46, w-112, 44}, code, ink, 2)
                return y+128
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
    if a.allowed_host == host && a.allowed != "" { return parse_allowed(a.allowed) }
    if entry, ok := a.remote_cache[host]; ok { return parse_allowed(entry.text) }
    return {}
}

remote_probed :: proc(a: ^App, host: string) -> bool {
    if a.allowed_host == host && a.allowed_known { return true }
    if entry, ok := a.remote_cache[host]; ok { return entry.known }
    return false
}

// Say what the owner of the other computer decided, in one line.
allowed_line :: proc(a: ^App, host: string, r: Allowed) -> string {
    if !remote_probed(a, host) { return fmt.tprintf("Checking what %s allows you…",host) }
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
    y,w := section_icon(a, y0, .Arrow_Right, "On their PC"), a.width
    r := remote_allowed(a, h.name)
    y += 10 + paragraph(a, 36, y, w-72, allowed_line(a, h.name, r))
    ask := r.known
    icon_button(a, {36, y, 168, 40}, .Monitor, "Ask control" if ask && !r.full else "Control",
                {kind=.Control, key=h.name}, ink, !ask || r.full)
    icon_button(a, {216, y, 154, 40}, .Eye, "Ask watch" if ask && !r.view else "Watch",
                {kind=.View, key=h.name}, ink, ask && r.view && !r.full)
    commands := !ask || r.full
    for folder in r.folders { commands ||= folder.name == h.share && folder.rights & eco.CAP_RUN != 0 }
    folders := Intent{kind=.Shares, key=h.name}
    folders_label := "Close" if a.request_host==h.name else "Folders"
    if commands {
        icon_button(a, {382, y, 142, 40}, .Terminal, "Terminal", {kind=.Shell, key=h.name})
        if !r.full && h.share == "" {
            icon_button(a, {536, y, 132, 40}, .Folder, folders_label, folders, muted)
        }
    } else {
        icon_button(a, {382, y, 142, 40}, .Folder, folders_label, folders)
    }
    y += 54
    if h.share != "" {
        text(a, {36, y, w-260, 32}, fmt.tprintf("Scoped to folder %s", h.share), muted, 0)
        button(a, {w-204, y, 168, 32}, "Clear folder", {kind=.Scope, key=h.name, value="clear"}, accent)
        y += 40
    }
    if a.request_host==h.name && !r.full && h.share=="" {
        field(a, {36, y, w-414, 40}, &a.request_name, "Remote folder name")
        button(a, {w-366, y, 140, 40}, "Use folder", {kind=.Scope, key=h.name})
        button(a, {w-212, y, 176, 40}, "Ask for folder", {kind=.Request, key=h.name}, ink, true)
        y += 54
    }
    if commands {
        text(a, {36, y, 108, 40}, "Agent", muted)
        segment(a, {148, y, w-454, 40}, {"GPT","Gemini","Claude"}, int(a.cfg.agent), .Provider)
        button(a, {w-294, y, 134, 40}, "Open agent", {kind=.Agent, key=h.name})
        icon_button(a, {w-150, y, 114, 40}, .Sliders, "Term", {kind=.Settings}, muted)
        if a.task.kind==.Agent && a.task.host==h.name && !busy {
            id := strings.trim_space(string(a.task.bytes[:a.task.used]))
            if hex_id(id,32) {
                y += 48
                button(a, {w-196, y, 160, 36}, "Resume session", {kind=.Attach, key=h.name, value=id}, accent)
            }
        }
        y += 54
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
    y = section_icon(a, y+18, .Spark, fmt.tprintf("Agents on %s in T3 Code", host))
    pub,_ := eco.parse_peer(key)
    r := remote_allowed(a,host)
    if r.agents != "" {
        until := "" if r.agents_left == 0 else fmt.tprintf(" · %s",time_left(eco.unix_now()+r.agents_left,eco.unix_now()))
        info := fmt.tprintf("%s · %s%s", provider_names(r.agents),
                            r.agents_folder if r.agents_folder != "" else "Any folder", until)
        y += 10+paragraph(a,36,y,w-72,info)
    }
    added := T3_Entry{}
    for entry in a.t3 { if entry.host == host { added = entry } }
    x := 36
    given := r.agents != "" || a.joined == host
    if !given && key != "" {
        button(a,{x,y,176,38},"Close" if a.choosing_agent_folder else "Ask to use agents",
               {kind=.RequestAgents,key=host},ink,!a.choosing_agent_folder)
        x += 188
    }
    if given || !r.known {
        button(a,{x,y,172,38},"Add to T3 Code" if added == {} else "Update T3 Code",{kind=.T3Add,key=host},ink,given && added == {})
        x += 184
        button(a,{x,y,168,38},"Check availability",{kind=.DiscoverAgents,key=host},muted)
    }
    y += 50
    if added != {} {
        text(a,{36,y,w-272,36},fmt.tprintf("In T3 Code  ·  %s%s",fmt.tprintf("Folder %s",added.share) if added.share != "" else "Any folder",
             "  ·  Limits active" if added.usage else ""),muted,0)
        button(a,{w-220,y,184,36},"Remove from T3",{kind=.T3Remove,key=host},danger)
        y += 44
    }
    if a.choosing_agent_folder && r.agents == "" {
        any_folder := false
        for share in a.policy.shares {
            grant := eco.share_grant(&a.policy,pub,share.name,eco.unix_now())
            if grant.mask == 0 { continue }
            if !any_folder {
                text(a,{36,y,w-72,26},"Choose a local folder:",ink,0)
                y += 28
                any_folder = true
            }
            row(a,y,share.name,"Full access" if grant.mask & eco.CAP_VIEW != 0 else
                fmt.tprintf("%s  ·  %s",short_rights(grant.mask),time_left(grant.expiry,eco.unix_now())),"Send request",
                {kind=.RequestAgents,key=host,value=share.name})
            y += 70
        }
        if !any_folder {
            row(a,y,"Share a folder first",fmt.tprintf("Assign a folder to %s first.",host),"Choose",
                {kind=.NewShare} if len(a.policy.shares) == 0 else {kind=.Select,key=key})
            y += 70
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
    text(a,{28,82,w-258,26},fmt.tprintf("%s wants to use your agents on %s",q.label,q.name),accent)
    text(a,{w-220,82,192,26},fmt.tprintf("Key %s",q.key[:12]),muted,0)
    text(a,{28,111,w-56,24},"Uses your subscriptions; files stay on the other computer.",ink,0)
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
        note := "This connection"
        if a.agent_period == len(agent_periods)-1 { note = "Until revoked" }
        else if a.agent_period != 0 { note = "Survives reconnect" }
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
    title, info := fmt.tprintf("%s requests folder %s",q.label,q.name), q.folder
    rights, always := rights_summary(q.mask), "Always allow"
    if full {
        title, rights = fmt.tprintf("%s requests full access",q.label), ""
        info = "Screen control, clipboard, files and commands."
        always = "Always allow full access"
    } else if view {
        title, rights = fmt.tprintf("%s requests to watch screen",q.label), ""
        info = "View and capture only."
        always = "Always allow watching"
    }
    note := ""
    limited := q.mask != 0 && limited_rights(a,q.mask) != 0
    if limited && (full || view) {
        note = raise_note(a,len(modes)-1,q.key)
    } else if limited {
        labels := mode_labels
        note = fmt.tprintf("Limited to “%s” until raised.",labels[current_mode(a)])
    }
    extra := 0 if note == "" else paragraph_height(a,w-56,note)+4
    fill(a,{0,74,w,148+extra},0x112e29)
    text(a,{28,82,w-258,28},title,accent)
    text(a,{w-220,82,192,26},fmt.tprintf("Key %s",q.key[:12]),muted,0)
    if q.mask == 0 {
        text(a,{28,116,w-56,24},"Unknown folder. Add it in Folders or deny.",warn,0)
    } else {
        text(a,{28,112,w-56,24},info,ink if full || view else muted,0)
        if note != "" { _ = paragraph(a,28,142,w-56,note,warn) }
    }
    y := 168+extra
    if q.mask != 0 {
        text(a,{28,y,w-500,36},rights,warn,0)
        save := fmt.tprintf("allow-share\t%s\talways",q.ticket)
        if limited && (full || view) {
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

    nav_labels := [2]string{"Devices", "Folders"}
    nav_glyphs := [2]Glyph{.Devices, .Folder}
    nav_pages  := [2]Page{.Devices, .Shares}
    step := min(124, (a.width - 260) / 2)
    for i in 0..<2 {
        r := Box{156 + i*step, 8, step, 56}
        append(&a.hits, Hit{r, {kind=.Page, index=int(nav_pages[i])}})
        selected := a.page == nav_pages[i]
        hover := inside(r, a.mx, a.my)
        fg: u32 = accent if selected else (ink if hover else muted)
        tw := text_width(a, nav_labels[i], 1)
        total := 15 + 7 + tw
        sx := r.x + max(8, (r.w - total)/2)
        draw_glyph(a, nav_glyphs[i], sx, r.y + (r.h-15)/2, 15, fg)
        text(a, {sx+22, r.y, r.x+r.w-sx-24, r.h}, nav_labels[i], fg, 1)
        if selected { fill(a, {r.x+14, 70, r.w-28, 3}, accent) }
    }

    // Settings gear icon button on the far right.
    gear_r := Box{a.width - 66, 17, 38, 38}
    append(&a.hits, Hit{gear_r, {kind=.Page, index=int(Page.Server)}})
    gear_active := a.page == .Server
    gear_hover := inside(gear_r, a.mx, a.my)
    if gear_active || gear_hover {
        fill(a, gear_r, accent_bg if gear_active else hover_bg, true, 10)
    }
    draw_glyph(a, .Gear, gear_r.x + 10, gear_r.y + 10, 18, accent if gear_active else (ink if gear_hover else muted))
    if gear_active { fill(a, {gear_r.x + 5, 70, gear_r.w - 10, 3}, accent) }

    // Serving is always on while Eco runs; only surface abnormal state in the header.
    if a.status.mode == "" {
        label := "Starting…" if a.server != nil else "Offline"
        bw := text_width(a, label, 0) + 34
        x := gear_r.x - 12 - bw
        fill(a, {x, 21, bw, 30}, panel, true, 15)
        draw_dot(a, x+14, 36, 4, warn if a.server != nil else danger)
        text(a, {x+24, 21, bw-32, 30}, label, muted, 0)
    }

    top := 74
    if p := a.status.pending; p.code != "" {
        fill(a, {0,74,a.width,110}, warn_bg)
        both := eco.return_port(p.label) != 0
        name := strings.split_n(p.label,":",3,context.temp_allocator)[2] if both else p.label
        text(a, {28,78,a.width-230,23}, fmt.tprintf("Verify  %s",name), warn)
        text(a, {28,101,a.width-230,21}, p.address, ink, 0)
        text(a, {a.width-190,80,162,40}, p.code, warn, 2, true)
        if both {
            button(a,{28,128,184,38},"Pair both ways",{kind=.Answer,key=decision(p,"both")},ink,true)
            button(a,{224,128,92,38},"Deny",{kind=.Answer,key=decision(p,"deny")},danger)
            text(a,{338,128,a.width-360,38},"No access until you grant it.",muted,0)
        } else {
            for role, i in ([]string{"guest","trusted","deny"}) {
                labels := [?]string{"Pair (no access)","Pair (full access)","Deny"}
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
