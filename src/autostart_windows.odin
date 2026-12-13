package eco

import w "core:sys/windows"

foreign import registry "system:advapi32.lib"
foreign registry {
    RegDeleteKeyValueW :: proc "system" (key: w.HKEY, subkey, value: w.LPCWSTR) -> w.LSTATUS ---
}

login_registry :: proc(action, command: string) -> (bool, bool) {
    path := w.utf8_to_wstring(`Software\Microsoft\Windows\CurrentVersion\Run`)
    name := w.utf8_to_wstring("EcoTray")
    value := w.utf8_to_utf16(command)
    key := w.HKEY_CURRENT_USER
    size := w.DWORD((len(value)+1)*2)
    switch action {
    case "enable":
        return true, w.RegSetKeyValueW(key, path, name, w.REG_SZ, raw_data(value), size) == 0
    case "disable":
        err := RegDeleteKeyValueW(key, path, name)
        return false, err == 0 || err == 2
    case "status":
        data: [32768]u16
        n := w.DWORD(size_of(data))
        err := w.RegGetValueW(key, path, name, w.RRF_RT_REG_SZ, nil, &data, &n)
        if err != 0 { return false, err == 2 }
        if size != n { return false, true }
        for ch, i in value { if data[i] != ch { return false, true } }
        return true, true
    }
    return false, false
}
