package desktop_wire

import "core:fmt"
import "core:strings"
import "core:unicode/utf8"

// Wire numbers of named keys. Character keys travel as code points instead.
Named_Key :: enum u8 {
    None, Return, Escape, Tab, Space, Backspace, Delete, Insert, Home, End, Page_Up, Page_Down,
    Left, Right, Up, Down,
    F1, F2, F3, F4, F5, F6, F7, F8, F9, F10, F11, F12,
    F13, F14, F15, F16, F17, F18, F19, F20, F21, F22, F23, F24,
    Caps_Lock, Num_Lock, Scroll_Lock, Print, Pause, Menu, Shift, Control, Alt, Meta,
    KP_0, KP_1, KP_2, KP_3, KP_4, KP_5, KP_6, KP_7, KP_8, KP_9,
    KP_Decimal, KP_Add, KP_Subtract, KP_Multiply, KP_Divide, KP_Enter, KP_Equal,
}
NAMED_KEY_MAX :: int(Named_Key.KP_Equal)

Key_Name :: struct {
    name: string,
    key: Named_Key,
}

// Canonical names first, then aliases (including xdotool's).
KEY_NAMES :: [?]Key_Name{
    {"Return", .Return}, {"Escape", .Escape}, {"Tab", .Tab}, {"Space", .Space}, {"Backspace", .Backspace},
    {"Delete", .Delete}, {"Insert", .Insert}, {"Home", .Home}, {"End", .End}, {"Page_Up", .Page_Up},
    {"Page_Down", .Page_Down}, {"Left", .Left}, {"Right", .Right}, {"Up", .Up}, {"Down", .Down},
    {"Caps_Lock", .Caps_Lock}, {"Num_Lock", .Num_Lock}, {"Scroll_Lock", .Scroll_Lock}, {"Print", .Print},
    {"Pause", .Pause}, {"Menu", .Menu}, {"Shift", .Shift}, {"Control", .Control}, {"Alt", .Alt}, {"Meta", .Meta},
    {"KP_Decimal", .KP_Decimal}, {"KP_Add", .KP_Add}, {"KP_Subtract", .KP_Subtract},
    {"KP_Multiply", .KP_Multiply}, {"KP_Divide", .KP_Divide}, {"KP_Enter", .KP_Enter}, {"KP_Equal", .KP_Equal},
    {"Enter", .Return}, {"Esc", .Escape}, {"BackSpace", .Backspace}, {"Del", .Delete}, {"Ins", .Insert},
    {"PageUp", .Page_Up}, {"Prior", .Page_Up}, {"PgUp", .Page_Up},
    {"PageDown", .Page_Down}, {"Next", .Page_Down}, {"PgDn", .Page_Down},
    {"ArrowLeft", .Left}, {"ArrowRight", .Right}, {"ArrowUp", .Up}, {"ArrowDown", .Down},
    {"PrintScreen", .Print}, {"Print_Screen", .Print}, {"ContextMenu", .Menu}, {"Apps", .Menu},
}

CHAR_NAMES :: [?]struct{name: string, char: rune}{
    {"plus", '+'}, {"minus", '-'}, {"equal", '='}, {"comma", ','}, {"period", '.'}, {"slash", '/'},
    {"backslash", '\\'}, {"semicolon", ';'}, {"apostrophe", '\''}, {"quote", '\''}, {"grave", '`'},
    {"backtick", '`'}, {"bracketleft", '['}, {"bracketright", ']'},
}

modifier_bit :: proc(name: string) -> u8 {
    switch {
    case strings.equal_fold(name, "shift"): return MOD_SHIFT
    case strings.equal_fold(name, "ctrl"), strings.equal_fold(name, "control"): return MOD_CTRL
    case strings.equal_fold(name, "alt"), strings.equal_fold(name, "option"), strings.equal_fold(name, "opt"):
        return MOD_ALT
    case strings.equal_fold(name, "meta"), strings.equal_fold(name, "super"), strings.equal_fold(name, "win"),
         strings.equal_fold(name, "windows"), strings.equal_fold(name, "cmd"), strings.equal_fold(name, "command"):
        return MOD_META
    }
    return 0
}

// The lone modifier key for a modifier bit.
MODIFIER_KEYS := [4]Named_Key{.Shift, .Control, .Alt, .Meta}

named_key :: proc(name: string) -> Named_Key {
    for entry in KEY_NAMES {
        if strings.equal_fold(entry.name, name) { return entry.key }
    }
    if len(name) >= 2 && (name[0] == 'F' || name[0] == 'f') {
        number := 0
        for c in transmute([]byte)name[1:] {
            if c < '0' || c > '9' || number > 24 { return .None }
            number = number*10 + int(c-'0')
        }
        if name[1] != '0' && number >= 1 && number <= 24 { return Named_Key(int(Named_Key.F1)+number-1) }
    }
    if len(name) == 4 && strings.equal_fold(name[:3], "kp_") && name[3] >= '0' && name[3] <= '9' {
        return Named_Key(int(Named_Key.KP_0)+int(name[3]-'0'))
    }
    return .None
}

key_name :: proc(key: Named_Key) -> string {
    for entry in KEY_NAMES {
        if entry.key == key { return entry.name }
    }
    if key >= .F1 && key <= .F24 { return fmt.tprintf("F%d", int(key)-int(Named_Key.F1)+1) }
    if key >= .KP_0 && key <= .KP_9 { return fmt.tprintf("KP_%d", int(key)-int(Named_Key.KP_0)) }
    return "?"
}

// Text for a key in error messages: its name or its character.
describe_key :: proc(key: Key) -> string {
    if key.named != 0 { return key_name(Named_Key(key.named)) }
    buffer, n := utf8.encode_rune(key.char)
    return strings.clone(string(buffer[:n]), context.temp_allocator)
}

parse_mods :: proc(text: string) -> (mods: u8, error: string) {
    if text == "" { return 0, "--mods needs modifier names such as Ctrl+Shift" }
    rest := text
    for part in strings.split_iterator(&rest, "+") {
        bit := modifier_bit(part)
        if bit == 0 { return 0, fmt.tprintf("unknown modifier '%s'", part) }
        if mods & bit != 0 { return 0, fmt.tprintf("modifier '%s' is repeated", part) }
        mods |= bit
    }
    return
}

// MOD+MOD+KEY, case-insensitive; `X++` and `plus` are the + key. A trailing modifier name is
// that modifier's own key. ASCII letters fold to lowercase and never imply Shift.
parse_key_spec :: proc(spec: string) -> (key: Key, error: string) {
    if spec == "" { return {}, "empty key spec" }
    mods_text, key_text := "", spec
    if strings.has_suffix(spec, "++") {
        mods_text, key_text = spec[:len(spec)-2], "+"
    } else if spec != "+" {
        if plus := strings.last_index_byte(spec, '+'); plus >= 0 {
            mods_text, key_text = spec[:plus], spec[plus+1:]
        }
    }
    if key_text == "" { return {}, fmt.tprintf("key spec '%s' has no key", spec) }
    if mods_text != "" || strings.has_suffix(spec, "++") {
        if mods_text == "" { return {}, fmt.tprintf("key spec '%s' has an empty modifier", spec) }
        key.mods, error = parse_mods(mods_text)
        if error != "" { return }
    }
    if bit := modifier_bit(key_text); bit != 0 {
        index := 0
        for b := bit; b > 1; b >>= 1 { index += 1 }
        key.named = u8(MODIFIER_KEYS[index])
        return
    }
    if named := named_key(key_text); named != .None {
        key.named = u8(named)
        return
    }
    for entry in CHAR_NAMES {
        if strings.equal_fold(entry.name, key_text) { key.char = entry.char; return }
    }
    char, size := utf8.decode_rune_in_string(key_text)
    if size != len(key_text) || char == utf8.RUNE_ERROR {
        return {}, fmt.tprintf("unknown key '%s'", key_text)
    }
    if !valid_key_char(char) { return {}, "key specs cannot contain control characters" }
    if char >= 'A' && char <= 'Z' { char += 'a'-'A' }
    key.char = char
    return
}
