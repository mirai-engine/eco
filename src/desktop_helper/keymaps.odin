// Named-key tables of every helper backend, kept platform-neutral so tests check them anywhere.
package main

import dw "../desktop_wire"

// Keysyms of the named keys; Meta is Super on X11.
X11_KEYSYMS := [dw.Named_Key]uint{
    .None = 0, .Return = 0xff0d, .Escape = 0xff1b, .Tab = 0xff09, .Space = 0x20, .Backspace = 0xff08,
    .Delete = 0xffff, .Insert = 0xff63, .Home = 0xff50, .End = 0xff57, .Page_Up = 0xff55, .Page_Down = 0xff56,
    .Left = 0xff51, .Right = 0xff53, .Up = 0xff52, .Down = 0xff54,
    .F1 = 0xffbe, .F2 = 0xffbf, .F3 = 0xffc0, .F4 = 0xffc1, .F5 = 0xffc2, .F6 = 0xffc3, .F7 = 0xffc4,
    .F8 = 0xffc5, .F9 = 0xffc6, .F10 = 0xffc7, .F11 = 0xffc8, .F12 = 0xffc9, .F13 = 0xffca, .F14 = 0xffcb,
    .F15 = 0xffcc, .F16 = 0xffcd, .F17 = 0xffce, .F18 = 0xffcf, .F19 = 0xffd0, .F20 = 0xffd1, .F21 = 0xffd2,
    .F22 = 0xffd3, .F23 = 0xffd4, .F24 = 0xffd5,
    .Caps_Lock = 0xffe5, .Num_Lock = 0xff7f, .Scroll_Lock = 0xff14, .Print = 0xff61, .Pause = 0xff13,
    .Menu = 0xff67, .Shift = 0xffe1, .Control = 0xffe3, .Alt = 0xffe9, .Meta = 0xffeb,
    .KP_0 = 0xffb0, .KP_1 = 0xffb1, .KP_2 = 0xffb2, .KP_3 = 0xffb3, .KP_4 = 0xffb4, .KP_5 = 0xffb5,
    .KP_6 = 0xffb6, .KP_7 = 0xffb7, .KP_8 = 0xffb8, .KP_9 = 0xffb9, .KP_Decimal = 0xffae, .KP_Add = 0xffab,
    .KP_Subtract = 0xffad, .KP_Multiply = 0xffaa, .KP_Divide = 0xffaf, .KP_Enter = 0xff8d, .KP_Equal = 0xffbd,
}

// Latin-1 keysyms equal their code points; other characters use the Unicode keysym range.
char_keysym :: proc(char: rune) -> uint {
    if (char >= 0x20 && char <= 0x7e) || (char >= 0xa0 && char <= 0xff) { return uint(char) }
    return 0x01000000 | uint(char)
}

Windows_Key :: struct {
    vk: u16,
    extended: bool,
}

// Virtual-key codes; arrows, the editing block, Print, Menu, KP_Divide, KP_Enter (Return with
// the extended flag), Num_Lock and the Windows key are extended keys.
WINDOWS_KEYS := [dw.Named_Key]Windows_Key{
    .None = {}, .Return = {0x0d, false}, .Escape = {0x1b, false}, .Tab = {0x09, false},
    .Space = {0x20, false}, .Backspace = {0x08, false}, .Delete = {0x2e, true}, .Insert = {0x2d, true},
    .Home = {0x24, true}, .End = {0x23, true}, .Page_Up = {0x21, true}, .Page_Down = {0x22, true},
    .Left = {0x25, true}, .Right = {0x27, true}, .Up = {0x26, true}, .Down = {0x28, true},
    .F1 = {0x70, false}, .F2 = {0x71, false}, .F3 = {0x72, false}, .F4 = {0x73, false}, .F5 = {0x74, false},
    .F6 = {0x75, false}, .F7 = {0x76, false}, .F8 = {0x77, false}, .F9 = {0x78, false}, .F10 = {0x79, false},
    .F11 = {0x7a, false}, .F12 = {0x7b, false}, .F13 = {0x7c, false}, .F14 = {0x7d, false},
    .F15 = {0x7e, false}, .F16 = {0x7f, false}, .F17 = {0x80, false}, .F18 = {0x81, false},
    .F19 = {0x82, false}, .F20 = {0x83, false}, .F21 = {0x84, false}, .F22 = {0x85, false},
    .F23 = {0x86, false}, .F24 = {0x87, false},
    .Caps_Lock = {0x14, false}, .Num_Lock = {0x90, true}, .Scroll_Lock = {0x91, false}, .Print = {0x2c, true},
    .Pause = {0x13, false}, .Menu = {0x5d, true}, .Shift = {0xa0, false}, .Control = {0xa2, false},
    .Alt = {0xa4, false}, .Meta = {0x5b, true},
    .KP_0 = {0x60, false}, .KP_1 = {0x61, false}, .KP_2 = {0x62, false}, .KP_3 = {0x63, false},
    .KP_4 = {0x64, false}, .KP_5 = {0x65, false}, .KP_6 = {0x66, false}, .KP_7 = {0x67, false},
    .KP_8 = {0x68, false}, .KP_9 = {0x69, false}, .KP_Decimal = {0x6e, false}, .KP_Add = {0x6b, false},
    .KP_Subtract = {0x6d, false}, .KP_Multiply = {0x6a, false}, .KP_Divide = {0x6f, true},
    .KP_Enter = {0x0d, true}, .KP_Equal = {0x92, false},
}
