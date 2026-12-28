import AxonDaemonCore
import Testing

@testable import AxonEngine

struct LinuxAppsTests {
    private static let printed = """
        @org.gnome.Calculator.desktop
        Name=Calculator
        Name[ru]=Калькулятор
        Exec=gnome-calculator
        Categories=GNOME;Utility;
        @org.gnome.Epiphany.desktop
        Name=Web
        Exec=epiphany %U
        Categories=Network;GNOME;WebBrowser;
        @chromium.desktop
        Name=Chromium
        Exec="/usr/bin/chromium" --new-window %U
        Categories=Network;WebBrowser;
        @vim.desktop
        Name=Vim
        Exec=vim %F
        Terminal=true
        @portal.desktop
        Name=Portal
        Exec=/usr/libexec/portal
        NoDisplay=true
        """
    @Test func readsTheAppsOfTheMenus() {
        let linux = LinuxApps(Self.printed + "\n+gnome-calculato\n+bash")
        #expect(linux.apps.map(\.name) == ["Calculator", "Web", "Chromium"] && linux.apps.map(\.isRunning) == [true, false, false])
        #expect(linux.apps.map(\.opens) == ["gnome-calculator", "epiphany", "/usr/bin/chromium --new-window"])
        #expect(AppNames.match("калькулятор", in: linux.apps) == .one(linux.apps[0]) && AppNames.match("epiphany", in: linux.apps) == .one(linux.apps[1]))
        #expect(linux.browser?.name == "Web")
    }
    @Test func takesTheDefaultBrowserThatIsInstalled() {
        #expect(LinuxApps(Self.printed + "\n=firefox.desktop;chromium.desktop").browser?.name == "Chromium")
        #expect(LinuxApps("").browser == nil)
    }
}
