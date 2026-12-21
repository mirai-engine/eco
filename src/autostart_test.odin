package eco

import "core:strings"
import "core:testing"

@(test)
login_locations_and_escaping :: proc(t: ^testing.T) {
    testing.expect_value(t, login_path("/me", "", false), "/me/.config/autostart/eco-tray.desktop")
    testing.expect_value(t, login_path("/me", "relative", false), "/me/.config/autostart/eco-tray.desktop")
    testing.expect_value(t, login_path("/me", "/other", false), "/other/autostart/eco-tray.desktop")
    testing.expect_value(t, login_path("/me", "/other", true), "/me/Library/LaunchAgents/com.eco.tray.plist")
    testing.expect(t, strings.contains(login_text("/a b/100%/$x", false), `Exec="/a b/100%%/\\$x" --hidden`))
    testing.expect(t, strings.contains(login_text("/a&b/<>", true), "<string>/a&amp;b/&lt;&gt;</string>"))
    app := login_text("/Apps/Eco.app/Contents/MacOS/eco-tray", true)
    testing.expect(t, strings.contains(app, "<key>AssociatedBundleIdentifiers</key>"))
    testing.expect(t, strings.contains(app, "<string>com.mirai.eco</string>"))
    testing.expect(t, !strings.contains(login_text("/bin/eco-tray", true), "AssociatedBundleIdentifiers"))
    testing.expect_value(t, login_text("bad\nExec=", false), "")
    when ODIN_OS == .Darwin {
        testing.expect(t, !login_item_app("/Users/me/.local/opt/eco/v1/eco-tray"))
        testing.expect(t, app_translocated("/private/var/folders/x/AppTranslocation/Y/d/Eco.app/Contents/MacOS/eco"))
        testing.expect(t, !app_translocated("/Applications/Eco.app/Contents/MacOS/eco"))
    }
}
