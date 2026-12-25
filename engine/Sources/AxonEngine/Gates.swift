import Foundation

public struct AppRef: Equatable {
    public var name: String, bundleID: String
    public init(name: String, bundleID: String) { self.name = name; self.bundleID = bundleID }
}
public struct Element: Equatable {
    public var role: String, label: String
    public init(role: String, label: String) { self.role = role; self.label = label }
}
public struct Action {
    public var mode: Mode, tool: String, args: JSON
    /// The app the action lands in and the element it touches, when known.
    public var app: AppRef?, element: Element?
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

    /// Returns what to ask, or nil when the action may simply run.
    public static func question(_ a: Action) -> String? {
        if a.tool == "set_target" {
            // Text seen inside a sandbox must not be able to talk the agent out of it.
            let to = (a.args["mode"] as? String).flatMap(Mode.init)
            return a.mode.isVM && to?.isVM != true ? "Leave the sandbox and act on this Mac" : nil
        }
        if a.mode.isVM { return nil }
        switch a.tool {
        case "get_ui_tree", "screenshot", "frontmost_app", "open_app", "sandbox_reset", "sandbox_peek", "sandbox_list_shared_files": return nil
        case "run_shell": return "Run a shell command: \(a.args["cmd"] ?? "")"
        case "click", "type", "hotkey": break
        default: return "Use \(a.tool)"
        }
        guard let app = a.app else { return "Use \(a.tool) without knowing which app it lands in" }
        let keys = "\(a.args["keys"] ?? "")"
        let what = a.tool == "hotkey" ? "Press \(keys)" : a.tool == "type" ? "Type" : "Click"
        let place = a.element.map { "\($0.role) \"\($0.label)\" in \(app.name)" } ?? app.name
        if app.bundleID.has(sensitiveBundles) || app.name.has(sensitiveNames) { return "\(what): \(place)" }
        if a.element?.role == "SecureTextField" { return "Type into a password field in \(app.name)" }
        if a.tool == "click", let e = a.element, e.label.isEmpty || e.label.has(riskyLabel) { return "\(what) \(place)" }
        if app.bundleID.has(messaging) || app.name.has(messaging) {
            // Return sends a message in most chat apps, and so can a typed newline.
            if a.tool == "hotkey", keys.replacingOccurrences(of: " ", with: "").has(#"(?i)(^|\+)(return|enter)$"#) { return "\(what) in \(app.name), which can send a message" }
            if a.tool == "type", "\(a.args["text"] ?? "")".contains(where: \.isNewline) { return "Type a line break in \(app.name), which can send a message" }
        }
        return nil
    }
}

public struct Intent: Equatable {
    public var mode: Mode?, reset: Bool, task: String
    /// The profile as the person said it. It may not exist.
    public var profile: String?
    public init(mode: Mode?, reset: Bool = false, task: String, profile: String? = nil) { self.mode = mode; self.reset = reset; self.task = task; self.profile = profile }

    static let phrases: [(String, Mode)] = [
        (#"(?i)\b(?:in|on|using) (?:the |a )?linux(?: (?:vm|sandbox|machine))?\b"#, .vmLinux),
        (#"(?i)\b(?:in|on|using|inside) (?:the |a )?(?:sandbox|vm|virtual machine)\b"#, .vmMacOS),
        (#"(?i)\b(?:in the background|on (?:the |a )?(?:virtual|hidden) (?:display|screen))\b"#, .hostVirtual),
        (#"(?i)\bon (?:my|this|the current) (?:mac|screen|display|desktop)\b"#, .hostCurrent),
    ]
    private static let named = #"(?:the |my )?([\w-]+(?: [\w-]+){0,3}?) profile\b"#
    /// A request that starts or ends this way means a profile, so an unknown name is an error. "Using" is needed, because
    /// a sentence can end "with the new profile" and mean something else.
    static let profilePhrases = [#"(?i)\A(?:please )?(?:using|use|switch to) "# + named + #"[\s,.:!]*"#, #"(?i)[\s,]+using "# + named + #"[.!?]?\z"#]
    /// Anywhere else only the name of an existing profile counts.
    static let looseProfile = #"(?i)[\s,]*\b(?:using|with|in) "# + named + #",?"#

    private static func profile(_ text: String, _ find: (String) -> String?) -> Intent? {
        for (pattern, strict) in profilePhrases.map({ ($0, true) }) + [(looseProfile, false)] {
            guard let m = text.match(pattern), let whole = m[0], let name = m[1], strict || find(name) != nil, let r = text.range(of: whole) else { continue }
            let rest = text.replacingCharacters(in: r, with: " ").replacing(#"\s+([,.!?])"#, with: "$1").replacing(#"\s{2,}"#, with: " ").trimmed
            return Intent(mode: nil, task: rest.has(#"^[.!?]$"#) ? "" : rest, profile: name)
        }
        return nil
    }

    /// Finds "in the sandbox" and similar in the person's own words, which need no confirmation.
    public static func parse(_ text: String, profile find: (String) -> String? = { _ in nil }) -> Intent {
        var task = text.trimmed
        if let p = profile(task, find) { return p }
        if task.has(#"(?i)^(?:please )?(?:reset|wipe) (?:the )?(?:sandbox|vm)[.!]?$"#) { return Intent(mode: .vmMacOS, reset: true, task: "") }
        guard let (pattern, mode) = phrases.first(where: { task.has($0.0) }), let r = task.range(of: pattern, options: .regularExpression) else { return Intent(mode: nil, task: task) }
        task = task.replacingCharacters(in: r, with: " ").replacing(#"\s+([,.!?])"#, with: "$1").replacing(#"\s{2,}"#, with: " ").trimmed
        if task.has(#"(?i)^(?:please )?(?:switch to|use|go|work|run(?: this| it)?|open(?: this| it)?|do(?: this| it)?|switch)?[\s,.!:]*$"#) { task = "" }
        return Intent(mode: mode, task: task)
    }
}
