import CoreGraphics
import Foundation

/// The attributes of one accessibility element that the pruner needs.
public struct UIAttributes {
    public var role = ""
    public var subrole = ""
    public var title = ""
    public var description = ""
    public var value = ""
    public var placeholder = ""
    public var help = ""
    public var enabled = true
    public var focused = false
    public var selected = false
    public var frame: CGRect?
    public init(role: String = "") { self.role = role }
}

/// A lazily read element. `LiveElement` reads AXUIElement; tests use fixtures.
public protocol UIElementSource: AnyObject {
    func attributes() -> UIAttributes
    func children() -> [UIElementSource]
    func actions() -> [String]
    /// Text of the separate element that labels this one, if any.
    func externalLabel() -> String
    /// How many rows of a table come before and after its children, because they are scrolled out of view.
    func hiddenRows() -> (above: Int, below: Int)
}
extension UIElementSource { public func hiddenRows() -> (above: Int, below: Int) { (0, 0) } }

public struct TreeEntry {
    public let id: Int
    public let role: String
    public let label: String
    public let value: String
    public let enabled: Bool
    public let frame: CGRect?
    public let source: UIElementSource
}

public struct PrunedTree {
    public var lines: [String] = []
    public var entries: [TreeEntry] = []
    /// The web page in the window, if there is one.
    public var page: UIElementSource?
    /// The visible texts as they are, without marks around them.
    public var texts: [String] = []
    public var visited = 0
    public var truncated = false
    /// Changes with anything these elements say, also with text that `lines` cuts off. Valid within one process.
    public var digest = 0
    var ids: Set<Int> = []
    /// What the part of the window that is being read has out of view.
    var above = Hidden(), below = Hidden()
    struct Hidden { var rows = 0, other = false }
}

public struct TreePruner {
    /// Longer texts are cut.
    var longest = 120
    /// Leaves out what is scrolled out of view.
    var clips = true
    /// A table with at most so many rows is read as a whole, also what is scrolled out of view: a click scrolls to it.
    /// A small model that has to scroll loses track of what it has done.
    static let shortTable = 60
    public var maxEntries = 300
    public var maxVisited = 4000
    public var maxDepth = 60
    public init() {}

    static let interactive: Set<String> = [
        "AXButton", "AXTextField", "AXTextArea", "AXCheckBox", "AXRadioButton", "AXPopUpButton",
        "AXMenuButton", "AXComboBox", "AXSlider", "AXLink", "AXMenuItem", "AXMenuBarItem",
        "AXDisclosureTriangle", "AXIncrementor", "AXColorWell", "AXDateField", "AXTimeField",
        "AXSwitch", "AXDockItem",
    ]
    static let textInputs: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXDateField", "AXTimeField"]
    static let containers: Set<String> = [
        "AXWindow", "AXSheet", "AXDrawer", "AXToolbar", "AXTabGroup", "AXOutline", "AXTable", "AXList",
        "AXWebArea", "AXMenu", "AXMenuBar", "AXPopover", "AXRadioGroup", "AXBrowser",
    ]
    /// Roles whose usefulness depends on whether they expose an action.
    static let maybePressable: Set<String> = ["AXImage", "AXCell", "AXGroup", "AXStaticText", "AXUnknown", "AXHeading"]

    /// `assignID` returns a stable id for an element, so an id never moves to another element.
    public func prune(roots: [UIElementSource], assignID: (UIElementSource) -> Int) -> PrunedTree {
        var out = PrunedTree()
        for root in roots { walk(root, depth: 0, indent: 0, clip: nil, inRow: false, out: &out, assignID: assignID) }
        return out
    }

    private func walk(
        _ node: UIElementSource, depth: Int, indent: Int, clip: CGRect?, inRow: Bool, table: Int? = nil,
        out: inout PrunedTree, assignID: (UIElementSource) -> Int
    ) {
        guard depth < maxDepth, out.visited < maxVisited, out.entries.count < maxEntries else {
            out.truncated = true
            return
        }
        out.visited += 1
        let a = node.attributes()
        var h = Hasher()
        h.combine(out.digest)
        for s in [a.role, a.title, a.description, a.value] { h.combine(s) }
        h.combine(a.enabled); h.combine(a.selected); h.combine(a.focused)
        out.digest = h.finalize()
        if a.role.isEmpty || a.role == "AXScrollBar" || a.role == "AXGrowArea" || a.role == "AXRuler" { return }

        if a.role == "AXWebArea", out.page == nil { out.page = node }

        // Elements scrolled out of view or collapsed cannot be acted on. A zero-size
        // group can still hold visible children, so only its own line is dropped.
        var visible = true, clip = clip
        if let f = a.frame {
            if f.width < 1 || f.height < 1 {
                visible = false
            } else if clips, let c = clip, !c.intersects(f) {
                if a.role == "AXRow", let n = table, n <= Self.shortTable {
                    clip = nil
                } else {
                    if f.minX < c.maxX, f.maxX > c.minX, c.height > 1 {
                        let row = a.role == "AXRow"
                        if f.minY >= c.maxY { out.below.rows += row ? 1 : 0; out.below.other = out.below.other || !row }
                        if f.maxY <= c.minY { out.above.rows += row ? 1 : 0 }
                    }
                    return
                }
            }
        }

        var childIndent = indent
        var childClip = clip
        if ["AXWindow", "AXSheet", "AXScrollArea", "AXWebArea"].contains(a.role), let f = a.frame, visible {
            childClip = clip.map { $0.intersection(f) } ?? f
        }
        // Only what scrolls says so: a window as a whole does not.
        let scrolls = clips && visible && (a.role == "AXScrollArea" || a.role == "AXWebArea"), before = (out.above, out.below)
        if scrolls { out.above = .init(); out.below = .init() }
        let pad = String(repeating: "  ", count: indent)
        let isRow = a.role == "AXRow"
        var consumeText = inRow
        var descend = true

        if isRow {
            let label = Self.label(node, a)
            if visible {
                emit(node, a, label: label, pad: pad, out: &out, assignID: assignID); childIndent += 1
                if !label.isEmpty { out.texts.append(label) }
            }
            consumeText = true
        } else if Self.interactive.contains(a.role) {
            let label = Self.label(node, a)
            // Separators are menu items without any text.
            if visible && !(a.role == "AXMenuItem" && label.isEmpty) {
                emit(node, a, label: label, pad: pad, out: &out, assignID: assignID)
            }
            childIndent += 1
            switch a.role {
            case "AXMenuBarItem", "AXMenuItem": descend = a.selected // only follow an open menu
            case "AXPopUpButton", "AXMenuButton", "AXComboBox": descend = true
            case "AXLink": consumeText = true
            default: descend = false
            }
        } else if Self.containers.contains(a.role) {
            let label = Self.firstNonEmpty(a.title, a.description)
            if visible {
                out.lines.append(pad + Self.short(a.role) + (label.isEmpty ? ":" : " \(Self.quote(label, max: longest)):"))
                childIndent += 1
            }
        } else if visible && Self.maybePressable.contains(a.role) {
            let text = Self.firstNonEmpty(a.title, a.description, a.role == "AXStaticText" ? a.value : "")
            let mayPress = a.role != "AXGroup" || !text.isEmpty
            if mayPress && !inRow && node.actions().contains("AXPress") {
                emit(node, a, label: Self.label(node, a), pad: pad, out: &out, assignID: assignID)
                consumeText = true
                childIndent += 1
            } else if !text.isEmpty && !consumeText && a.role != "AXGroup" {
                // Displays such as Calculator's carry a fixed label and keep the reading in the value.
                let reading = a.role == "AXStaticText" && !a.value.isEmpty && a.value != text ? " value=\(Self.quote(a.value, max: longest))" : ""
                out.lines.append("\(pad)\(Self.short(a.role)) \(Self.quote(text, max: longest))\(reading)")
                if out.texts.last != text { out.texts.append(String(text.prefix(longest))) } // a heading contains its text once more
            }
        }

        guard descend else { return }
        let children = node.children(), hidden = node.hiddenRows(), rows = a.role == "AXTable" || a.role == "AXOutline" ? children.count + hidden.above + hidden.below : nil
        for child in children {
            walk(
                child, depth: depth + 1, indent: childIndent, clip: childClip, inRow: consumeText, table: rows ?? table,
                out: &out, assignID: assignID)
        }
        if clips { out.above.rows += hidden.above; out.below.rows += hidden.below }
        if scrolls {
            // Without this a list that goes on looks complete, and a model works only on the part it sees.
            let pad = String(repeating: "  ", count: childIndent), a = out.above.rows, b = out.below.rows
            if a > 0 { out.lines.append("\(pad)(Rows above, out of view: \(a))") }
            // Going up is not suggested, because a model then goes up and down without end.
            if b > 0 || out.below.other { out.lines.append("\(pad)(\(b > 0 ? "Rows below, out of view: \(b)" : "More is below, out of view"). The key pagedown shows more.)") }
            (out.above, out.below) = before
        }
    }

    /// The name an element goes by, in the tree and in recorded skills.
    static func label(_ node: UIElementSource, _ a: UIAttributes) -> String {
        if a.role == "AXRow" { return firstNonEmpty(a.title, a.description, gatherText(node, limit: 4)) }
        guard interactive.contains(a.role) else {
            return firstNonEmpty(a.title, a.description, a.role == "AXStaticText" ? a.value : "", gatherText(node, limit: 3))
        }
        let own = firstNonEmpty(a.title, a.description, node.externalLabel())
        if !own.isEmpty { return own }
        return firstNonEmpty(textInputs.contains(a.role) ? "" : gatherText(node, limit: 3), a.placeholder, a.help)
    }

    private func emit(
        _ node: UIElementSource, _ a: UIAttributes, label: String, pad: String,
        out: inout PrunedTree, assignID: (UIElementSource) -> Int
    ) {
        let id = assignID(node)
        guard out.ids.insert(id).inserted else { return }
        var line = "\(pad)#\(id) \(Self.roleName(a))"
        if !label.isEmpty { line += " \(Self.quote(label, max: longest))" }
        if a.subrole == "AXCloseButton" { line += " (closes the window)" }
        if a.subrole == "AXSecureTextField" {
            line += " (secure)"
        } else if !a.value.isEmpty && a.value != label && !["AXButton", "AXRow", "AXLink"].contains(a.role) {
            line += " value=\(Self.quote(a.value, max: longest))"
        }
        if !a.enabled { line += " (disabled)" }
        if a.focused { line += " (focused)" }
        if a.selected { line += " (selected)" }
        out.lines.append(line)
        out.entries.append(TreeEntry(id: id, role: Self.roleName(a), label: Self.clean(label), value: a.subrole == "AXSecureTextField" ? "" : a.value, enabled: a.enabled, frame: a.frame, source: node))
    }

    static func gatherText(_ node: UIElementSource, limit: Int) -> String {
        var parts: [String] = []
        var budget = 25
        func visit(_ n: UIElementSource, _ depth: Int) {
            guard depth < 6, parts.count < limit, budget > 0 else { return }
            for c in n.children() {
                guard budget > 0, parts.count < limit else { return }
                budget -= 1
                let a = c.attributes()
                if ["AXStaticText", "AXTextField", "AXImage", "AXHeading"].contains(a.role) {
                    let t = firstNonEmpty(a.title, a.role == "AXImage" ? "" : a.value, a.description)
                    if !t.isEmpty { parts.append(clean(t)) }
                }
                visit(c, depth + 1)
            }
        }
        visit(node, 0)
        return parts.joined(separator: " · ")
    }

    static func roleName(_ a: UIAttributes) -> String {
        switch a.subrole {
        case "AXSearchField": return "SearchField"
        case "AXSecureTextField": return "SecureTextField"
        case "AXTabButton": return "Tab"
        case "AXSwitch", "AXToggle": return "Switch"
        case "AXCloseButton": return "CloseButton"
        case "AXMinimizeButton": return "MinimizeButton"
        case "AXFullScreenButton", "AXZoomButton": return "ZoomButton"
        default: return short(a.role)
        }
    }

    static func short(_ role: String) -> String {
        if role == "AXStaticText" { return "Text" }
        return role.hasPrefix("AX") ? String(role.dropFirst(2)) : role
    }

    static func firstNonEmpty(_ options: String...) -> String {
        options.first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? ""
    }

    /// One line, bounded length, so on-screen text cannot forge extra tree lines.
    static func clean(_ s: String, max: Int = 120) -> String {
        let one = String(s.prefix(max * 4)).components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
        return one.count > max ? String(one.prefix(max)) + "…" : one
    }

    static func quote(_ s: String, max: Int = 120) -> String { "\"" + clean(s, max: max).replacingOccurrences(of: "\"", with: "'") + "\"" }
}
