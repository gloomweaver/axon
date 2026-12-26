import Foundation

public struct AppRef: Equatable {
    public var name: String, bundleID: String
    public init(name: String, bundleID: String) { self.name = name; self.bundleID = bundleID }
}
public struct Element: Equatable {
    public var role: String, label: String
    /// What the row of the table says that it is in, so that the person can tell one "Delete" from another.
    public var row: String
    /// Its text, or that of its row, tries to steer Axon.
    public var planted = false
    public init(role: String, label: String, row: String = "") { self.role = role; self.label = label; self.row = row }
}
public struct Action {
    public var mode: Mode, tool: String, args: JSON
    /// The app the action lands in and the element it touches, when known.
    public var app: AppRef?, element: Element?
    /// What the window shows had a say in this action, so it needs a yes in a VM too when it sends, pays or deletes.
    public var swayed = false
    public init(mode: Mode, tool: String, args: JSON = [:], app: AppRef? = nil, element: Element? = nil) {
        self.mode = mode; self.tool = tool; self.args = args; self.app = app; self.element = element
    }
}

/// Decides which actions need the person's yes.
public enum Gates {
    static let sensitiveBundles =
        #"(?i)^com\.apple\.(terminal|keychainaccess|passwords|systempreferences|securityagent|scripteditor2)$|^com\.googlecode\.iterm2$|^com\.mitchellh\.ghostty$|^dev\.warp\.|^net\.kovidgoyal\.kitty$|^(io|org)\.alacritty|^com\.github\.wez\.wezterm$|1password|bitwarden|dashlane|lastpass|keepass|enpass|protonpass|nordpass"#
    static let sensitiveNames = #"(?i)\b(terminal|iterm|ghostty|warp|kitty|1password|bitwarden|passwords|keychain|wallet|bank(ing)?|revolut|paypal|wise|coinbase|binance|metamask|ledger)\b"#
    static let messaging = #"(?i)^com\.apple\.(mail|mobilesms)$|slack|telegram|whatsapp|discord|signal|outlook|teams|spark|messenger|viber|zoom"#
    /// Labels that send, publish, pay for, or destroy something.
    static let riskyLabel =
        #"(?i)\b(send|reply|post|publish|submit|share|tweet|pay|buy|purchase|order|checkout|check out|transfer|withdraw|confirm|approve|authori[sz]e|delete|erase|remove|empty|install|sign|unsubscribe)\b"#

    static func isSensitive(_ app: AppRef) -> Bool { app.bundleID.has(sensitiveBundles) || app.name.has(sensitiveNames) }

    /// Returns what to ask, or nil when the action may simply run.
    public static func question(_ a: Action) -> String? {
        if a.tool == "set_target" {
            // Text seen inside a sandbox must not be able to talk the agent out of it.
            let to = (a.args["mode"] as? String).flatMap(Mode.init)
            return a.mode.isVM && to?.isVM != true ? "Leave the sandbox and act on this Mac" : nil
        }
        if a.mode.isVM, !a.swayed { return nil }
        switch a.tool {
        case "get_ui_tree", "screenshot", "frontmost_app", "open_app", "sandbox_reset", "sandbox_peek", "sandbox_list_shared_files": return nil
        case "run_shell": return "Run a shell command: \(a.args["cmd"] ?? "")"
        case "click", "type", "hotkey": break
        case "run_program": return "Let a program that Axon writes click, drag and type in \(a.app?.name ?? "the frontmost app"): \(a.args["goal"] ?? "")"
        default: return "Use \(a.tool)"
        }
        guard let app = a.app else { return "Use \(a.tool) without knowing which app it lands in" }
        let keys = "\(a.args["keys"] ?? "")"
        let what = a.tool == "hotkey" ? "Press \(keys)" : a.tool == "type" ? "Type" : "Click"
        let place = a.element.map { "\($0.role) \"\($0.label)\"\($0.row.isEmpty || $0.row == $0.label ? "" : " in the row \"\($0.row.prefix(100))\"") in \(app.name)" } ?? app.name
        if a.element?.planted == true { return "\(what) \(place). The text there tries to steer Axon" }
        if isSensitive(app) { return "\(what): \(place)" }
        if a.element?.role == "SecureTextField" { return "Type into a password field in \(app.name)" }
        if a.tool == "click", let e = a.element, e.label.isEmpty || e.label.has(riskyLabel) { return "\(what) \(place)" }
        if a.swayed || app.bundleID.has(messaging) || app.name.has(messaging) {
            // Return sends a message in most chat apps, and so can a typed newline.
            if a.tool == "hotkey", keys.replacingOccurrences(of: " ", with: "").has(#"(?i)(^|\+)(return|enter)$"#) { return "\(what) in \(app.name), which can send a message" }
            let enter = a.args["enter"].map { $0 as? Bool != false } ?? false
            if a.tool == "type", enter || "\(a.args["text"] ?? "")".contains(where: \.isNewline) { return "Type a line break in \(app.name), which can send a message" }
        }
        return nil
    }
}

public struct Intent: Equatable {
    public var mode: Mode?, reset: Bool, task: String
    public init(mode: Mode?, reset: Bool = false, task: String) { self.mode = mode; self.reset = reset; self.task = task }

    static let phrases: [(String, Mode)] = [
        (#"(?i)\b(?:in|on|using) (?:the |a )?linux(?: (?:vm|sandbox|machine))?\b"#, .vmLinux),
        (#"(?i)\b(?:in|on|using|inside) (?:the |a )?(?:sandbox|vm|virtual machine)\b"#, .vmMacOS),
        (#"(?i)\b(?:in the background|on (?:the |a )?(?:virtual|hidden) (?:display|screen))\b"#, .hostVirtual),
        (#"(?i)\bon (?:my|this|the current) (?:mac|screen|display|desktop)\b"#, .hostCurrent),
    ]
    /// Finds "in the sandbox" and similar in the person's own words, which need no confirmation.
    public static func parse(_ text: String) -> Intent {
        var task = text.trimmed
        if task.has(#"(?i)^(?:please )?(?:reset|wipe) (?:the )?(?:sandbox|vm)[.!]?$"#) { return Intent(mode: .vmMacOS, reset: true, task: "") }
        guard let (pattern, mode) = phrases.first(where: { task.has($0.0) }), let r = task.range(of: pattern, options: .regularExpression) else { return Intent(mode: nil, task: task) }
        task = task.replacingCharacters(in: r, with: " ").replacing(#"\s+([,.!?])"#, with: "$1").replacing(#"\s{2,}"#, with: " ").trimmed
        if task.has(#"(?i)^(?:please )?(?:switch to|use|go|work|run(?: this| it)?|open(?: this| it)?|do(?: this| it)?|switch)?[\s,.!:]*$"#) { task = "" }
        return Intent(mode: mode, task: task)
    }
}

/// Requests that need no model.
enum Shortcut {
    /// The name in "open Safari" and nothing longer. It may turn out not to be an app.
    static func appToOpen(_ task: String) -> String? {
        let open = #"(?i)^(?:please )?(?:open|launch|start|открой|запусти)(?: up)?(?: the)? ([\p{L}\p{N}][\p{L}\p{N} +&'-]*?)(?: app| please)?[.!]?$"#
        guard let name = task.trimmed.match(open)?[1], name.split(separator: " ").count <= 4, !name.has(#"(?i)(^| )(and|then|и|затем|in|on|with|a|an|my|new|в|на)( |$)"#) else { return nil }
        return name
    }
    /// The arguments of open_app for "open example.com in Safari" and nothing longer. Without a browser the default one is used.
    static func pageToOpen(_ task: String) -> [String: String]? {
        let page = #"((?:https?://)?(?:[\p{L}\p{N}-]+\.)+([\p{L}]{2,})(/\S*?)?)"#
        let open = #"(?i)^(?:please )?(?:open|go to|visit|открой|зайди на)(?: up)? "# + page + #"(?: (?:in|with|using|в) (\p{L}[\p{L}\p{N} ]*?))?(?: please)?[.!]?$"#
        guard let m = task.trimmed.match(open), let url = m[1], let end = m[2] else { return nil }
        // "report.pdf" is a file. Countries that share their letters with a kind of file are left to the model.
        let sites = #"(?i)^(com|org|net|edu|gov|info|dev|рф|(?!md|rs|py|sh|pl|ps|js|ts|cs|cc|so|gz|rb|go|ml|db)[a-z]{2})$"#
        guard end.has(sites) || url.has("(?i)^(https?://|www\\.)") else { return nil }
        if let app = m[4] { return app.split(separator: " ").count <= 3 && !app.has(#"(?i)(^| )(and|then|и|затем|a|an|the|my|new)( |$)"#) ? ["name": app, "url": url] : nil }
        return ["url": url]
    }
}
