package tray

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import eco ".."

@(test)
config_roundtrip_and_failed_replacement :: proc(t: ^testing.T) {
    dir, e := os.make_directory_temp("", "eco-tray-*", context.temp_allocator)
    testing.expect(t, e == nil)
    if e != nil { return }
    defer _ = os.remove(dir)
    path := fmt.tprintf("%s/tray.conf",dir)
    defer _ = os.remove(path)
    cfg, ok := parse_config("", dir)
    testing.expect(t, ok && cfg.address == "0.0.0.0:8443")
    testing.expect(t, save_config(path,cfg))
    cfg.agent = .GPT
    testing.expect(t, save_config(path,cfg))
    bad := cfg
    bad.root = "bad\nagent_command=codex"
    testing.expect(t, !save_config(path,bad))
    text, err := eco.read_config(path)
    parsed, valid := parse_config(string(text), dir)
    testing.expect(t, err == nil && valid && parsed == cfg)
    migrated := false
    updated, accepted := parse_config(fmt.tprintf("%sauto_start_desktop=true\n",text),dir,&migrated)
    testing.expect(t, accepted && migrated && updated == cfg)
    for old in ([]string{"auto_start_server=true\n", "auto_start_server=false\n"}) {
        migrated = false
        updated, accepted = parse_config(fmt.tprintf("%s%s",text,old),dir,&migrated)
        testing.expect(t, accepted && migrated && updated == cfg)
    }
    for value in ([]string{"listen_addr=bad", "root_path=relative", "auto_start_server=1",
                            "auto_start_desktop=YES", "access_mode=run","unknown=yes",
                            "agent_command=", "agent_command=claude --flag", "agent_command=sh",
                            "agent_command=codex\nagent_command=gemini"}) {
        _, accepted := parse_config(value, dir)
        testing.expectf(t, !accepted, "accepted %s", value)
    }
}

@(test)
instance_lock_and_focus :: proc(t: ^testing.T) {
    dir, e := os.make_directory_temp("", "eco-focus-*", context.temp_allocator)
    testing.expect(t, e == nil)
    if e != nil { return }
    defer _ = os.remove(dir)
    defer _ = os.remove(fmt.tprintf("%s/tray.lock", dir))
    first, path := instance(dir)
    defer _ = os.remove(path)
    defer eco.close_fd(&first)
    testing.expect(t, first >= 0 && !os.exists(path))
    second, _ := instance(dir)
    defer eco.close_fd(&second)
    testing.expect(t, second < 0 && os.exists(path))
}

@(test)
control_pairing_and_sessions :: proc(t: ^testing.T) {
    ticket := "1234567890abcdef1234567890abcdef"
    key := fmt.tprintf("%s%s",ticket,ticket)
    row := fmt.tprintf("pending\t0123-4567\t%s\tguest\t127.0.0.1:23\t%s\n",key,ticket)
    session := fmt.tprintf("session\t%s\tshare\tr\t0\t127.0.0.1:23\n", key)
    text := fmt.tprintf("running\tRun\n%s%s%s",row,session,session)
    status, ok := parse_status(text)
    testing.expect(t, ok && status.mode == "Run" && status.sessions[key] == 2)
    testing.expect_value(t, decision(status.pending, "full"), fmt.tprintf("approve\t0123-4567@%s\tfull",ticket))
    screen := fmt.tprintf("%sonce\t%s\t--control\nscreen\t%s\tmac\tcontrol\tonce\n",text,key,key)
    status, ok = parse_status(screen)
    testing.expect(t, ok && status.once[key] == "Control screen")
    watch, control := screen_devices(&App{status = status})
    testing.expect(t, watch && control)
    status, ok = parse_status(fmt.tprintf("%srequest\t%s\t%s\tmac\t--control\tvc\t.\n",text,ticket,key))
    testing.expect(t, ok && status.access.mask == eco.SCREEN_ALL && status.access.name == eco.REQUEST_CONTROL)
    testing.expect_value(t, decision(status.pending, "guest"), fmt.tprintf("approve\t0123-4567@%s\tguest",ticket))
    testing.expect_value(t, decision(status.pending, "deny"), fmt.tprintf("deny\t0123-4567@%s",ticket))
    testing.expect_value(t, decision({}, "full"), "")
    for bad in ([]string{"", "running\tBad\n", row, text[:len(text)-1],
                          fmt.tprintf("running\tRun\n%s%s",row,row), "running\tRead\npending\t123\n"}) {
        _, valid := parse_status(bad)
        testing.expect(t, !valid)
    }
}

@(test)
ui_actions :: proc(t: ^testing.T) {
    a := App{scroll=44}
    dispatch(&a, {kind=.Page,index=1})
    testing.expect(t, a.page == .Shares && a.scroll == 0)
    dispatch(&a, {kind=.New})
    testing.expect(t, a.adding && a.focus == &a.share)
    dispatch(&a, {kind=.Page,index=2})
    testing.expect(t, !a.adding && a.focus == nil)
    dispatch(&a, {kind=.Right,index=5})
    dispatch(&a, {kind=.Right,index=0})
    args := grant_args("key","work",a.rights)
    testing.expect_value(t, strings.join(args," ",context.temp_allocator), "access grant key work rg")
    testing.expect(t, len(grant_args("key","work",0)) == 0)
    dispatch(&a, {kind=.Access,index=2})
    testing.expect(t, a.custom && a.rights == eco.CAP_READ|eco.CAP_GPU)
    dispatch(&a, {kind=.Access,index=1})
    testing.expect(t, !a.custom && a.rights == eco.CAP_READ|eco.CAP_WRITE)
    dispatch(&a, {kind=.Access,index=0})
    testing.expect(t, !a.custom && a.rights == eco.CAP_READ)
    dispatch(&a, {kind=.Quit})
    testing.expect(t, a.quit)
}

@(test)
agent_requests_and_presets :: proc(t: ^testing.T) {
    ticket := "1234567890abcdef1234567890abcdef"
    key := fmt.tprintf("%s%s",ticket,ticket)
    row := fmt.tprintf("agents-request\t%s\t%s\tmac\tmirai\n",ticket,key)
    once := fmt.tprintf("agents-once\t%s\tmirai\tcodex,agy\tno-usage\n",key)
    status, ok := parse_status(fmt.tprintf("running\tRead\n%s%s",row,once))
    q := status.access
    testing.expect(t,ok && q.agents && q.name=="mirai" && q.label=="mac" && q.key==key)
    testing.expect(t,status.agent_once[key].no_usage && status.agent_once[key].providers=="codex,agy")
    a := App{}
    agent_choices(&a,q.ticket)
    testing.expect_value(t,agent_answer(q,a.agent_mask,a.agent_period),
                         fmt.tprintf("allow-agents\t%s\tonce\tcodex,claude,agy\tusage",ticket))
    dispatch(&a,{kind=.AgentChoice,index=1})
    dispatch(&a,{kind=.AgentChoice,index=3})
    for period,i in agent_periods {
        dispatch(&a,{kind=.AgentPeriod,index=i})
        agent_choices(&a,q.ticket)
        testing.expect_value(t,agent_answer(q,a.agent_mask,a.agent_period),
                             fmt.tprintf("allow-agents\t%s\t%s\tcodex,agy\tno-usage",ticket,period))
    }
    agent_choices(&a,"0123456789abcdef0123456789abcdef")
    testing.expect(t,a.agent_mask==15 && a.agent_period==0)
    testing.expect(t,agent_answer(q,8,1)=="" && agent_answer(q,1,5)=="" && agent_answer({},1,0)=="")
    for bad in ([]string{fmt.tprintf("%s%s",row,row),fmt.tprintf("agents-request\t%s\t%s\tmac\t--pc\n",ticket,key),
                         fmt.tprintf("agents-once\t%s\tmirai\tcodex\tunknown\n",key)}) {
        _, valid := parse_status(fmt.tprintf("running\tRead\n%s",bad))
        testing.expect(t,!valid)
    }
    testing.expect_value(t,time_left(0,4),"No expiry")
    testing.expect_value(t,time_left(100,100),"Expired")
    testing.expect_value(t,time_left(43300,100),"12h left")
    testing.expect_value(t,time_left(604900,100),"7d left")
}

@(test)
invite_display :: proc(t: ^testing.T) {
    prefix :: "running\tRead\n"
    line :: "invite\tWABC-DEF2\t300\n"
    status, valid := parse_status(prefix+line)
    testing.expect(t, valid && status.invitation == "WABC-DEF2" && status.seconds == 300)
    for data in ([]string{line+line, "invite\tLABC-DEF2\t301\n", "invite\tLABC-DEFO\t60\n", "invite\tLABC-DEF2\t0\n"}) {
        _, ok := parse_status(fmt.tprintf("%s%s",prefix,data))
        testing.expect(t, !ok)
    }
    testing.expect(t, verification_digits("mac   verification code 1234-5678 from guest") == "1234-5678")
    testing.expect(t, verification_digits("verification code 1234-") == "")
}

@(test)
access_is_per_device :: proc(t: ^testing.T) {
    one, two, three: [32]byte
    one[0], two[0], three[0] = 1, 2, 3
    a := App{}
    a.policy, _ = eco.parse_policy(eco.POLICY_HEADER)
    eco.set_peer(&a.policy, one, true)
    eco.set_peer(&a.policy, two, false)
    eco.set_peer(&a.policy, three, false)
    a.policy.peers[1].screen = .Control
    append(&a.policy.rules, eco.Rule{two, "work", eco.CAP_READ|eco.CAP_WRITE})
    a.peers = make([]eco.Trust_Entry, 3, context.temp_allocator)
    for key, i in ([]([32]byte){one, two, three}) {
        a.peers[i].key = key
        a.peers[i].label[0], a.peers[i].label_len = u8('a'+i), 1
    }
    testing.expect_value(t, access_summary(&a, &a.peers[0]), "Full access")
    testing.expect_value(t, access_summary(&a, &a.peers[1]), "Control screen, 1 folder")
    testing.expect_value(t, access_summary(&a, &a.peers[2]), "No access")
}

@(test)
full_access_needs_confirmation :: proc(t: ^testing.T) {
    a := App{}
    dispatch(&a, {kind = .Full, key = "peer"})
    testing.expect(t, a.confirm == .Full)
    // Any other action withdraws the pending confirmation.
    dispatch(&a, {kind = .Access, index = 1})
    testing.expect(t, a.confirm == .None)
    dispatch(&a, {kind = .Watch, key = "peer"})
    testing.expect(t, a.confirm == .Watch)
    // The page is showing no such device, so this must not touch the policy.
    dispatch(&a, {kind = .GiveFull, key = "peer"})
    testing.expect(t, a.confirm == .None && strings.has_prefix(a.message, "Action failed"))
}

@(test)
t3_computers :: proc(t: ^testing.T) {
    dir, e := os.make_directory_temp("", "eco-t3-*", context.temp_allocator)
    testing.expect(t, e == nil)
    if e != nil { return }
    defer _ = os.remove(dir)
    testing.expect(t, len(load_t3(dir)) == 0)
    path := fmt.tprintf("%s/t3.conf", dir)
    defer _ = os.remove(path)
    text := "casa\tmirai\tusage\tcodex=eco-casa-codex\nbad line\noffice\twork\tno-usage\tagy=eco-office-agy\nlab\t\tusage\tcodex=eco-lab-codex\n"
    testing.expect(t, eco.save_private(path, transmute([]byte)text))
    entries := load_t3(dir)
    testing.expect(t, len(entries) == 3 && entries[0] == {"casa", "mirai", true} && entries[1] == {"office", "work", false} &&
                      entries[2] == {"lab", "", true})
}

@(test)
remote_permissions :: proc(t: ^testing.T) {
    a := App{allowed_host = "linux"}
    line :: proc(a: ^App, text: string) -> string {
        a.allowed = text
        return allowed_line(a, "linux", remote_allowed(a, "linux"))
    }
    testing.expect_value(t, line(&a, ""), "Checking what linux allows you…")
    a.allowed_known = true
    testing.expect_value(t, line(&a, ""), "linux did not answer. It may be off, or run an older Eco.")
    testing.expect_value(t, line(&a, "\n"), "linux has not given you access. You can ask, and its owner decides.")
    testing.expect_value(t, line(&a, "--watch\tv\ndocs\trw\n"), "linux lets you watch its screen and use its folder docs.")
    testing.expect_value(t, line(&a, "--control\tvc\n"), "linux lets you control its screen.")
    full := "--pc\trwxtvgc\n--agents\tcodex,agy\tmirai\n--future\tx\n"
    testing.expect_value(t, line(&a, full), "linux gives you full access.")
    r := parse_allowed(full)
    testing.expect(t, r.known && r.full && r.view && r.control && r.agents == "codex,agy" && r.agents_folder == "mirai")
    testing.expect(t, len(r.folders) == 0 && parse_allowed("--agents\tcurl\tmirai\n").agents == "" && !parse_allowed("").known)
    // Another device never shows these permissions.
    testing.expect(t, !remote_allowed(&a, "office").known)
}
