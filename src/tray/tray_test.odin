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
    bad := cfg
    bad.root = "bad\nterminal_command=other"
    testing.expect(t, !save_config(path, bad))
    text, err := eco.read_config(path)
    parsed, valid := parse_config(string(text), dir)
    testing.expect(t, err == nil && valid && parsed == cfg)
    for value in ([]string{"listen_addr=bad", "root_path=relative", "terminal_command= "}) {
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

TICKET :: "1234567890abcdef1234567890abcdef"
KEY :: TICKET+TICKET

@(test)
control_pairing_and_sessions :: proc(t: ^testing.T) {
    row :: "pending\t0123-4567\t"+KEY+"\tguest\t127.0.0.1:23\t"+TICKET+"\n"
    session :: "session\t"+KEY+"\tshare\tr\t0\t127.0.0.1:23\n"
    text :: "running\tRun\n"+row+session+session
    status, ok := parse_status(text)
    testing.expect(t, ok && status.mode == "Run" && status.sessions[KEY] == 2)
    testing.expect_value(t, answer_command(&status, TICKET, .Always, 0), "approve\t0123-4567@"+TICKET+"\tguest")
    testing.expect_value(t, answer_command(&status, TICKET, .Deny, 0), "deny\t0123-4567@"+TICKET)
    testing.expect_value(t, answer_command(&status, KEY[:31]+"0", .Always, 0), "")
    status, ok = parse_status(text+"once\t"+KEY+"\t--control\nonce\t"+KEY+"\tdocs\nscreen\t"+KEY+"\tmac\tcontrol\tonce\n")
    testing.expect(t, ok && len(status.once[KEY]) == 2 && status.once[KEY][0] == "--control")
    testing.expect(t, len(status.screens) == 1 && status.screens[0] == {KEY, "mac", true, true})
    watch, control := screen_devices(&App{status = status})
    testing.expect(t, watch && control)
    // One that has the code made here has no digits, and one press answers it.
    known, understood := parse_status("running\tRun\npending\tknown\t"+KEY+"\tboth:8443:mac\t127.0.0.1:23\t"+TICKET+"\n")
    testing.expect(t, understood && known.pending.code == eco.PAIR_KNOWN)
    testing.expect_value(t, answer_command(&known, TICKET, .Always, 0), "approve\tknown@"+TICKET+"\tboth")
    for bad in ([]string{"", "running\tBad\n", row, text[:len(text)-1], "running\tRun\n"+row+row, "running\tRead\npending\t123\n",
                          "running\tRun\nscreen\t"+KEY+"\tmac\tfull\tonce\n", "running\tRun\nscreen\t"+KEY+"\tmac\twatch\tsoon\n"}) {
        _, valid := parse_status(bad)
        testing.expect(t, !valid)
    }
}

@(test)
answers :: proc(t: ^testing.T) {
    status, ok := parse_status("running\tRun\nrequest\t"+TICKET+"\t"+KEY+"\tmac\t--control\tvc\t.\n")
    testing.expect(t, ok && status.access.mask == eco.SCREEN_ALL)
    testing.expect_value(t, answer_command(&status, TICKET, .Once, 0), "allow-share\t"+TICKET+"\tonce")
    testing.expect_value(t, answer_command(&status, TICKET, .Always, 0), "allow-share\t"+TICKET+"\talways")
    testing.expect_value(t, answer_command(&status, TICKET, .Deny, 0), "reject-share\t"+TICKET)
    // A folder that this computer does not share has nothing to allow yet.
    status, ok = parse_status("running\tRun\nrequest\t"+TICKET+"\t"+KEY+"\tmac\tdocs\t\t\n")
    testing.expect(t, ok && answer_command(&status, TICKET, .Once, 0) == "")
    status, ok = parse_status("running\tRead\nagents-request\t"+TICKET+"\t"+KEY+"\tmac\tmirai\nagents-once\t"+KEY+"\tmirai\tcodex,agy\tno-usage\n")
    testing.expect(t, ok && status.access.agents && status.agent_once[KEY].no_usage)
    testing.expect_value(t, answer_command(&status, TICKET, .Once, 5), "allow-agents\t"+TICKET+"\tonce\tcodex,agy\tno-usage")
    testing.expect_value(t, answer_command(&status, TICKET, .Always, 5|LIMITS), "allow-agents\t"+TICKET+"\talways\tcodex,agy\tusage")
    testing.expect_value(t, answer_command(&status, TICKET, .Once, 0), "")
    testing.expect_value(t, answer_command(&status, TICKET, .Deny, 0), "reject-agents\t"+TICKET)
}

@(test)
request_words :: proc(t: ^testing.T) {
    a := App{}
    a.devices = {{name = "esteban", key = KEY}}
    for part in ([][2]string{{"--control\tvc\t.", "esteban wants to control your screen"}, {"--watch\tv\t.", "esteban wants to watch your screen"},
                             {"--pc\trwxtvgc\t.", "esteban wants full access: your screen, all files and a terminal"}, {"docs\trw\t/docs", "esteban wants to edit docs"},
                             {"docs\t\t", "esteban asks for a folder called docs"}}) {
        ok: bool
        a.status, ok = parse_status(fmt.tprintf("running\tRun\nrequest\t%s\t%s\tmac\t%s\n", TICKET, KEY, part[0]))
        testing.expect(t, ok)
        testing.expect_value(t, request_text(&a), part[1])
    }
}

@(test)
invite_display :: proc(t: ^testing.T) {
    prefix :: "running\tRead\n"
    line :: "invite\tWABC-DEF2\t300\n"
    status, valid := parse_status(prefix+line)
    testing.expect(t, valid && status.invitation == "WABC-DEF2" && status.seconds == 300)
    for data in ([]string{line+line, "invite\tLABC-DEF2\t301\n", "invite\tLABC-DEFO\t60\n", "invite\tLABC-DEF2\t0\n"}) {
        _, ok := parse_status(fmt.tprintf("%s%s", prefix, data))
        testing.expect(t, !ok)
    }
    testing.expect(t, verification_digits("mac   verification code 1234-5678 from guest") == "1234-5678")
    testing.expect(t, verification_digits("verification code 1234-") == "")
    testing.expect(t, verification_digits(eco.PAIR_WAITS + "casa") == "")
    testing.expect_value(t, time_left(4), "1 min")
    testing.expect_value(t, time_left(86400), "24 hours")
    testing.expect_value(t, time_left(604800), "7 days")
}

@(test)
access_of_a_device :: proc(t: ^testing.T) {
    pub, _ := eco.parse_peer(KEY)
    a := App{}
    a.policy, _ = eco.parse_policy(eco.POLICY_HEADER)
    eco.set_peer(&a.policy, pub, false)
    a.policy.peers[0].screen = .Watch
    append(&a.policy.shares, eco.Share{name = "docs", path = "/docs", mask = eco.CAP_READ}, eco.Share{name = "work", path = "/work", mask = eco.CAP_READ})
    append(&a.policy.rules, eco.Rule{pub, "work", eco.CAP_READ|eco.CAP_WRITE})
    r := device_access(&a, KEY)
    testing.expect(t, r.screen == .Watch && !r.screen_once && !r.full && len(r.folders) == 1 && folder_level(r.folders[0].mask) == 1)
    // What it has once goes over what is saved, and says so.
    a.status, _ = parse_status("running\tRun\nonce\t"+KEY+"\t--control\nonce\t"+KEY+"\tdocs\n")
    r = device_access(&a, KEY)
    testing.expect(t, r.screen == .Control && r.screen_once && !r.full && len(r.folders) == 2 && r.folders[0].once && !r.folders[1].once)
    a.status, _ = parse_status("running\tRun\nonce\t"+KEY+"\t--watch\n")
    r = device_access(&a, KEY)
    testing.expect(t, r.screen == .Watch && !r.screen_once)
    a.status, _ = parse_status("running\tRun\nonce\t"+KEY+"\t--pc\n")
    r = device_access(&a, KEY)
    testing.expect(t, r.full && r.full_once && r.screen == .Watch)
    testing.expect(t, uses_here(&a, &Device{key = KEY}) == {items = {0 = {.Terminal, "Full access", true}}, count = 1})
    // Running does not say that it can be edited, and choosing Run or Edit then gives more.
    a.policy.rules[0].mask = eco.CAP_READ|eco.CAP_RUN
    a.status, _ = parse_status("running\tRun\n")
    testing.expect_value(t, level_name(eco.CAP_READ|eco.CAP_RUN), "Read and run")
    for level in 0..<3 { testing.expect_value(t, widens(&a, {kind = .Folder, key = KEY, value = "work", index = level}), level > 0) }
    // The network goes with programs, and survives only while they do.
    network := level_mask(2, 0) | eco.CAP_NET
    testing.expect(t, level_mask(2, network) == network && level_mask(1, network) == eco.CAP_READ|eco.CAP_WRITE)
}

// On Wayland nothing tells the clicks of whoever controls the screen from those of the owner.
@(test)
a_remote_click_gives_nothing :: proc(t: ^testing.T) {
    pub, _ := eco.parse_peer(KEY)
    a := App{blind = true}
    a.policy, _ = eco.parse_policy(eco.POLICY_HEADER)
    eco.set_peer(&a.policy, pub, false)
    a.policy.peers[0].screen = .Control
    a.devices = {{name = "mac", key = KEY, host = "mac"}}
    append(&a.policy.shares, eco.Share{name = "work", path = "/work"})
    append(&a.policy.rules, eco.Rule{pub, "work", eco.CAP_READ|eco.CAP_WRITE})
    a.status, _ = parse_status("running\tRun\nscreen\t"+KEY+"\tmac\tcontrol\talways\n")
    other :: "ab"+KEY[2:]
    more := []Intent{
        {kind = .Answer, key = TICKET, index = int(Answer.Once)}, {kind = .Answer, key = TICKET, index = int(Answer.Always)},
        {kind = .Screen, key = other, index = 1}, {kind = .Full, key = KEY, index = 1}, {kind = .Folder, key = KEY, value = "work", index = 2},
        {kind = .Network, key = KEY, value = "work"}, {kind = .AddFolder, key = KEY, value = "docs"}, {kind = .AskAgents, key = KEY, value = "docs"}, {kind = .Browse, key = KEY},
        {kind = .Accounts, key = KEY, index = 1}, {kind = .Provider, key = KEY}, {kind = .CreateInvite}, {kind = .CopyInvite},
        {kind = .Invitation}, {kind = .Join}, {kind = .Save}}
    less := []Intent{
        {kind = .Answer, key = TICKET, index = int(Answer.Deny)}, {kind = .Screen, key = KEY}, {kind = .Screen, key = KEY, index = 1},
        {kind = .Full, key = KEY}, {kind = .Folder, key = KEY, value = "work", index = 0}, {kind = .Revoke, key = KEY, value = "work"},
        {kind = .Accounts, key = KEY}, {kind = .Forget, key = KEY}, {kind = .Page}}
    testing.expect(t, blind_control(&a))
    for i in more {
        testing.expectf(t, widens(&a, i), "%v", i.kind)
        replace(&a.message, "")
        dispatch(&a, i)
        testing.expect_value(t, a.message, BLIND)
    }
    for i in less { testing.expectf(t, !widens(&a, i), "%v", i.kind) }
    // Somebody with full access gains nothing by it, and who only watches cannot click.
    a.policy.peers[0].full = true
    testing.expect(t, !blind_control(&a))
    a.policy.peers[0].full = false
    a.status, _ = parse_status("running\tRun\nscreen\t"+KEY+"\tmac\twatch\talways\n")
    testing.expect(t, !blind_control(&a))
    a.status, _ = parse_status("running\tRun\nscreen\t"+KEY+"\tmac\tcontrol\talways\n")
    a.blind = false
    testing.expect(t, !blind_control(&a))
    replace(&a.message, "")
}

@(test)
names_for_folders :: proc(t: ^testing.T) {
    p, _ := eco.parse_policy(eco.POLICY_HEADER)
    testing.expect_value(t, share_name(&p, "/home/me/Mis fotos (2024)"), "Mis-fotos-2024")
    testing.expect_value(t, share_name(&p, "/"), "folder")
    append(&p.shares, eco.Share{name = "docs"})
    testing.expect_value(t, share_name(&p, "/a/docs"), "docs-2")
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
    text := "casa\tmirai\tusage\tcodex=eco-casa-codex,agy=eco-casa-agy\nbad line\noffice\twork\tno-usage\tagy=eco-office-agy\nlab\t\tusage\tcodex=eco-lab-codex\n"
    testing.expect(t, eco.save_private(path, transmute([]byte)text))
    entries := load_t3(dir)
    testing.expect(t, len(entries) == 3 && entries[0] == {"casa", "mirai", true, "codex,agy"} && entries[1] == {"office", "work", false, "agy"} &&
                      entries[2] == {"lab", "", true, "codex"})
}

@(test)
remote_permissions :: proc(t: ^testing.T) {
    r := parse_allowed("--pc\trwxtvgc\n--agents\tcodex,agy\tmirai\n--future\tx\n")
    testing.expect(t, r.full && r.view && r.control && r.agents == "codex,agy" && r.agents_folder == "mirai" && len(r.folders) == 0)
    r = parse_allowed("--watch\tv\ndocs\trw\n--agents\tcurl\tmirai\n")
    testing.expect(t, r.view && !r.control && r.agents == "" && len(r.folders) == 1 && folder_level(r.folders[0].rights) == 1)
    r = parse_allowed("")
    testing.expect(t, !r.view && len(r.folders) == 0)
}

// The list keeps what a computer said last in this run, and says nothing for one that never answered.
@(test)
what_the_list_says :: proc(t: ^testing.T) {
    context.allocator = context.temp_allocator
    a: App
    d := Device{name = "casa", host = "casa"}
    set_remote(&a, "casa", "", "Cannot reach casa.", false, 0)
    testing.expect(t, uses_there(&a, &d) == {} && uses_here(&a, &d) == {})
    set_remote(&a, "casa", "", "", true, 0)
    testing.expect(t, uses_there(&a, &d) == {})
    all := Uses{{{.Pointer, "Control screen", false}, {.Folder, "2 folders", false}, {.Spark, "AI accounts", false}}, 3}
    set_remote(&a, "casa", "--control\tvc\ndocs\tr\nwork\trwx\n--agents\tcodex\tdocs\n", "", true, 0)
    testing.expect_value(t, uses_there(&a, &d), all)
    set_remote(&a, "casa", "", "Cannot reach casa.", false, 0)
    testing.expect(t, uses_there(&a, &d) == all && !online(&a, &d))
    set_remote(&a, "casa", "", "casa no longer knows this computer. Pair again.", false, 0)
    testing.expect(t, uses_there(&a, &d) == {})
    set_remote(&a, "casa", "docs\tr\n", "", true, 0)
    testing.expect_value(t, uses_there(&a, &d).items[0].label, "docs")
}

@(test)
plain_errors :: proc(t: ^testing.T) {
    for part in ([][2]string{
        {"eco: remote: request declined", SAID_NO}, {"eco: remote: access request replaced by a newer one", ""},
        {"eco: remote: access request expired", NO_ANSWER}, {"", "casa did not answer."},
        {"eco: no authenticated direct path to the server", "Cannot reach casa."}}) {
        testing.expect_value(t, plain_error(part[0], "casa"), part[1])
    }
}
