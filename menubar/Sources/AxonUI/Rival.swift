import AppKit

/// Another app that opens on Axon's shortcut. macOS lets several apps use the same keys and tells none of them, so Axon looks
/// whether somebody else's window appears together with its own text field. This needs no permission.
struct Rival {
    struct Window: Equatable { var id: Int, app: pid_t, size: CGSize }
    /// The app that opened a window the last time.
    private var suspect: String?

    /// Any window can open by chance at that moment. Twice in a row, by the same app, is no chance.
    mutating func saw(_ app: String?) -> String? {
        defer { suspect = app }
        return app == suspect ? app : nil
    }
    /// The app behind a new window that is large enough to be typed into.
    static func newcomer(_ before: [Window], _ now: [Window], own: pid_t) -> pid_t? {
        now.first { w in w.app != own && w.size.width >= 200 && w.size.height >= 40 && !before.contains { $0.id == w.id } }?.app
    }
    static func windows() -> [Window] {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.compactMap { w in
            guard let id = w[kCGWindowNumber as String] as? Int, let app = w[kCGWindowOwnerPID as String] as? pid_t, w[kCGWindowAlpha as String] as? Double ?? 1 > 0,
                let b = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: b)
            else { return nil }
            return Window(id: id, app: app, size: r.size)
        }
    }
    /// Nil for the parts of macOS that show banners and menus at any time.
    static func name(_ app: pid_t) -> String? {
        let a = NSRunningApplication(processIdentifier: app)
        let system = ["com.apple.notificationcenterui", "com.apple.controlcenter", "com.apple.dock", "com.apple.WindowManager", "com.apple.TextInputMenuAgent", "com.apple.TextInputSwitcher"]
        return a?.bundleIdentifier.map(system.contains) == true ? nil : a?.localizedName
    }
}
