import AppKit
import ApplicationServices
import Foundation

/// One recorded action. It names what was used, never where it was on the screen.
/// In a name, `*` stands for any text.
public struct SkillStep: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case click, menu, type, keys, hotkey
        /// Something was typed that must not be stored.
        case password
        /// Something the recorder cannot repeat, such as a drag.
        case other
    }
    public struct App: Codable, Equatable, Sendable {
        public var name: String, bundle: String
        public init(name: String, bundle: String) { self.name = name; self.bundle = bundle }
    }
    public struct Window: Codable, Equatable, Sendable {
        /// AXStandardWindow, AXDialog, AXSheet and so on.
        public var kind: String, title: String
        /// What a small dialog says. Another text means another question.
        public var says: String?
        /// The name of the document in the window. Only used while the skill is made.
        public var document: String?
        public init(kind: String, title: String, says: String? = nil, document: String? = nil) { self.kind = kind; self.title = title; self.says = says; self.document = document }
    }
    public var kind: Kind, app: App, window: Window?
    public var role: String?, label: String?, identifier: String?
    /// Names of what surrounds the element, nearest first.
    public var inside: [String]?
    /// Which one it was among `of` elements with the same role and label.
    public var nth: Int?, of: Int?
    /// Menu titles from the top down. Without a role they start at the menu bar, else at that element's own menu.
    public var path: [String]?
    public var rightClick: Bool?, double: Bool?
    /// What a checkbox or switch was set to.
    public var state: String?
    public var text: String?, replace: Bool?, keys: String?
    /// The app looked different afterwards, so a replay can check that it does again.
    public var changes: Bool?
    /// Seconds since the step before.
    public var after: Double?
    public init(_ kind: Kind, app: App, window: Window? = nil) { self.kind = kind; self.app = app; self.window = window }

    public init?(json: Any?) {
        guard let json, JSONSerialization.isValidJSONObject(json), let d = try? JSONSerialization.data(withJSONObject: json), let s = try? JSONDecoder().decode(Self.self, from: d) else { return nil }
        self = s
    }
    public var json: [String: Any] { (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(self))) as? [String: Any] ?? [:] }

    /// An exact match, or one where `*` stands for any text.
    public static func matches(_ pattern: String, _ text: String) -> Bool {
        if pattern == text { return true }
        guard pattern.contains("*") else { return false }
        let r = pattern.components(separatedBy: "*").map(NSRegularExpression.escapedPattern).joined(separator: ".*")
        return text.range(of: "^(?s:\(r))$", options: .regularExpression) != nil
    }
}

/// Finds recorded elements again and uses them.
extension Accessibility {
    /// Why a step cannot run as recorded.
    struct Mismatch: Error { let reason: String }
    struct Front { let element: AXUIElement, window: SkillStep.Window, tree: PrunedTree }

    /// The language apps show their interface in.
    static var language: String { Locale.preferredLanguages.first ?? "en" }

    /// The window that takes input now: the focused one, or the sheet on it.
    func front(_ pid: pid_t) -> Front? {
        let root = AXUIElementCreateApplication(pid)
        AXUIElementSetAttributeValue(root, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        guard
            var w = LiveElement.child(root, kAXFocusedWindowAttribute) ?? LiveElement.child(root, kAXMainWindowAttribute)
                ?? LiveElement.elements(LiveElement.copy(root, kAXWindowsAttribute)).first
        else { return nil }
        while let sheet = LiveElement.elements(LiveElement.copy(w, kAXChildrenAttribute)).first(where: { LiveElement.role($0) == kAXSheetRole }) { w = sheet }
        var next = 0
        let tree = TreePruner().prune(roots: [LiveElement(w)]) { _ in
            next += 1; return next
        }
        let kind = LiveElement.role(w) == kAXSheetRole ? kAXSheetRole : LiveElement.string(w, kAXSubroleAttribute) ?? ""
        var info = SkillStep.Window(kind: kind, title: TreePruner.clean(LiveElement.string(w, kAXTitleAttribute) ?? ""))
        if let doc = LiveElement.string(w, kAXDocumentAttribute) {
            let url = URL(string: doc) ?? URL(fileURLWithPath: doc)
            info.document = url.lastPathComponent
        }
        // A question has a few buttons, no fields and no lists. The texts of larger windows are contents, not a question.
        if kind != kAXStandardWindowSubrole, tree.entries.count <= 8, !tree.entries.contains(where: { $0.role == "Row" || $0.role.hasSuffix("Field") }) {
            info.says = tree.lines.map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.hasPrefix("Text \"") }.map { String($0.dropFirst(6).dropLast()) }.joined(separator: " ")
        }
        return Front(element: w, window: info, tree: tree)
    }

    /// Changes whenever something in the app visibly does. The focus alone does not count.
    func fingerprint(_ pid: pid_t, _ front: Front?) -> Int {
        var h = Hasher()
        for w in LiveElement.elements(LiveElement.copy(AXUIElementCreateApplication(pid), kAXWindowsAttribute)) { h.combine(LiveElement.string(w, kAXTitleAttribute)) }
        h.combine(front?.window.kind)
        for l in front?.tree.lines ?? [] { h.combine(l.replacingOccurrences(of: " (focused)", with: "")) }
        h.combine(NSPasteboard.general.changeCount)
        return h.finalize()
    }

    static func identifier(_ e: AXUIElement) -> String? {
        // AppKit makes up names such as _NS:12, which differ between builds.
        LiveElement.string(e, kAXIdentifierAttribute).flatMap { $0.isEmpty || $0.hasPrefix("_NS:") ? nil : $0 }
    }
    /// A row is known by its first text. The others are often sizes and dates.
    static func name(_ role: String, _ label: String) -> String { role == "Row" ? label.components(separatedBy: " · ")[0] : TreePruner.clean(label) }
    static func surroundings(_ e: AXUIElement) -> [String] {
        var out: [String] = [], at = LiveElement.child(e, kAXParentAttribute)
        for _ in 0..<12 {
            guard let p = at, out.count < 3 else { break }
            let live = LiveElement(p), a = live.attributes()
            if ["AXWindow", "AXSheet", "AXApplication", ""].contains(a.role) { break }
            let role = TreePruner.roleName(a), label = role == "Row" ? TreePruner.label(live, a) : TreePruner.firstNonEmpty(a.title, a.description)
            if !label.isEmpty { out.append("\(role) \(name(role, label))") }
            at = LiveElement.child(p, kAXParentAttribute)
        }
        return out
    }

    func find(_ s: SkillStep, app: AppInfo, language: String) throws -> ElementRegistry.Record {
        try requireTrust()
        let front = front(app.pid)
        if let want = s.window {
            guard let now = front?.window else { throw Mismatch(reason: "\(app.name) has no open window") }
            let shown = TreePruner.quote(now.says.flatMap { $0.isEmpty ? nil : $0 } ?? now.title)
            if want.kind != now.kind { throw Mismatch(reason: "a different kind of window is in front: \(shown)") }
            if !SkillStep.matches(want.title, now.title), language == Self.language { throw Mismatch(reason: "the window \(shown) is in front, not \(TreePruner.quote(want.title))") }
            if let says = want.says, language == Self.language, !SkillStep.matches(says, now.says ?? "") { throw Mismatch(reason: "the dialog now says \(shown)") }
        }
        guard let role = s.role else {
            guard let path = s.path else { // keys go to the app as a whole
                return .init(element: front?.element ?? AXUIElementCreateApplication(app.pid), app: app, role: "Window", label: front?.window.title ?? "")
            }
            guard let bar = LiveElement.child(AXUIElementCreateApplication(app.pid), kAXMenuBarAttribute) else { throw Mismatch(reason: "\(app.name) has no menu bar") }
            return try record(try item(path, in: bar, s, language), "MenuItem", app)
        }
        let label = s.label ?? "", all = (front?.tree.entries ?? []).filter { $0.role == role }.compactMap { e in (e.source as? LiveElement).map { (e, $0.element) } }
        let named = all.filter { SkillStep.matches(label, Self.name($0.0.role, $0.0.label)) }
        var hits = named
        if hits.count != 1, let id = s.identifier {
            // In another language the label cannot match, so there the app's own name for the element decides.
            let same = (hits.isEmpty && language != Self.language ? all : hits).filter { Self.identifier($0.1) == id }
            if !same.isEmpty { hits = same }
        }
        if hits.count > 1, let inside = s.inside {
            hits = hits.filter { h in
                let now = Self.surroundings(h.1); return inside.allSatisfy { i in now.contains { SkillStep.matches(i, $0) } }
            }
        }
        if hits.count > 1, let n = s.nth, s.of == named.count, n < named.count { hits = [named[n]] }
        guard let hit = hits.first else { throw Mismatch(reason: "there is no \(role) \(TreePruner.quote(label))") }
        guard hits.count == 1 else { throw Mismatch(reason: "there are \(hits.count) elements like \(role) \(TreePruner.quote(label))") }
        return try record(hit.1, role, app, label: hit.0.label)
    }
    private func record(_ e: AXUIElement, _ role: String, _ app: AppInfo, label: String? = nil) throws -> ElementRegistry.Record {
        let label = label ?? TreePruner.clean(LiveElement.string(e, kAXTitleAttribute) ?? "")
        if LiveElement.copy(e, kAXEnabledAttribute) as? Bool == false { throw Mismatch(reason: "\(role) \(TreePruner.quote(label)) is disabled") }
        return .init(element: e, app: app, role: role, label: label)
    }

    /// Items of a menu bar, a menu, or a menu item with a submenu.
    static func items(_ e: AXUIElement) -> [AXUIElement] {
        LiveElement.elements(LiveElement.copy(e, kAXChildrenAttribute)).flatMap { LiveElement.role($0) == kAXMenuRole ? items($0) : [$0] }
    }
    private func item(_ path: [String], in root: AXUIElement, _ s: SkillStep, _ language: String) throws -> AXUIElement {
        var at = root
        for title in path {
            let hits = Self.items(at).filter { SkillStep.matches(title, TreePruner.clean(LiveElement.string($0, kAXTitleAttribute) ?? "")) }
            guard hits.count == 1 else {
                if language != Self.language, let id = s.identifier, case let same = Self.leaves(root).filter({ Self.identifier($0) == id }), same.count == 1 { return same[0] }
                throw Mismatch(reason: "the menu has \(hits.isEmpty ? "no" : "more than one") item \(TreePruner.quote(title))")
            }
            at = hits[0]
        }
        return at
    }
    private static func leaves(_ e: AXUIElement) -> [AXUIElement] {
        items(e).flatMap { i in
            let l = leaves(i); return l.isEmpty ? [i] : l
        }
    }

    /// Does the step once. Throws only when nothing was pressed or typed.
    func perform(_ s: SkillStep, on r: ElementRegistry.Record, language: String) throws -> String {
        let box = highlight
        highlight = nil // it waits a moment each time, and a replay should not
        defer { highlight = box }
        // An app that opens a dialog answers late, and the press has been delivered by then.
        AXUIElementSetMessagingTimeout(r.element, 0.3)
        defer { AXUIElementSetMessagingTimeout(r.element, 0) }
        switch s.kind {
        case .click:
            if let want = s.state, LiveElement(r.element).attributes().value == want { return "\(r.label) was already \(want)." }
            if TreePruner.textInputs.contains(LiveElement.role(r.element)) {
                AXUIElementSetAttributeValue(r.element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                if LiveElement.copy(r.element, kAXFocusedAttribute) as? Bool == true { return "Put the cursor in \(r.label)." }
            }
            if s.double == true {
                if LiveElement(r.element).actions().contains("AXOpen"), AXUIElementPerformAction(r.element, "AXOpen" as CFString) == .success { return "Opened \(r.label)." }
                try mouse(r, count: 2)
                return "Double-clicked \(r.label)."
            }
            return try click(r)
        case .menu:
            guard let path = s.path else { throw ToolError("The step has no menu path.") }
            guard s.role != nil else { return try click(r) }
            if s.rightClick == true {
                if !LiveElement(r.element).actions().contains(kAXShowMenuAction) { try mouse(r, right: true) } else { AXUIElementPerformAction(r.element, kAXShowMenuAction as CFString) }
            } else {
                _ = try click(r)
            }
            // The menu belongs to the element, its window or the app, depending on the app.
            let places = [r.element, LiveElement.child(r.element, kAXWindowAttribute), AXUIElementCreateApplication(r.app.pid)].compactMap { $0 }
            func open() -> AXUIElement? { places.lazy.flatMap { LiveElement.elements(LiveElement.copy($0, kAXChildrenAttribute)) }.first { LiveElement.role($0) == kAXMenuRole } }
            func wait(_ done: () -> Bool) { for _ in 0..<60 where !done() { usleep(25_000) } }
            wait { open() != nil }
            guard let menu = open() else { throw ToolError("\(r.label) did not open a menu.") }
            do {
                let i = try item(path, in: menu, s, language)
                AXUIElementSetMessagingTimeout(i, 0.3)
                let done = AXUIElementPerformAction(i, kAXPressAction as CFString)
                guard done == .success || done == .cannotComplete else { throw ToolError("\(TreePruner.quote(path.last ?? "")) could not be chosen.") }
            } catch {
                AXUIElementPerformAction(menu, kAXCancelAction as CFString)
                throw (error as? Mismatch).map { ToolError($0.reason) } ?? error
            }
            wait { open() == nil } // the choice only counts once the menu has closed
            return "Chose \(TreePruner.quote(path.last ?? ""))."
        case .type:
            if s.replace != true, let length = LiveElement.string(r.element, kAXValueAttribute)?.utf16.count {
                var end = CFRange(location: length, length: 0)
                AXUIElementSetAttributeValue(r.element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                AXUIElementSetAttributeValue(r.element, kAXSelectedTextRangeAttribute as CFString, AXValueCreate(.cfRange, &end)!)
            }
            return try type(r, text: s.text ?? "", replace: s.replace == true)
        case .keys: return try pressKeys(s.text ?? "")
        case .hotkey:
            try Input.hotkey(s.keys ?? "")
            return "Pressed \(s.keys ?? "")."
        case .password, .other: throw ToolError("This step cannot be replayed.")
        }
    }
    private func mouse(_ r: ElementRegistry.Record, count: Int = 1, right: Bool = false) throws {
        AXUIElementPerformAction(r.element, "AXScrollToVisible" as CFString)
        guard let f = LiveElement.frame(r.element), f.width >= 1, f.height >= 1 else { throw ToolError("\(r.label) has no position on screen.") }
        try mouseClick(r, at: CGPoint(x: f.midX, y: f.midY), count: count, right: right)
    }
}
