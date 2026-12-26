import AxonDaemonCore
import Foundation

/// The apps of a Linux desktop, read from the files that its menus are made of.
struct LinuxApps {
    /// Prints every app's main section after a line with its file name, and then the default browsers.
    static let command = #"""
        for f in ~/.local/share/applications/*.desktop /usr/local/share/applications/*.desktop /usr/share/applications/*.desktop /var/lib/snapd/desktop/applications/*.desktop /var/lib/flatpak/exports/share/applications/*.desktop; do
          [ -f "$f" ] && echo "@${f##*/}" && awk '/^\[/{on = $0 == "[Desktop Entry]"} on && /^(Name(\[[A-Za-z_@]+\])?|Exec|Categories|NoDisplay|Hidden|Terminal)=/' "$f"
        done
        for f in ~/.config/mimeapps.list /etc/xdg/mimeapps.list /usr/local/share/applications/mimeapps.list /usr/share/applications/mimeapps.list /usr/share/applications/gnome-mimeapps.list; do
          [ -f "$f" ] && sed -n 's|^x-scheme-handler/https=|=|p' "$f"
        done
        cat /proc/[0-9]*/comm 2>/dev/null | sort -u | sed 's/^/+/'
        """#

    private(set) var apps: [InstalledApp] = []
    private(set) var browser: InstalledApp?

    init(_ printed: String) {
        var files: [(id: String, fields: [String: String])] = [], defaults: [String] = [], running = Set<String>()
        for line in printed.components(separatedBy: "\n") {
            if line.hasPrefix("@") { files.append((String(line.dropFirst()), [:])); continue }
            if line.hasPrefix("=") { defaults += line.dropFirst().split(separator: ";").map(String.init); continue }
            if line.hasPrefix("+") { running.insert(String(line.dropFirst())); continue }
            guard !files.isEmpty, let at = line.firstIndex(of: "=") else { continue }
            files[files.count - 1].fields[String(line[..<at])] = String(line[line.index(after: at)...])
        }
        var byID: [String: InstalledApp] = [:]
        for (id, f) in files where byID[id] == nil {
            guard let name = f["Name"], let exec = f["Exec"], !["NoDisplay", "Hidden", "Terminal"].contains(where: { f[$0] == "true" }), f["Categories"]?.contains("ConsoleOnly") != true else { continue }
            let command = exec.replacing(#"\s*%[a-zA-Z]"#, with: "").replacingOccurrences(of: "\"", with: "")
            let program = (command.split(separator: " ").first.map(String.init) ?? "") as NSString
            let app = InstalledApp(
                name, opens: command, isBrowser: f["Categories"]?.contains("WebBrowser") == true, isRunning: running.contains(String(program.lastPathComponent.prefix(15))), // Linux cuts process names there
                otherNames: f.filter { $0.key.hasPrefix("Name[") }.map(\.value) + [program.lastPathComponent])
            byID[id] = app; apps.append(app)
        }
        browser = defaults.compactMap { byID[$0] }.first ?? apps.first(where: \.isBrowser)
    }
}
