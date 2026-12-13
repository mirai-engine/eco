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
    testing.expect_value(t, login_text("bad\nExec=", false), "")
}
