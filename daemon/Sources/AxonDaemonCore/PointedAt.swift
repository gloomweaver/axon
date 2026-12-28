import AppKit
import ApplicationServices

/// What the person points at right now: the selection in the front app, and the element under the mouse pointer.
/// Reads only what Accessibility gives. It never copies, because that would replace what is on the clipboard.
enum PointedAt {
    static let maxText = 4000, maxFiles = 100, maxElement = 600
    /// Password managers show secrets as ordinary text, and sign-in dialogs are nobody else's business.
    private static let vaults = [
        "1password", "bitwarden", "dashlane", "lastpass", "keepass", "enpass", "protonpass", "nordpass", "com.apple.passwords", "com.apple.keychainaccess", "com.apple.securityagent",
        "com.apple.localauthentication",
    ]
    private static func isPrivate(_ bundleID: String) -> Bool { vaults.contains { bundleID.lowercased().contains($0) } }

    static func read() -> [String: Any] {
        // The pointer can move while the rest is read.
        let mouse = CGEvent(source: nil)?.location
        let deadline = Date(timeIntervalSinceNow: 1)
        var out: [String: Any] = [:]
        if let front = Apps.frontmost(), front.bundleID != Apps.ownUI, !isPrivate(front.bundleID), !Guard.hides(front.pid) {
            out["app"] = front.json
            let root = quick(AXUIElementCreateApplication(front.pid))
            if front.bundleID == "com.apple.finder" { addFiles(root, to: &out) } else { addText(root, deadline, to: &out) }
        }
        if let mouse, Date() < deadline, let e = element(at: mouse) { out["element"] = e }
        return out
    }

    /// An app that hangs must not hold up the request.
    private static func quick(_ e: AXUIElement) -> AXUIElement { AXUIElementSetMessagingTimeout(e, 0.3); return e }

    // MARK: Selected text

    private static func addText(_ root: AXUIElement, _ deadline: Date, to out: inout [String: Any]) {
        func focused() -> AXUIElement? { LiveElement.child(root, kAXFocusedUIElementAttribute).map(quick) }
        var focus = focused()
        if focus == nil {
            // Chromium and Electron build their tree only when asked, and need a moment for it.
            AXUIElementSetAttributeValue(root, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            while focus == nil, Date() < deadline { usleep(100_000); focus = focused() }
        }
        guard let focus, LiveElement.string(focus, kAXSubroleAttribute) != kAXSecureTextFieldSubrole, let text = selection(focus) else { return }
        out["text"] = String(text.prefix(maxText))
        out["length"] = text.count
        // Text with an attachment in it would lose the attachment.
        out["editable"] = !text.contains("\u{FFFC}") && LiveElement.isSettable(focus, kAXSelectedTextAttribute)
    }
    private static func selection(_ e: AXUIElement) -> String? {
        var text = LiveElement.string(e, kAXSelectedTextAttribute) ?? ""
        if text.isEmpty, let range = LiveElement.copy(e, "AXSelectedTextMarkerRange") { // web pages
            text = ask(e, "AXStringForTextMarkerRange", range) as? String ?? ""
        }
        return text.contains { !$0.isWhitespace } ? text : nil
    }
    private static func ask(_ e: AXUIElement, _ name: String, _ parameter: AnyObject) -> AnyObject? {
        var out: CFTypeRef?
        return AXUIElementCopyParameterizedAttributeValue(e, name as CFString, parameter, &out) == .success ? out : nil
    }

    // MARK: Files selected in Finder

    private static func addFiles(_ root: AXUIElement, to out: inout [String: Any]) {
        guard let focus = LiveElement.child(root, kAXFocusedUIElementAttribute) else { return }
        let files = selectedFiles(quick(focus))
        if files.isEmpty { return }
        out["files"] = Array(files.prefix(maxFiles))
        out["file_count"] = files.count
    }
    /// Finder says where each item is, so this needs no permission to control Finder.
    private static func selectedFiles(_ e: AXUIElement) -> [String] {
        var items = LiveElement.elements(LiveElement.copy(e, kAXSelectedRowsAttribute))
        if items.isEmpty { items = LiveElement.elements(LiveElement.copy(e, kAXSelectedChildrenAttribute)) }
        var seen: Set<String> = []
        return items.compactMap { path($0) }.filter { seen.insert($0).inserted }
    }
    private static func path(_ e: AXUIElement, _ depth: Int = 0) -> String? {
        if let u = LiveElement.copy(e, kAXURLAttribute) as? NSURL, u.isFileURL, let p = u.filePathURL?.path { return p }
        if depth == 4 { return nil }
        for c in LiveElement.elements(LiveElement.copy(e, kAXChildrenAttribute)) { if let p = path(c, depth + 1) { return p } }
        return nil
    }

    // MARK: Under the pointer

    private static func element(at p: CGPoint) -> [String: Any]? {
        var hit: AXUIElement?, pid: pid_t = 0
        guard AXUIElementCopyElementAtPosition(quick(AXUIElementCreateSystemWide()), Float(p.x), Float(p.y), &hit) == .success, let hit,
            AXUIElementGetPid(hit, &pid) == .success, pid != getpid(), let app = Apps.onMain({ NSRunningApplication(processIdentifier: pid).map(Apps.info) }),
            app.bundleID != Apps.ownUI, !isPrivate(app.bundleID), !Guard.hides(pid)
        else { return nil }
        let e = LiveElement(quick(hit)), a = e.attributes() // leaves out the value of a password field
        let label = TreePruner.firstNonEmpty(a.title, a.description, e.externalLabel(), TreePruner.gatherText(e, limit: 4), a.placeholder, a.help)
        let value = a.value.count > maxElement ? near(p, in: hit, a.value) : a.value
        var parts = [label, value].map { TreePruner.clean($0, max: maxElement) }.filter { !$0.isEmpty }
        if parts.count == 2, parts[0] == parts[1] { parts.removeLast() }
        if parts.isEmpty { return nil }
        return ["role": TreePruner.roleName(a), "text": parts.joined(separator: ": "), "app": app.name]
    }
    /// Long text, such as everything in a Terminal window, is cut to what is around the pointer.
    private static func near(_ p: CGPoint, in e: AXUIElement, _ all: String) -> String {
        var p = p, r = CFRange()
        guard let point = AXValueCreate(.cgPoint, &p), let v = ask(e, "AXRangeForPosition", point), CFGetTypeID(v) == AXValueGetTypeID(), AXValueGetValue(v as! AXValue, .cfRange, &r) else {
            return ""
        }
        return around(all, r.location)
    }
    static func around(_ all: String, _ at: Int, _ reach: Int = maxElement / 2) -> String {
        let s = all as NSString
        guard at >= 0, at <= s.length else { return "" }
        let from = max(0, at - reach)
        return s.substring(with: s.rangeOfComposedCharacterSequences(for: NSRange(location: from, length: min(s.length, at + reach) - from)))
    }
}
