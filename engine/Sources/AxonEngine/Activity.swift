import Foundation

/// One thing Axon does during a task, in words for the person who watches.
public struct Activity: Equatable, Sendable {
    public let text: String
    /// The model's full reasoning before this step, when it gives any.
    public var thought = ""

    static let thinking = "Thinking…"

    /// Says what a tool call does, such as "Pressing 7 in Calculator".
    static func describe(_ tool: String, _ args: JSON, element: Element?, app: AppRef?, hasSecureField: Bool = false) -> String {
        func arg(_ k: String) -> String { short("\(args[k] ?? "")") }
        let place = app.map { " in \($0.name)" } ?? ""
        switch tool {
        case "open_app":
            let name = arg("name")
            return "Opening \(name.isEmpty ? arg("url") : name)"
        case "click":
            guard let e = element else { return "Pressing something\(place)" }
            return "Pressing \(e.label.isEmpty ? "a \(words(e.role))" : short(e.label))\(place)"
        case "type":
            if element?.role == "SecureTextField" { return "Typing a password\(place)" }
            let sensitiveApp = app.map { $0.bundleID.has(Gates.sensitiveBundles) || $0.name.has(Gates.sensitiveNames) } ?? false
            let unknownTarget = args["id"] != nil && !(args["id"] is NSNull) && element == nil
            if sensitiveApp || unknownTarget || (element == nil && hasSecureField) { return "Typing\(place)" }
            let field = element.map { $0.label.isEmpty ? "" : " into \(short($0.label))" } ?? ""
            return "Typing \(arg("text"))\(field)\(place)"
        case "hotkey": return "Pressing \(keys(arg("keys")))\(place)"
        case "get_ui_tree": return "Reading \((args["app_name"] as? String).map { short($0) } ?? app?.name ?? "the screen")"
        case "screenshot": return "Looking at \((args["app_name"] as? String).map { short($0) } ?? app?.name ?? "the screen")"
        case "run_shell": return "Running \(arg("cmd"))"
        case "set_target": return "Switching to \(arg("mode").replacingOccurrences(of: "_", with: " "))"
        case "sandbox_reset": return "Starting a clean sandbox"
        case "sandbox_peek": return args["visible"] as? Bool == true ? "Showing the sandbox" : "Hiding the sandbox"
        case "sandbox_list_shared_files": return "Looking at the shared files"
        default: return "Using \(words(tool))"
        }
    }
    /// "PopUpButton" and "some_tool" as plain words.
    private static func words(_ s: String) -> String { s.replacing("([a-z])([A-Z])", with: "$1 $2").replacingOccurrences(of: "_", with: " ").lowercased() }
    private static func short(_ s: String) -> String {
        let one = s.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return one.count > 40 ? one.prefix(39) + "…" : one
    }
    private static func keys(_ s: String) -> String {
        let signs = ["cmd": "⌘", "command": "⌘", "shift": "⇧", "opt": "⌥", "option": "⌥", "alt": "⌥", "ctrl": "⌃", "control": "⌃"]
        return s.split(separator: "+").map { p in signs[p.lowercased()] ?? (p.count == 1 ? p.uppercased() : p.prefix(1).uppercased() + p.dropFirst()) }.joined()
    }

    /// The last finished sentence of the reasoning, without the filler small models start with.
    static func gist(_ thought: String) -> String {
        // A full stop inside 12.5 does not end a sentence.
        let ended = thought.replacing(#"([.!?])\s+"#, with: "$1\n").components(separatedBy: "\n")
        let whole = ended.dropLast().map { $0.replacing(#"^[\s\-*#\d.]*(?=\D)"#, with: "").trimmed }.last { $0.count > 3 } ?? ""
        let bare = whole.replacing(#"(?i)^((okay|ok|so|wait|alright|hmm|now|first|well|then|but|and)\b[,.]?\s*)+"#, with: "").replacing(#"[.:]$"#, with: "")
        return bare.prefix(1).uppercased() + bare.dropFirst().prefix(120)
    }
}
