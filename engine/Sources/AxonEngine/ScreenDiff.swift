import Foundation

/// Compares two screens in the daemon's text format, one element per line: `  #14 Button "Save"`.
struct ScreenDiff {
    struct Line { var key: String, text: String, isElement: Bool }
    let added: [(line: Line, after: String?)], removed: [Line], changed: [Line]
    /// The elements that stayed changed places. A list of changes cannot show that.
    let reordered: Bool

    var isEmpty: Bool { added.isEmpty && removed.isEmpty && changed.isEmpty && !reordered }
    var keys: Set<String> { Set(added.map(\.line.key) + removed.map(\.key) + changed.map(\.key)) }

    init(from old: String, to new: String) {
        let old = Self.parse(old), new = Self.parse(new)
        let before = Dictionary(uniqueKeysWithValues: old.map { ($0.key, $0) }), after = Set(new.map(\.key))
        var added: [(line: Line, after: String?)] = [], changed: [Line] = [], previous: Line?, inRun = false
        for l in new {
            if let o = before[l.key] {
                if o.text != l.text { changed.append(l) }
                inRun = false
            } else {
                // One position for a run of new lines is enough.
                added.append((l, inRun ? nil : previous.map { $0.isElement ? $0.key : $0.text }))
                inRun = true
            }
            previous = l
        }
        self.added = added; self.changed = changed
        removed = old.filter { !after.contains($0.key) }
        reordered = old.map(\.key).filter(after.contains) != new.map(\.key).filter { before[$0] != nil }
    }

    /// Elements are known by id. Other lines are known by their text, or by their label when they also show a value.
    static func parse(_ screen: String) -> [Line] {
        var seen: [String: Int] = [:]
        return screen.components(separatedBy: "\n").filter { !$0.trimmed.isEmpty }.compactMap { raw in
            let text = raw.trimmed
            if text.hasPrefix("#"), let id = text.split(separator: " ").first.map(String.init) {
                seen[id, default: 0] += 1
                return seen[id] == 1 ? Line(key: id, text: text, isElement: true) : nil
            }
            // A window with a new title is still the same window.
            let heading = ["Window", "Other windows"].first { text.hasPrefix("\($0) \"") || text.hasPrefix("\($0):") }
            let name = heading ?? text.range(of: " value=\"").map { String(text[..<$0.lowerBound]) } ?? text
            seen[name, default: 0] += 1
            return Line(key: "\(name)|\(seen[name]!)", text: text, isElement: false)
        }
    }

    /// What the model reads: "+" is new, "-" is gone, "~" is the new state of something that was there before.
    var text: String {
        var out = changed.map { "~ \($0.text)" }
        out += added.map { "+ \($0.line.text)" + ($0.after.map { " (after \($0))" } ?? "") }
        let gone = removed.filter(\.isElement)
        // The ids are enough when a whole part of the window went away.
        if gone.count > 4 { out.append("- " + gone.map(\.key).joined(separator: " ")) } else { out += gone.map { "- \($0.text)" } }
        out += removed.filter { !$0.isElement }.map { "- \($0.text)" }
        return out.joined(separator: "\n")
    }
}

/// One reading of the screen.
struct Screen {
    var text: String, app: AppRef?, elements: [Int: Element] = [:]
    /// Tells windows of an app apart. A title can change while the window stays.
    var window: Int?
    /// Covers text that is too long to show in full.
    var digest: Int?, empty = false

    init(_ out: ToolOutput) {
        text = out.text
        let s = out.structured
        app = AppRef(s?["app"] as? JSON)
        window = s?["window"] as? Int; digest = s?["digest"] as? Int; empty = s?["empty"] as? Bool ?? false
        for e in s?["elements"] as? [JSON] ?? [] { elements[elementID(e["id"])] = Element(role: e["role"] as? String ?? "", label: e["label"] as? String ?? "") }
        for e in Programmer.controls(out) { elements[elementID(e["id"])]?.row = e["row"] as? String ?? "" }
    }
    func samePlace(as o: Screen) -> Bool { app == o.app && window == o.window }

    /// Whether this screen shows an effect. Lines in `restless` change on their own, such as a clock, so they prove nothing.
    func differs(from before: Screen, ignoring restless: Set<String> = []) -> Bool {
        if !samePlace(as: before) { return true }
        let d = ScreenDiff(from: before.text, to: text)
        if !d.keys.subtracting(restless).isEmpty || d.reordered { return true }
        return restless.isEmpty && digest != before.digest
    }
    /// Whether this screen proves that something happened. Focus, selection and the menu bar also change for other reasons,
    /// such as an app that is still coming to the front, so they prove nothing.
    func proves(since before: Screen, ignoring restless: Set<String> = []) -> Bool {
        guard samePlace(as: before) else { return app != before.app || window != nil && before.window != nil }
        let d = ScreenDiff(from: before.lasting, to: lasting)
        return !d.keys.subtracting(restless).isEmpty
    }
    private var lasting: String { (text.components(separatedBy: "\nMenuBar:").first ?? text).replacing(#" \((focused|selected)\)"#, with: "") }
}

/// Decides what the model gets to see of each screen: all of it once, then only the changes.
struct ScreenFeed {
    private var last: Screen?, size = 0, spent = 0
    /// What the model knows, for telling changes of its own making from others.
    var known: Screen? { last }

    /// Returns the changes, or nil when the model needs the full screen.
    mutating func changes(to s: Screen, full: Bool = false) -> String? {
        defer { last = s }
        if !full, let last, !last.empty, !s.empty, last.samePlace(as: s) {
            let d = ScreenDiff(from: last.text, to: s.text)
            let text = d.isEmpty ? (last.digest == s.digest ? "none" : "only in text that is not shown in full, or in its line breaks") : d.text
            // Diffs pile up behind the full screen, so a new one is cheaper once they are as long as it was.
            if !d.reordered, spent + text.count < size { spent += text.count; return text }
        }
        size = s.text.count; spent = 0
        return nil
    }
    mutating func forget() { self = ScreenFeed() }
}
