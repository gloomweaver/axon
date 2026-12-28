import AppKit
import ApplicationServices
import Foundation

public struct ToolError: Error, CustomStringConvertible {
    public let description: String
    public init(_ d: String) { description = d }
}

/// An AXUIElement read on demand. Attributes come back in one IPC round trip.
public final class LiveElement: UIElementSource {
    public let element: AXUIElement
    private var cached: UIAttributes?
    private var hidden = (above: 0, below: 0)
    private var cachedChildren: [UIElementSource]?
    private var titleElement: AXUIElement?

    /// All rows of a table, not only those in view.
    private let whole: Bool

    public init(_ element: AXUIElement, whole: Bool = false) { self.element = element; self.whole = whole }

    private static let names =
        [
            kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute,
            "AXPlaceholderValue", kAXHelpAttribute, kAXEnabledAttribute, kAXFocusedAttribute, kAXSelectedAttribute,
            kAXPositionAttribute, kAXSizeAttribute, kAXChildrenAttribute, "AXVisibleRows", kAXTitleUIElementAttribute,
        ] as CFArray

    public func attributes() -> UIAttributes {
        if let cached { return cached }
        var a = UIAttributes()
        // A window can hold parts that belong to another process, such as a sign-in sheet.
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        if Guard.hides(pid) {
            a.role = kAXStaticTextRole; a.value = "(hidden: protected by Axon)"
            cached = a
            cachedChildren = []
            return a
        }
        var raw: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, Self.names, AXCopyMultipleAttributeOptions(), &raw) == .success,
            let v = raw as? [AnyObject], v.count == 15
        else {
            cached = a
            cachedChildren = []
            return a
        }
        func str(_ i: Int) -> String { v[i] as? String ?? "" }
        a.role = str(0); a.subrole = str(1); a.title = str(2); a.description = str(3)
        if a.subrole != kAXSecureTextFieldSubrole { a.value = Self.describe(v[4], role: a.role) }
        a.placeholder = str(5); a.help = str(6)
        a.enabled = v[7] as? Bool ?? true
        a.focused = v[8] as? Bool ?? false
        a.selected = v[9] as? Bool ?? false
        if let p = Self.point(v[10]), let s = Self.size(v[11]) { a.frame = CGRect(origin: p, size: s) }
        // Long tables report every row as a child; only the visible ones are useful.
        let rows = Self.elements(v[13])
        let kids = Self.elements(v[12])
        if rows.isEmpty {
            cachedChildren = kids.map { LiveElement($0, whole: whole) }
        } else if whole {
            // The columns have the same cells once more.
            cachedChildren = kids.filter { Self.role($0) != kAXColumnRole }.map { LiveElement($0, whole: true) }
        } else {
            cachedChildren = (rows + kids.filter { ![kAXRowRole, kAXColumnRole].contains(Self.role($0)) }.prefix(20)).map { LiveElement($0) }
            let all = Self.elements(Self.copy(element, kAXRowsAttribute))
            if all.count > rows.count, all.count <= TreePruner.shortTable {
                cachedChildren = all.map { LiveElement($0) } + (cachedChildren ?? []).dropFirst(rows.count)
            } else if all.count > rows.count, let first = all.firstIndex(where: { CFEqual($0, rows[0]) }) {
                hidden = (first, max(0, all.count - first - rows.count))
            }
        }
        if a.subrole == kAXSecureTextFieldSubrole { cachedChildren = [] } // some apps repeat the contents there
        if CFGetTypeID(v[14]) == AXUIElementGetTypeID() { titleElement = (v[14] as! AXUIElement) }
        // Safari calls it "smart search field", and models then use it to search the page that is open.
        if a.role == kAXTextFieldRole, Self.string(element, kAXIdentifierAttribute) == "WEB_BROWSER_ADDRESS_AND_SEARCH_FIELD" { a.description = "address" }
        cached = a
        return a
    }

    public func hiddenRows() -> (above: Int, below: Int) { _ = attributes(); return hidden }
    public func children() -> [UIElementSource] { _ = attributes(); return cachedChildren ?? [] }
    public func actions() -> [String] {
        var names: CFArray?
        guard AXUIElementCopyActionNames(element, &names) == .success else { return [] }
        return names as? [String] ?? []
    }
    public func externalLabel() -> String {
        _ = attributes()
        guard let titleElement else { return "" }
        return Self.string(titleElement, kAXValueAttribute) ?? Self.string(titleElement, kAXTitleAttribute) ?? ""
    }

    // MARK: Raw helpers

    static func copy(_ e: AXUIElement, _ name: String) -> AnyObject? {
        var out: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, name as CFString, &out) == .success ? out : nil
    }
    static func string(_ e: AXUIElement, _ name: String) -> String? { copy(e, name) as? String }
    static func role(_ e: AXUIElement) -> String { string(e, kAXRoleAttribute) ?? "" }
    static func child(_ e: AXUIElement, _ name: String) -> AXUIElement? {
        guard let v = copy(e, name), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }
    static func elements(_ v: AnyObject?) -> [AXUIElement] {
        guard let list = v as? [AnyObject] else { return [] }
        return list.filter { CFGetTypeID($0) == AXUIElementGetTypeID() }.map { $0 as! AXUIElement }
    }
    static func point(_ v: AnyObject?) -> CGPoint? {
        guard let v, CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var p = CGPoint.zero
        return AXValueGetValue(v as! AXValue, .cgPoint, &p) ? p : nil
    }
    static func size(_ v: AnyObject?) -> CGSize? {
        guard let v, CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var s = CGSize.zero
        return AXValueGetValue(v as! AXValue, .cgSize, &s) ? s : nil
    }
    static func frame(_ e: AXUIElement) -> CGRect? {
        guard let p = point(copy(e, kAXPositionAttribute)), let s = size(copy(e, kAXSizeAttribute)) else { return nil }
        return CGRect(origin: p, size: s)
    }
    static func describe(_ v: AnyObject, role: String) -> String {
        if let s = v as? String { return s }
        if let n = v as? NSNumber {
            if ["AXCheckBox", "AXRadioButton", "AXSwitch", "AXDisclosureTriangle"].contains(role) {
                return n.intValue == 0 ? "off" : (n.intValue == 1 ? "on" : "mixed")
            }
            return n.stringValue
        }
        return ""
    }
    static func isSettable(_ e: AXUIElement, _ name: String) -> Bool {
        var s: DarwinBoolean = false
        return AXUIElementIsAttributeSettable(e, name as CFString, &s) == .success && s.boolValue
    }
}

public struct AppInfo {
    public let pid: pid_t
    public let name: String
    public let bundleID: String
    public var json: [String: Any] { ["name": name, "bundle_id": bundleID, "pid": Int(pid)] }
}

public enum Apps {
    /// AppKit's running-application state is only refreshed on the main run loop.
    static func onMain<T>(_ body: () -> T) -> T {
        Thread.isMainThread ? body() : DispatchQueue.main.sync(execute: body)
    }
    /// Axon's own window holds the "Allow" button, so the agent must never be able to reach it.
    static let ownUI = "dev.axon.app"
    static func info(_ a: NSRunningApplication) -> AppInfo {
        AppInfo(pid: a.processIdentifier, name: a.localizedName ?? "", bundleID: a.bundleIdentifier ?? "")
    }
    public static func frontmost() -> AppInfo? { onMain { NSWorkspace.shared.frontmostApplication.map(info) } }

    public static func find(_ name: String) -> AppInfo? {
        let want = name.lowercased().replacingOccurrences(of: ".app", with: "")
        return onMain {
            let apps = NSWorkspace.shared.runningApplications
                .filter { $0.activationPolicy != .prohibited && $0.bundleIdentifier != ownUI }
                .sorted { $0.activationPolicy.rawValue < $1.activationPolicy.rawValue }
            let exact = apps.first {
                $0.localizedName?.lowercased() == want || $0.bundleIdentifier?.lowercased() == want
                    || $0.bundleURL?.deletingPathExtension().lastPathComponent.lowercased() == want
            }
            if let found = exact ?? apps.first(where: { $0.localizedName?.lowercased().contains(want) ?? false }) { return info(found) }
            // "VS Code" and names said in Russian. Only apps with windows, so that no helper is taken for one.
            let shown = apps.filter { $0.activationPolicy == .regular }
            guard case .one(let app) = AppNames.match(name, in: shown.map { InstalledApp($0.localizedName ?? "") }) else { return nil }
            return shown.first { $0.localizedName == app.name }.map(info)
        }
    }

    /// The apps in the usual folders and those that run. Reading the folders needs no permission.
    public static func installed() -> [InstalledApp] {
        let files = FileManager.default
        func list(_ dir: String, deeper: Bool = true) -> [String] {
            ((try? files.contentsOfDirectory(atPath: dir)) ?? []).filter { !$0.hasPrefix(".") }.flatMap { $0.hasSuffix(".app") ? ["\(dir)/\($0)"] : deeper && !$0.contains(".") ? list("\(dir)/\($0)", deeper: false) : [] }
        }
        let (running, browsers) = onMain {
            (
                NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && $0.bundleIdentifier != ownUI }.compactMap { $0.bundleURL?.path },
                NSWorkspace.shared.urlsForApplications(toOpen: aPage).map(name)
            )
        }
        var seen = Set<String>()
        return (["/Applications", "/System/Applications", "/System/Cryptexes/App/System/Applications", NSHomeDirectory() + "/Applications"].flatMap { list($0) } + ["/System/Library/CoreServices/Finder.app"] + running)
            .filter { $0.hasSuffix(".app") && seen.insert(name(URL(fileURLWithPath: $0))).inserted }
            .map { path in
                let n = name(URL(fileURLWithPath: path))
                return InstalledApp(n, opens: path, isBrowser: browsers.contains(n), isRunning: running.contains { name(URL(fileURLWithPath: $0)) == n })
            }
    }
    static let folders = ["/Applications", "/Applications/Utilities", "/System/Applications", "/System/Applications/Utilities", "/System/Cryptexes/App/System/Applications", NSHomeDirectory() + "/Applications"]
    private static let aPage = URL(string: "https://example.com")!
    private static func name(_ app: URL) -> String { app.deletingPathExtension().lastPathComponent }
    public static func defaultBrowser() -> InstalledApp? { onMain { NSWorkspace.shared.urlForApplication(toOpen: aPage) }.map { InstalledApp(name($0), opens: $0.path, isBrowser: true) } }

    /// The installed app somebody means. Nil when none fits.
    public static func resolve(_ said: String, forPage: Bool = false) throws -> InstalledApp? {
        switch AppNames.match(said, in: installed(), browser: defaultBrowser(), forPage: forPage, translations: translations) {
        case .one(let app): return app
        case .several(let names): throw ToolError.several(said, names)
        case .none: return nil
        }
    }
    /// What an app is called in every language it speaks.
    private static func translations(_ app: InstalledApp) -> [String] {
        let dir = URL(fileURLWithPath: app.opens).appendingPathComponent("Contents/Resources")
        func names(_ d: NSDictionary?) -> [String] { ["CFBundleDisplayName", "CFBundleName"].compactMap { d?[$0] as? String } }
        if let all = NSDictionary(contentsOf: dir.appendingPathComponent("InfoPlist.loctable")) { return all.allValues.flatMap { names($0 as? NSDictionary) } }
        let languages = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasSuffix(".lproj") }
        return languages.flatMap { names(NSDictionary(contentsOf: dir.appendingPathComponent("\($0)/InfoPlist.strings"))) }
    }

    /// Where the app's active window is, as x, y, width and height from the top left, in parts of the main display.
    static func window(of pid: pid_t) -> [Double]? {
        let app = AXUIElementCreateApplication(pid), all = CGDisplayBounds(CGMainDisplayID())
        guard all.width > 0, all.height > 0, let w = LiveElement.child(app, kAXFocusedWindowAttribute) ?? LiveElement.child(app, kAXMainWindowAttribute),
            let f = LiveElement.frame(w)?.intersection(all), f.width > 1, f.height > 1
        else { return nil }
        return [f.minX / all.width, f.minY / all.height, f.width / all.width, f.height / all.height].map { Double($0) }
    }

    /// Setting AXFrontmost works from a background process, unlike cooperative activation.
    @discardableResult
    public static func bringToFront(_ pid: pid_t, timeout: TimeInterval = 2) -> Bool {
        if frontmost()?.pid == pid { return true }
        AXUIElementSetAttributeValue(AXUIElementCreateApplication(pid), kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        onMain { _ = NSRunningApplication(processIdentifier: pid)?.activate() }
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if frontmost()?.pid == pid { return true }
            usleep(30_000)
        }
        return false
    }
}

/// Keeps ids stable: the same element keeps its id between snapshots, and a retired id is never reused.
public final class ElementRegistry {
    public struct Record {
        public let element: AXUIElement
        public let app: AppInfo
        public let role: String
        public let label: String
    }
    private struct Key: Hashable {
        let element: AXUIElement
        static func == (a: Key, b: Key) -> Bool { CFEqual(a.element, b.element) }
        func hash(into h: inout Hasher) { h.combine(CFHash(element)) }
    }
    private var ids: [Key: Int] = [:]
    private var records: [Int: Record] = [:]
    private var next = 1

    public func id(for e: AXUIElement) -> Int {
        if let id = ids[Key(element: e)] { return id }
        defer { next += 1 }
        ids[Key(element: e)] = next // some lists hold the same element twice
        return next
    }
    /// `window` keeps its id too, although it is no entry.
    public func replace(with entries: [TreeEntry], window: (AXUIElement, Int)?, app: AppInfo) {
        ids.removeAll(keepingCapacity: true)
        records.removeAll(keepingCapacity: true)
        if let window { ids[Key(element: window.0)] = window.1 }
        for e in entries {
            guard let live = e.source as? LiveElement else { continue }
            ids[Key(element: live.element)] = e.id
            records[e.id] = Record(element: live.element, app: app, role: e.role, label: e.label)
        }
    }
    public func record(_ id: Int) -> Record? { records[id] }
}

public final class Accessibility {
    let registry = ElementRegistry()
    private let unlocker = Unlocker()
    /// Shows the person what is about to be used (host mode).
    public var highlight: ((CGRect) -> Void)?

    public init() { AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 1.0) }

    /// What System Settings calls it.
    public static var permission: String { if #available(macOS 27, *) { "Device Control and Data Access" } else { "Accessibility" } }
    public static var trusted: Bool { AXIsProcessTrusted() }
    /// Shows the system's own dialog when the permission is missing.
    public static func askForPermission() { AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary) }

    func requireTrust() throws {
        guard Self.trusted else {
            throw ToolError("The permission \(Self.permission) is not granted to axon-daemon. Grant it in System Settings > Privacy & Security.")
        }
    }

    /// Set when a web page was opened, because the browser shows an empty tab until the page answers.
    var pageOpened: (in: pid_t, at: Date)?

    /// Reading a page while it loads shows half of it, and the model then has to look again. A page that stopped growing is ready, even if pictures are still loading.
    private func waitForPage(_ pid: pid_t, _ app: AXUIElement) {
        var end = Date(timeIntervalSinceNow: 4), reloaded = false
        var size = 0, since = Date()
        while Date() < end {
            let page = (LiveElement.child(app, kAXFocusedWindowAttribute) ?? LiveElement.child(app, kAXMainWindowAttribute)).flatMap { Self.scan($0) { LiveElement.role($0) == "AXWebArea" }.found }
            let opened = pageOpened.flatMap { $0.in == pid ? -$0.at.timeIntervalSinceNow : nil } ?? .infinity, expected = opened < 6
            let loading = page.map { LiveElement.copy($0, "AXLoaded") as? Bool == false || expected && LiveElement.copy($0, kAXURLAttribute) == nil } ?? expected
            let empty = expected && page.map { Self.scan($0) { Self.content.contains(LiveElement.role($0)) }.found == nil } ?? expected
            if !loading, !empty { break }
            let now = page.map { Self.scan($0).count } ?? 0
            if now != size {
                if size == 0 { end = max(end, Date(timeIntervalSinceNow: 2)) } // the page came late, so give it a moment
                (size, since) = (now, Date())
            }
            let still = -since.timeIntervalSinceNow
            if size > 5, !empty, still > 1 { break }
            // Safari sometimes shows a new page on screen but never in its accessibility tree. Only loading it again helps.
            if empty, !reloaded, still > (loading ? 3 : 0.7), Apps.frontmost()?.pid == pid, (try? Input.hotkey("cmd+r")) != nil {
                reloaded = true
                pageOpened = (pid, Date())
                end = Date(timeIntervalSinceNow: 4)
                usleep(300_000)
            }
            usleep(100_000)
        }
        if pageOpened?.in == pid { pageOpened = nil }
    }

    private static let content: Set<String> = [kAXStaticTextRole, "AXLink", kAXButtonRole, kAXImageRole, kAXTextFieldRole, kAXTextAreaRole]

    /// Goes through up to 200 elements from the outside in, and stops at the one that is looked for.
    private static func scan(_ root: AXUIElement, for wanted: (AXUIElement) -> Bool = { _ in false }) -> (found: AXUIElement?, count: Int) {
        var all = [root], seen = 0
        while seen < all.count, seen < 200 {
            if wanted(all[seen]) { return (all[seen], seen) }
            all += LiveElement.elements(LiveElement.copy(all[seen], kAXChildrenAttribute))
            seen += 1
        }
        return (nil, seen)
    }

    func fullScreen(_ on: Bool) throws -> String {
        try requireTrust()
        guard let app = Apps.frontmost(), app.bundleID != Apps.ownUI,
            let window = LiveElement.child(AXUIElementCreateApplication(app.pid), kAXFocusedWindowAttribute) ?? LiveElement.child(AXUIElementCreateApplication(app.pid), kAXMainWindowAttribute)
        else {
            throw ToolError("There is no window in front.")
        }
        AXUIElementSetAttributeValue(window, "AXFullScreen" as CFString, on as CFBoolean)
        let end = Date(timeIntervalSinceNow: 2)
        while Date() < end {
            if LiveElement.copy(window, "AXFullScreen") as? Bool == on { return "\(app.name) is \(on ? "in" : "no longer in") full screen." }
            usleep(100_000)
        }
        throw ToolError("\(app.name) cannot show this window in full screen.")
    }

    public func tree(appName: String?, whole: Bool = false) throws -> (text: String, structured: [String: Any]) {
        try requireTrust()
        let app: AppInfo
        if let appName, !appName.isEmpty {
            guard let found = Apps.find(appName) else { throw ToolError("\"\(appName)\" is not running. Use open_app first.") }
            app = found
        } else {
            guard let front = Apps.frontmost(), front.bundleID != Apps.ownUI else { throw ToolError("No app is active.") }
            app = front
        }
        try Guard.read(pid: app.pid)
        let root = AXUIElementCreateApplication(app.pid)
        if unlocker.unlock(app.pid, root) { waitForPage(root) }
        waitForPage(app.pid, root)
        let start = DispatchTime.now().uptimeNanoseconds

        let windows = LiveElement.elements(LiveElement.copy(root, kAXWindowsAttribute))
        let window = LiveElement.child(root, kAXFocusedWindowAttribute) ?? LiveElement.child(root, kAXMainWindowAttribute) ?? windows.first
        let menuBar = LiveElement.child(root, kAXMenuBarAttribute)

        var pruner = TreePruner()
        if whole { pruner.longest = 20_000; pruner.clips = false; pruner.maxEntries = 2000; pruner.maxVisited = 20_000 }
        // New ids handed out in this snapshot must be distinct before the registry is replaced.
        let win = pruner.prune(roots: window.map { [LiveElement($0, whole: whole)] } ?? []) { registry.id(for: ($0 as! LiveElement).element) }
        let menu = pruner.prune(roots: menuBar.map { [LiveElement($0)] } ?? []) { registry.id(for: ($0 as! LiveElement).element) }
        let windowID = window.map { registry.id(for: $0) }
        registry.replace(with: win.entries + menu.entries, window: window.map { ($0, windowID!) }, app: app)
        let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6

        // Window controls alone mean the app draws its own interface.
        let chrome: Set<String> = ["CloseButton", "MinimizeButton", "ZoomButton"]
        let empty = !win.entries.contains { !chrome.contains($0.role) }

        var lines = ["App: \(TreePruner.clean(app.name)) (\(app.bundleID))"]
        lines += win.lines
        let others = windows.filter { w in window.map { !CFEqual($0, w) } ?? true }
            .compactMap { LiveElement.string($0, kAXTitleAttribute) }.filter { !$0.isEmpty }
        if !others.isEmpty { lines.append("Other windows: " + others.prefix(8).map { TreePruner.quote($0) }.joined(separator: ", ")) }
        lines += menu.lines
        if win.truncated { lines.append("(tree truncated)") }
        if empty { lines.append("(no usable elements in the window; use screenshot)") }

        let elements: [[String: Any]] = (win.entries + menu.entries).map { e in
            var d: [String: Any] = ["id": e.id, "role": e.role, "label": e.label]
            if whole, !e.value.isEmpty { d["value"] = e.value }
            if !e.enabled { d["disabled"] = true }
            if let f = e.frame { d["frame"] = [Int(f.minX), Int(f.minY), Int(f.width), Int(f.height)] }
            return d
        }
        var structured: [String: Any] = [
            "app": app.json, "elements": elements, "empty": empty, "digest": win.digest ^ menu.digest,
            "truncated": win.truncated, "elapsed_ms": (ms * 10).rounded() / 10,
        ]
        if whole {
            structured["texts"] = win.texts
            if let f = Screen.window(of: app.pid)?.frame { structured["window"] = [f.minX, f.minY, f.width, f.height].map(Double.init) }
        } else {
            structured["window"] = windowID
        }
        // For Axon itself. It is not in the text that the model reads.
        if let p = win.page as? LiveElement, let u = LiveElement.copy(p.element, kAXURLAttribute) as? URL { structured["page_url"] = u.absoluteString }
        return (lines.joined(separator: "\n"), structured)
    }

    /// After the request a page fills in with a delay. Waits until it has content that stays the same, or gives up.
    private func waitForPage(_ root: AXUIElement) {
        let end = Date().addingTimeInterval(4.5)
        var last = 0
        while Date() < end {
            usleep(250_000)
            guard let w = LiveElement.child(root, kAXFocusedWindowAttribute) ?? LiveElement.child(root, kAXMainWindowAttribute) else { continue }
            let n = Self.pageSize(w)
            if n > 3, n == last { return }
            last = n
        }
    }
    /// How many elements the web pages of a window hold, up to a limit.
    static func pageSize(_ window: AXUIElement) -> Int {
        var queue: [(AXUIElement, Bool)] = [(window, false)], visited = 0, n = 0
        while !queue.isEmpty, visited < 600 {
            let (e, inside) = queue.removeFirst()
            visited += 1
            if inside { n += 1 }
            let page = inside || LiveElement.role(e) == "AXWebArea"
            queue += LiveElement.elements(LiveElement.copy(e, kAXChildrenAttribute)).map { ($0, page) }
        }
        return n
    }

    func resolve(_ id: Int) throws -> ElementRegistry.Record {
        try requireTrust()
        guard let r = registry.record(id) else { throw ToolError("Unknown element id \(id). Call get_ui_tree for current ids.") }
        guard !LiveElement.role(r.element).isEmpty else {
            throw ToolError("Element \(id) (\(r.role) \"\(r.label)\") is gone. Call get_ui_tree again.")
        }
        try Guard.input(r.element)
        return r
    }

    private func reveal(_ r: ElementRegistry.Record) -> CGRect? {
        AXUIElementPerformAction(r.element, "AXScrollToVisible" as CFString)
        guard let f = LiveElement.frame(r.element), f.width >= 1, f.height >= 1 else { return nil }
        highlight?(f)
        return f
    }

    public func click(id: Int) throws -> String { try click(try resolve(id)) }
    func click(_ r: ElementRegistry.Record) throws -> String {
        let name = "\(r.role) \"\(r.label)\""
        if LiveElement.copy(r.element, kAXEnabledAttribute) as? Bool == false { throw ToolError("\(name) is disabled.") }
        let frame = reveal(r)
        let actions = LiveElement(r.element).actions()

        if actions.contains(kAXPressAction) {
            switch AXUIElementPerformAction(r.element, kAXPressAction as CFString) {
            case .success:
                return "Clicked \(name)."
            case .cannotComplete:
                // The press was delivered; the app is busy, usually in a menu or modal dialog.
                // Clicking again here could trigger the action twice.
                return "Clicked \(name). The app has not answered yet, so a menu or dialog may be open."
            case .invalidUIElement: throw ToolError("\(name) is gone. Call get_ui_tree again.")
            default: break
            }
        } else if r.role == "Row", LiveElement.isSettable(r.element, kAXSelectedAttribute),
            AXUIElementSetAttributeValue(r.element, kAXSelectedAttribute as CFString, kCFBooleanTrue) == .success
        {
            return "Selected \(name)."
        }
        guard let frame else { throw ToolError("\(name) has no position on screen and does not support pressing.") }
        try mouseClick(r, at: CGPoint(x: frame.midX, y: frame.midY))
        return "Clicked \(name) with the mouse."
    }

    /// Clicks at a part of the width and height of the app's front window.
    func click(in app: AppInfo, x: CGFloat, y: CGFloat) throws -> String {
        try requireTrust()
        let f = try Screen.frame(of: app)
        let p = CGPoint(x: f.minX + x * f.width, y: f.minY + y * f.height)
        guard Apps.bringToFront(app.pid) else { throw ToolError("Could not bring \(app.name) to the front, so it was not clicked.") }
        try uncovered(p, app)
        try Input.click(at: p)
        return "Clicked in \(app.name)."
    }

    func mouseClick(_ r: ElementRegistry.Record, at p: CGPoint, count: Int = 1, right: Bool = false) throws {
        guard Apps.bringToFront(r.app.pid) else { throw ToolError("Could not bring \(r.app.name) to the front, so it was not clicked.") }
        if let w = LiveElement.child(r.element, kAXWindowAttribute) { AXUIElementPerformAction(w, kAXRaiseAction as CFString) }
        try uncovered(p, r.app)
        try Input.click(at: p, count: count, right: right)
    }

    /// Never click through to another app's window lying on top. The window order settles shortly after activation.
    /// Returns what is at the point.
    @discardableResult
    private func uncovered(_ p: CGPoint, _ app: AppInfo, wait: Double = 0.5) throws -> LiveElement? {
        var cover: pid_t = 0, hit: AXUIElement?
        for _ in 0..<Int(wait / 0.05) {
            hit = nil
            cover = 0
            if AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(p.x), Float(p.y), &hit) == .success, let hit {
                AXUIElementGetPid(hit, &cover)
            }
            // The logo lets clicks through, but the confirmation panel does not.
            if cover == 0 || cover == app.pid { return hit.map { LiveElement($0) } }
            usleep(50_000)
        }
        let who = Apps.onMain { NSRunningApplication(processIdentifier: cover)?.localizedName } ?? "Another app"
        throw ToolError("\(who) covers this place, so it was not clicked.")
    }

    /// The mouse of a program. Points count from the top left corner of the app's window, and never leave it.
    /// With probe it only says what is at the first and the last point.
    public func mouse(_ app: AppInfo, _ points: [CGPoint], ms: Double, scroll: Int?, probe: Bool, cancel: Cancellation) throws -> [String: Any] {
        try requireTrust()
        guard Apps.bringToFront(app.pid) else { throw ToolError("Could not bring \(app.name) to the front.") }
        guard let f = Screen.window(of: app.pid)?.frame else { throw ToolError("\(app.name) has no window.") }
        guard let first = points.first, let last = points.last else { throw ToolError("\"points\" is empty.") }
        for p in points where !(p.x >= 0 && p.y >= 0 && p.x < f.width && p.y < f.height) {
            throw ToolError("(\(Int(p.x)), \(Int(p.y))) is outside the window, which is \(Int(f.width)) x \(Int(f.height)).")
        }
        let path = points.map { CGPoint(x: f.minX + $0.x, y: f.minY + $0.y) }
        var hits: [[String: Any]] = []
        // A notification goes away after some seconds, and must not end a long program.
        for p in first == last ? [path[0]] : [path[0], path[path.count - 1]] {
            guard let e = try uncovered(p, app, wait: 7) else { continue }
            guard probe else { continue } // reading labels would delay the click
            let a = e.attributes()
            hits.append(["role": TreePruner.roleName(a), "label": TreePruner.clean(TreePruner.firstNonEmpty(a.title, a.description, a.role == "AXStaticText" ? a.value : "", TreePruner.gatherText(e, limit: 3)))])
        }
        if probe { return ["elements": hits] }
        let posted = FrameStream.now
        if let scroll { try Input.scroll(at: path[0], by: scroll) } else { try Input.drag(path, ms: ms, cancel: cancel) }
        // A drag at an edge or at the bar takes the window itself along, and every position would be wrong from then on.
        if scroll == nil, path.count > 1, let now = Screen.window(of: app.pid)?.frame, now != f, let w = LiveElement.child(AXUIElementCreateApplication(app.pid), kAXFocusedWindowAttribute) {
            var at = f.origin, size = f.size
            AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, AXValueCreate(.cgPoint, &at)!)
            AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, AXValueCreate(.cgSize, &size)!)
            throw ToolError("This drag moved the window or changed its size, so that was undone. Do not drag from the edges or the bar of the window.")
        }
        return ["time": posted]
    }

    public func moveWindow(pid: pid_t, from: CGRect, to: CGPoint) throws -> String {
        try requireTrust()
        try Guard.read(pid: pid)
        let windows = LiveElement.elements(LiveElement.copy(AXUIElementCreateApplication(pid), kAXWindowsAttribute))
        func near(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) < 2 }
        guard
            let w = windows.first(where: { LiveElement.frame($0).map { near($0.minX, from.minX) && near($0.minY, from.minY) && near($0.width, from.width) && near($0.height, from.height) } ?? false })
        else { throw ToolError("No window has that frame.") }
        var p = to
        AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, AXValueCreate(.cgPoint, &p)!)
        guard let now = LiveElement.frame(w), near(now.minX, to.x), near(now.minY, to.y) else { throw ToolError("The window did not move.") }
        return "Moved."
    }

    /// Sends text to the frontmost app as key presses, for apps that have no text field.
    public func pressKeys(_ text: String, cancel: Cancellation = Cancellation()) throws -> String {
        try requireTrust()
        guard let app = Apps.frontmost() else { throw ToolError("No app is active.") }
        let e = LiveElement.child(AXUIElementCreateApplication(app.pid), kAXFocusedUIElementAttribute)
        if let e, isInATip(e) {
            try Input.hotkey("escape")
            usleep(400_000)
        }
        try Input.type(text, together: false, cancel: cancel)
        return "Typed into \(app.name) with the keyboard."
    }

    /// Text can be set without the keyboard, but Return goes to whatever has the focus, so make sure that is still this element.
    func pressReturn(in id: Int) throws -> String {
        let r = try resolve(id)
        let ready = Apps.bringToFront(r.app.pid) && LiveElement.copy(r.element, kAXFocusedAttribute) as? Bool == true
        guard ready else { throw ToolError("The text was typed, but Return was not pressed: \(r.role) \"\(r.label)\" does not have the keyboard.") }
        try Input.hotkey("return")
        return "Pressed Return."
    }

    /// Apps show tips such as "New: Mode Menu" in a popover that takes the keyboard. Keys meant for the window would be lost there.
    private func isInATip(_ e: AXUIElement) -> Bool {
        guard !TreePruner.textInputs.contains(LiveElement.role(e)) else { return false }
        var at: AXUIElement? = e
        for _ in 0..<12 {
            guard let x = at else { return false }
            if LiveElement.role(x) == kAXPopoverRole { return true }
            at = LiveElement.child(x, kAXParentAttribute)
        }
        return false
    }

    /// Dictation: inserts at the cursor of whatever has keyboard focus. It never uses the clipboard, so there is nothing to restore.
    public func typeFocused(_ text: String) throws -> String {
        try requireTrust()
        try Guard.keyboard()
        guard let app = Apps.frontmost() else { throw ToolError("No app is active.") }
        guard let e = LiveElement.child(AXUIElementCreateApplication(app.pid), kAXFocusedUIElementAttribute),
            TreePruner.textInputs.contains(LiveElement.role(e)) || LiveElement.isSettable(e, kAXSelectedTextAttribute)
        else {
            throw ToolError("No text field has the cursor.")
        }
        if LiveElement.isSettable(e, kAXSelectedTextAttribute) {
            let before = LiveElement.string(e, kAXValueAttribute)
            if AXUIElementSetAttributeValue(e, kAXSelectedTextAttribute as CFString, text as CFString) == .success,
                LiveElement.string(e, kAXValueAttribute) != before
            {
                return "Typed into \(app.name)."
            }
        }
        try Input.type(text)
        return "Typed into \(app.name) with the keyboard."
    }

    public func type(id: Int, text: String, replace: Bool, cancel: Cancellation = Cancellation()) throws -> String { try type(try resolve(id), text: text, replace: replace, cancel: cancel) }
    func type(_ r: ElementRegistry.Record, text: String, replace: Bool, cancel: Cancellation = Cancellation()) throws -> String {
        let name = "\(r.role) \"\(r.label)\""
        let frame = reveal(r)
        let e = r.element
        guard TreePruner.textInputs.contains(LiveElement.role(e)) || LiveElement.isSettable(e, kAXSelectedTextAttribute) else {
            throw ToolError("\(name) does not take text. Use click on it, or hotkey to press keys in the app.")
        }

        func value() -> String? { LiveElement.string(e, kAXValueAttribute) }
        func focused() -> Bool { LiveElement.copy(e, kAXFocusedAttribute) as? Bool ?? false }
        if !focused() { AXUIElementSetAttributeValue(e, kAXFocusedAttribute as CFString, kCFBooleanTrue) }

        let before = value()
        if replace, LiveElement.isSettable(e, kAXValueAttribute),
            AXUIElementSetAttributeValue(e, kAXValueAttribute as CFString, text as CFString) == .success,
            value() == text
        {
            return "Set the text of \(name)."
        }
        // Some apps report success and ignore the edit, so check that the value moved.
        if !replace, !text.isEmpty, LiveElement.isSettable(e, kAXSelectedTextAttribute),
            AXUIElementSetAttributeValue(e, kAXSelectedTextAttribute as CFString, text as CFString) == .success
        {
            let after = value()
            if after != before, after?.contains(text) ?? false { return "Typed into \(name)." }
            if after != before { throw ToolError("\(name) changed the text while it was typed. Read the tree before typing again.") }
        }

        guard Apps.bringToFront(r.app.pid) else { throw ToolError("Could not bring \(r.app.name) to the front, so nothing was typed.") }
        if !focused(), let frame { try mouseClick(r.app, "this element", window: LiveElement.child(r.element, kAXWindowAttribute), at: CGPoint(x: frame.midX, y: frame.midY)); usleep(100_000) }
        guard focused() else { throw ToolError("\(name) did not accept keyboard focus, so nothing was typed.") }
        if replace { try Input.hotkey("cmd+a"); if text.isEmpty { try Input.hotkey("delete") } }
        try Input.type(text, cancel: cancel)
        return "Typed into \(name) with the keyboard."
    }
}
