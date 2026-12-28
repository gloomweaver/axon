import Foundation

public struct AppRef: Equatable {
    public var name: String, bundleID: String
    public init(name: String, bundleID: String) { self.name = name; self.bundleID = bundleID }
    init?(_ s: JSON?) { guard let name = s?["name"] as? String else { return nil }; self.init(name: name, bundleID: s?["bundle_id"] as? String ?? "") }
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
        #"(?i)^com\.apple\.(terminal|keychainaccess|passwords|systempreferences|securityagent|scripteditor2)$|^com\.googlecode\.iterm2$|^com\.mitchellh\.ghostty$|^dev\.warp\.|^dev\.axon\.app$|^net\.kovidgoyal\.kitty$|^(io|org)\.alacritty|^com\.github\.wez\.wezterm$|1password|bitwarden|dashlane|lastpass|keepass|enpass|protonpass|nordpass"#
    static let sensitiveNames = #"(?i)\b(terminal|iterm|ghostty|warp|kitty|1password|bitwarden|passwords|keychain|wallet|bank(ing)?|revolut|paypal|wise|coinbase|binance|metamask|ledger)\b"#
    /// What these show is never read aloud or recorded in traces.
    static let passwordApps = #"(?i)^com\.apple\.(keychainaccess|passwords)$|1password|bitwarden|dashlane|lastpass|keepass|keeper|enpass|protonpass|proton\.pass|nordpass|roboform"#
    static let messaging = #"(?i)^com\.apple\.(mail|mobilesms)$|slack|telegram|whatsapp|discord|signal|outlook|teams|spark|messenger|viber|zoom"#
    /// Labels that send, publish, pay for, or destroy something, loaded from `languages/<lang>.json` (`risky_buttons`).
    static let riskyLabel: String = {
        let words = LanguageConfig.all.flatMap(\.risky_buttons).map { NSRegularExpression.escapedPattern(for: $0) }
        guard !words.isEmpty else { return "(?!)" }
        return #"(?i)\b(?:"# + words.joined(separator: "|") + #")\b"#
    }()

    /// What a popup may want a yes for, grouped by concept from `languages/<lang>.json` (`popup_offers`).
    private static let offers: [String] = {
        var byConcept: [String: [String]] = [:]
        for cfg in LanguageConfig.all {
            for (k, words) in cfg.popup_offers { byConcept[k, default: []] += words }
        }
        return byConcept.keys.sorted().compactMap { k in
            let pats = Array(Set(byConcept[k] ?? [])).sorted().map { NSRegularExpression.escapedPattern(for: $0) }
            return pats.isEmpty ? nil : #"(?i)\b(?:"# + pats.joined(separator: "|") + ")"
        }
    }()
    private static let declines: String = {
        let prefixes = Array(Set(LanguageConfig.all.flatMap(\.popup_declines_prefix))).sorted { $0.count > $1.count || ($0.count == $1.count && $0 < $1) }.map { NSRegularExpression.escapedPattern(for: $0) }
        let words = Array(Set(LanguageConfig.all.flatMap(\.popup_declines_word))).sorted { $0.count > $1.count || ($0.count == $1.count && $0 < $1) }.map { NSRegularExpression.escapedPattern(for: $0) }
        var parts: [String] = []
        if !prefixes.isEmpty { parts.append(#"^(?:"# + prefixes.joined(separator: "|") + #")\b"#) }
        if !words.isEmpty { parts.append(#"\b(?:"# + words.joined(separator: "|") + #")\b"#) }
        return parts.isEmpty ? "(?!)" : "(?i)" + parts.joined(separator: "|")
    }()

    /// The button that says yes to an offer nobody asked for, such as Install next to Later. Nil when the action does not press one.
    static func unasked(_ a: Action, _ request: String, on screen: [Element]) -> String? {
        let buttons = screen.filter { $0.role == "Button" }
        guard buttons.contains(where: { $0.label.has(declines) }) else { return nil }
        func isUnasked(_ e: Element) -> Bool {
            e.role == "Button" && !e.label.has(declines) && offers.contains { e.label.has($0) && !request.has($0) }
        }
        if a.tool == "click" { return a.element.flatMap { isUnasked($0) ? $0.label : nil } }
        // Return presses the main button, unless the cursor can be in a text field.
        guard a.tool == "hotkey", "\(a.args["keys"] ?? "")".trimmed.has("(?i)^(return|enter|space)$"), !screen.contains(where: { $0.role.has("Text(Field|Area)|SearchField|ComboBox") }) else { return nil }
        return buttons.first(where: isUnasked)?.label
    }

    /// Names an action that cannot be taken back, such as pressing Send, or returns nil. The same name means the same action.
    static func irreversible(_ a: Action) -> String? {
        let app = a.app?.name ?? "the app", keys = "\(a.args["keys"] ?? "")".lowercased().replacingOccurrences(of: " ", with: "")
        let chat = a.app.map { $0.bundleID.has(messaging) || $0.name.has(messaging) } ?? false
        switch a.tool {
        case "click": return a.element.flatMap { $0.label.has(riskyLabel) ? "Click \($0.role) \"\($0.label)\" in \(app)" : nil }
        case "hotkey" where keys.has(#"(^|\+)(return|enter)$"#): return chat || keys.contains("+") ? "Press \(keys) in \(app)" : nil
        case "hotkey" where keys.has(#"(^|\+)(delete|backspace|forwarddelete)$"#): return keys.contains("+") ? "Press \(keys) in \(app)" : nil
        case "type" where chat && ((a.args["enter"].map { $0 as? Bool != false } ?? false) || "\(a.args["text"] ?? "")".contains(where: \.isNewline)):
            return "Type \"\(a.args["text"] ?? "")\" in \(app)"
        default: return nil
        }
    }

    /// What would be typed, with its line breaks, since in a terminal the text is a command. Long text says how much is missing.
    private static func shown(_ text: String) -> String {
        let one = String(text.map { $0.isNewline ? "⏎" : $0 })
        return one.count > 200 ? "\"\(one.prefix(200))…\" (\(one.count) characters)" : "\"\(one)\""
    }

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
        case Pointed.replace.name: return nil // the engine asks, by the rules for typing on this screen
        case "get_ui_tree", "screenshot", "frontmost_app", "open_app", "list_apps", "find_online", "full_screen", "sound", "sandbox_reset", "sandbox_peek", "sandbox_list_shared_files", "speak", "change_setting": return nil
        case "run_shell": return "Run a shell command: \(a.args["cmd"] ?? "")"
        // What a picture shows has no name that could be checked, so it is asked about like a button without a label.
        case "click_seen": return "Click \"\(a.args["what"] ?? "")\" in \(a.app?.name ?? "an unknown app")"
        case "click", "type", "hotkey": break
        case "run_program": return "Let a program that Axon writes click, drag and type in \(a.app?.name ?? "the frontmost app"): \(a.args["goal"] ?? "")"
        default: return "Use \(a.tool)"
        }
        guard let app = a.app else { return "Use \(a.tool) without knowing which app it lands in" }
        let keys = "\(a.args["keys"] ?? "")"
        let what = a.tool == "hotkey" ? "Press \(keys)" : a.tool == "type" ? "Type" : "Click"
        let place = a.element.map { "\($0.role) \"\($0.label)\"\($0.row.isEmpty || $0.row == $0.label ? "" : " in the row \"\($0.row.prefix(100))\"") in \(app.name)" } ?? app.name
        if a.element?.planted == true { return "\(what) \(place). The text there tries to steer Axon" }
        if isSensitive(app) {
            return "\(what)\(a.tool == "type" && a.element?.role != "SecureTextField" ? " \(shown("\(a.args["text"] ?? "")"))" : ""): \(place)"
        }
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
    /// The profile as the person said it. It may not exist.
    public var profile: String?
    public init(mode: Mode?, reset: Bool = false, task: String, profile: String? = nil) { self.mode = mode; self.reset = reset; self.task = task; self.profile = profile }

    static let phrases: [(String, Mode)] = [
        (#"(?i)\b(?:in|on|using) (?:the |a )?linux(?: (?:vm|sandbox|machine))?\b"#, .vmLinux),
        (#"(?i)\b(?:in|on|using|inside) (?:the |a )?(?:sandbox|vm|virtual machine)\b"#, .vmMacOS),
        (#"(?i)\b(?:in the background|on (?:the |a )?(?:virtual|hidden) (?:display|screen))\b"#, .hostVirtual),
        (#"(?i)\bon (?:my|this|the current) (?:mac|screen|display|desktop)\b"#, .hostCurrent),
    ]
    /// "Axon, let me type" opens the text field. It has to be the whole sentence.
    static func wantsToType(_ text: String) -> Bool {
        text.has(#"(?i)^\W*(?:please )?(?:let me type|i(?:'ll| will|'d like to| want to)? (?:rather )?type(?: it| this)?|(?:open|show)(?: me)? (?:the |your )?(?:text|input) (?:field|box))\W*$"#)
    }
    /// "Put these in the sandbox" names the shared folder, not the place to work.
    static func putsInSandbox(_ text: String) -> Bool { text.has(putsInSandboxPattern) }
    private static let putsInSandboxPattern: String = {
        func alt(_ key: KeyPath<LanguageConfig, [String]>) -> String {
            Array(Set(LanguageConfig.all.flatMap { $0[keyPath: key] }))
                .sorted { $0.count > $1.count || ($0.count == $1.count && $0 < $1) }
                .map { NSRegularExpression.escapedPattern(for: $0) }
                .joined(separator: "|")
        }
        var parts: [String] = []
        let verbs = alt(\.sandbox_put_verbs), prep = alt(\.sandbox_put_prep), dest = alt(\.sandbox_put_dest)
        if !verbs.isEmpty, !prep.isEmpty, !dest.isEmpty {
            parts.append(#"\b(?:"# + verbs + #")\b.*\b(?:"# + prep + #") (?:the |a |my )?(?:"# + dest + #")\b"#)
        }
        let phrases = alt(\.sandbox_put_phrases)
        if !phrases.isEmpty { parts.append(#"\b(?:"# + phrases + #")\b"#) }
        return parts.isEmpty ? "(?!)" : "(?i)" + parts.joined(separator: "|")
    }()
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
        if task.has(#"(?i)^(?:please )?(?:switch to|use|go|work|run(?: this| that| it)?|open(?: this| that| it)?|do(?: this| that| it)?|switch)?[\s,.!:]*$"#) { task = "" }
        return Intent(mode: mode, task: task)
    }
}

/// Per-language word lists loaded from bundled `Resources/languages/<lang>.json` files.
struct LanguageConfig: Decodable {
    var risky_buttons: [String] = []
    var polite: [String] = [], polite_prefix: [String] = [], open_app: [String] = [], open_page: [String] = []
    var particle: [String] = [], article: [String] = [], app_suffix: [String] = []
    var in_browser: [String] = [], browsers: [String] = [], app_aliases: [String: String] = [:]
    var switch_app_prefix: [String] = [], switch_app_wrap: [[String]] = []
    var stop_app: [String] = [], stop_browser: [String] = [], tlds: [String] = []
    var search_sites: [String: [String]] = [:]
    var search_site_verbs: [String] = [], search_for: [String] = [], search_for_verbs: [String] = [], search_on: [String] = [], search_and_for: [String] = []
    var search_prefix_verbs: [String] = [], search_site_prep: [String] = []
    var search_stop_words: [String] = [], search_stop_prefixes: [String] = [], search_stop_phrases: [String] = []
    var search_place_prep: [String] = [], search_place_nouns: [String] = []
    var sound_volume: [String] = [], sound_media: [String] = [], sound_det: [String] = [], sound_pronoun: [String] = [], sound_mac: [String] = []
    var sound_small_mod: [String] = [], sound_big_mod: [String] = [], sound_more: [String] = []
    var sound_by: [String] = [], sound_to: [String] = [], sound_percent: [String] = []
    var sound_turn: [String] = [], sound_up: [String] = [], sound_down: [String] = []
    var sound_raise: [String] = [], sound_lower: [String] = [], sound_make_it: [String] = []
    var sound_louder: [String] = [], sound_quieter: [String] = [], sound_set: [String] = []
    var sound_mute_verb: [String] = [], sound_unmute_verb: [String] = [], sound_off: [String] = [], sound_on: [String] = []
    var sound_mute_exact: [String] = [], sound_unmute_exact: [String] = []
    var sound_pause_exact: [String] = [], sound_pause_verb: [String] = [], sound_stop_media_verb: [String] = []
    var sound_play_exact: [String] = [], sound_play_verb: [String] = [], sound_play_media_verb: [String] = []
    var sound_numbers: [String: Int] = [:]
    var popup_offers: [String: [String]] = [:]
    var popup_declines_prefix: [String] = [], popup_declines_word: [String] = []
    var online_weather: [String] = [], online_play_button: [String] = [], online_pause_button: [String] = [], online_generic_browser: [String] = []
    var fullscreen_button: [String] = [], fullscreen_leave_button: [String] = []
    var fullscreen_on: [String] = [], fullscreen_off: [String] = []
    var spoken_yes: [String] = [], spoken_no: [String] = []
    var steer_lead: [String] = [], steer_stop: [String] = [], steer_filler: [String] = []
    var trigger_sounds: [String: [String]] = [:]
    var trigger_filler: [String] = [], trigger_lead: [String] = []
    var trigger_hear_subject: [String] = [], trigger_hear_verb: [String] = []
    var trigger_times: [String] = [], trigger_when: [String] = [], trigger_then: [String] = []
    var trigger_joins: [String] = [], trigger_repeat: [String] = []
    var pointed_this: [String] = [], pointed_this_not: [String] = [], pointed_words: [String] = [], pointed_prefixes: [String] = []
    var pointed_that: [String] = [], pointed_that_nouns: [String] = [], pointed_phrases: [String] = []
    var sandbox_put_verbs: [String] = [], sandbox_put_prep: [String] = [], sandbox_put_dest: [String] = [], sandbox_put_phrases: [String] = []
    var wake_greetings: [String] = []
    var app_fix_verbs: [String] = []
    var secret_labels: [String] = [], secret_connectors: [String] = []
    var memory_trigger_wraps: [[String]] = []
    var words_meanings: [String: [String]] = [:]
    var words_more: [String] = [], words_empty: [String] = []
    var memory_talk_wake: [String] = [], memory_talk_forget: [String] = []
    var memory_talk_complaint: [String] = [], memory_talk_filler: [String] = []
    var memory_talk_saving_lead: [String] = [], memory_talk_saving_verbs: [String] = [], memory_talk_saving_mid: [String] = []
    var memory_talk_saving_noun: [String] = [], memory_talk_saving_direct: [String] = [], memory_talk_saving_tail: [String] = []
    var memory_talk_remember_not: [String] = [], memory_talk_remember_verbs: [String] = [], memory_talk_remember_that: [String] = []
    var memory_talk_empty_what: [String] = []
    var lesson_private_browsing: [String] = [], lesson_address_bar: [String] = [], lesson_address_bar_prefixes: [String] = [], lesson_private_hosts: [String] = []
    var counter_of: [String] = []
    var close_tab: [String] = []

    static let all: [LanguageConfig] = load(from: Bundle.module.url(forResource: "languages", withExtension: nil))

    static func load(from dir: URL?) -> [LanguageConfig] {
        guard let dir, let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return [] }
        return files
            .filter { $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .compactMap { try? JSONDecoder().decode(LanguageConfig.self, from: Data(contentsOf: $0)) }
    }
}

/// Requests that need no model. Phrase lists are loaded from per-language `languages/<lang>.json` files.
enum Shortcut {
    private struct Patterns {
        var openApp, stopApp, openPage, sites, stopBrowser, browser: String
    }
    private static let patterns: Patterns? = build(from: LanguageConfig.all)

    private static func build(from lists: [LanguageConfig]) -> Patterns? {
        func alt(_ key: KeyPath<LanguageConfig, [String]>) -> String {
            let unique = Array(Set(lists.flatMap { $0[keyPath: key] })).sorted { $0.count > $1.count || ($0.count == $1.count && $0 < $1) }
            return unique.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|")
        }
        let openAppVerbs = alt(\.open_app), openPageVerbs = alt(\.open_page)
        guard !openAppVerbs.isEmpty, !openPageVerbs.isEmpty else { return nil }
        let polite = alt(\.polite), particle = alt(\.particle), article = alt(\.article), appSuffix = alt(\.app_suffix)
        let inBrowser = alt(\.in_browser), browsers = alt(\.browsers), stopApp = alt(\.stop_app), stopBrowser = alt(\.stop_browser), tlds = alt(\.tlds)
        let optPrefix = polite.isEmpty ? "" : "(?:(?:\(polite)) )?"
        let optParticle = particle.isEmpty ? "" : "(?: (?:\(particle)))?"
        let optArticle = article.isEmpty ? "" : "(?: (?:\(article)))?"
        let suffixParts = [appSuffix, polite].filter { !$0.isEmpty }.joined(separator: "|")
        let optAppSuffix = suffixParts.isEmpty ? "" : "(?: (?:\(suffixParts)))?"
        let optPageSuffix = polite.isEmpty ? "" : "(?: (?:\(polite)))?"
        let page = #"((?:https?://)?(?:[\p{L}\p{N}-]+\.)+([\p{L}]{2,})(/\S*?)?)"#
        let browserClause = inBrowser.isEmpty ? "" : #"(?: (?:"# + inBrowser + #") (\p{L}[\p{L}\p{N} ]*?))?"#
        return Patterns(
            openApp: #"(?i)^"# + optPrefix + #"(?:"# + openAppVerbs + #")"# + optParticle + optArticle + #" ([\p{L}\p{N}][\p{L}\p{N} +&'-]*?)"# + optAppSuffix + #"[.!]?$"#,
            stopApp: stopApp.isEmpty ? "(?!)" : #"(?i)(^| )("# + stopApp + #")( |$)"#,
            openPage: #"(?i)^"# + optPrefix + #"(?:"# + openPageVerbs + #")"# + optParticle + #" "# + page + browserClause + optPageSuffix + #"[.!]?$"#,
            // "report.pdf" is a file. Countries that share their letters with a kind of file are left to the model.
            sites: #"(?i)^("# + (tlds.isEmpty ? "" : tlds + "|") + #"(?!md|rs|py|sh|pl|ps|js|ts|cs|cc|so|gz|rb|go|ml|db)[a-z]{2})$"#,
            stopBrowser: stopBrowser.isEmpty ? "(?!)" : #"(?i)(^| )("# + stopBrowser + #")( |$)"#,
            browser: inBrowser.isEmpty || browsers.isEmpty ? "(?!)" : #"(?i)\b(?:"# + inBrowser + #") ("# + browsers + #")\b"#
        )
    }

    /// The name in "open Safari" and nothing longer. It may turn out not to be an app.
    static func appToOpen(_ task: String) -> String? {
        guard let p = patterns, let name = task.trimmed.match(p.openApp)?[1], isName(name) else { return nil }
        return name
    }
    /// Running apps are also found by a part of their name, so "it" could bring up TextEdit.
    static func isName(_ s: String) -> Bool {
        guard let p = patterns else { return false }
        return s.split(separator: " ").count <= 4 && !s.has(p.stopApp)
    }
    /// The browser that a request names, as in "in Safari".
    static func browser(in task: String) -> String? {
        patterns.flatMap { task.match($0.browser)?[1] }.map { appAliases[$0.lowercased()] ?? $0 }
    }
    /// The arguments of open_app for "open example.com in Safari" and nothing longer. Without a browser the default one is used.
    static func pageToOpen(_ task: String) -> [String: String]? {
        guard let p = patterns, let m = task.trimmed.match(p.openPage), let url = m[1], let end = m[2] else { return nil }
        guard end.has(p.sites) || url.has("(?i)^(https?://|www\\.)") else { return nil }
        if let app = m[4] { return app.split(separator: " ").count <= 3 && !app.has(p.stopBrowser) ? ["name": app, "url": url] : nil }
        return ["url": url]
    }
}
