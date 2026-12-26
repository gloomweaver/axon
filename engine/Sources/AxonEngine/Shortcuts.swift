import Foundation

/// Site searches, switching apps, volume and playback. Every pattern has to match the whole request.
/// Whatever is left over could be a second step, and then the model has to do it.
extension Shortcut {
    /// The one tool call that does what was asked, or nil when the model has to work it out.
    static func call(for task: String) -> ToolCall? {
        if let page = pageToOpen(task) ?? search(task) { return ToolCall("open_app", page) }
        if let app = appToOpen(task) ?? appToSwitchTo(task) { return ToolCall("open_app", ["name": fullNames[app.lowercased()] ?? app]) }
        if let on = fullScreen(task) { return ToolCall("full_screen", ["on": on]) }
        return sound(task).map { ToolCall("sound", $0) }
    }

    private static func ask(_ task: String, _ pattern: String) -> [String?]? {
        task.trimmed.match(#"(?i)^(?:please |(?:can|could) you (?:please )?|пожалуйста,? )?(?:"# + pattern + #")(?:,? (?:please|пожалуйста))?[.!?]*$"#)
    }

    /// Short names that macOS does not know.
    private static let fullNames = [
        "chrome": "Google Chrome", "хром": "Google Chrome", "хроме": "Google Chrome", "edge": "Microsoft Edge", "brave": "Brave Browser",
        "сафари": "Safari", "vs code": "Visual Studio Code", "vscode": "Visual Studio Code",
    ]
    private static let browser = "(safari|сафари|google chrome|chrome|хроме?|firefox|microsoft edge|edge|brave browser|brave|arc|opera|vivaldi|orion)"

    // MARK: Search

    private static let sites: [(name: String, address: String)] = [
        ("you ?tube|ютубе?", "https://www.youtube.com/results?search_query="), ("google|гугле?", "https://www.google.com/search?q="),
        ("wikipedia|википеди[яюи]", "https://en.wikipedia.org/w/index.php?search="), ("duck ?duck ?go", "https://duckduckgo.com/?q="),
        ("bing", "https://www.bing.com/search?q="), ("reddit", "https://www.reddit.com/search/?q="), ("github", "https://github.com/search?q="),
    ]
    /// Signs that the words after "for" are more than a search: another step, something on the screen, or a place to open it in.
    private static let more = [
        #"[,;:\n]|[.!?] "#, #"\b(and|then|after that|и|а|потом|затем)\b"#,
        #"\b(this|that|these|those|it|them|him|her|my|same|selected|selection|clipboard|copied|это|эт[оаи]т?|эту|его|её|их|мо[йюяеи]|выделенн\w+)\b"#,
        #"\b(tell|show|give|read|send) me\b|\b(first|top|last) (one|result|video|link|hit)\b"#,
        #"\b(in|on|with|using|into|в|на) .*\b(tab|window|browser|app|mode|вкладке|окне|браузере|приложении)$"#,
    ]

    /// The arguments of open_app for "search YouTube for lofi in Safari". Without a browser the default one is used.
    static func search(_ task: String) -> [String: String]? {
        let site = "(?:www\\.|en\\.)?(" + sites.map(\.name).joined(separator: "|") + #")(?:\.com|\.org)?"#
        let inBrowser = "(?: (?:in|using|with|в) \(browser))?"
        // Groups: site, query and browsers, in the order they are said.
        let forms: [(pattern: String, site: Int, query: Int)] = [
            ("(?:in \(browser),? )?search (?:on )?\(site)\(inBrowser) for (.+?)\(inBrowser)", 2, 4),
            ("(?:in \(browser),? )?(?:search|look) for (.+?) on \(site)\(inBrowser)", 3, 2),
            ("(?:in \(browser),? )?(?:open|go to) \(site)\(inBrowser) and search for (.+?)\(inBrowser)", 2, 4),
            ("(?:найди|поищи) (?:на|в) \(site) (.+?)\(inBrowser)", 1, 2),
            ("(?:найди|поищи) (.+?) (?:на|в) \(site)\(inBrowser)", 2, 1),
        ]
        for f in forms {
            guard let m = ask(task, f.pattern), let named = m[f.site], let words = m[f.query] else { continue }
            let query = words.trimmingCharacters(in: CharacterSet(charactersIn: " \"“”«»"))
            guard !query.isEmpty, query.split(separator: " ").count <= 12, !more.contains(where: { query.has("(?i)" + $0) }),
                var address = sites.first(where: { named.has("(?i)^(\($0.name))$") })?.address,
                let encoded = query.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn: "-._~").union(.alphanumerics).intersection(CharacterSet(charactersIn: "\0"..."\u{7F}")))
            else { return nil }
            if query.has(#"\p{Cyrillic}"#) { address = address.replacingOccurrences(of: "en.wikipedia", with: "ru.wikipedia") }
            let browsers = m.enumerated().filter { ![0, f.site, f.query].contains($0.offset) }.compactMap(\.element)
            guard browsers.count <= 1 else { return nil }
            var args = ["url": address + encoded]
            if let b = browsers.first { args["name"] = fullNames[b.lowercased()] ?? b }
            return args
        }
        return nil
    }

    // MARK: Apps

    /// The name in "switch to Safari". It may turn out not to be an app.
    static func appToSwitchTo(_ task: String) -> String? {
        let name = #"([\p{L}\p{N}][\p{L}\p{N} +&'-]*?)(?: app)?"#
        let m = ask(task, "switch (?:back |over )?to (?:the )?\(name)|bring (?:the )?\(name) to (?:the )?front|переключись на \(name)")
        guard let app = m?.dropFirst().compactMap({ $0 }).first else { return nil }
        return isName(app) ? app : nil
    }
    /// Running apps are also found by a part of their name, so "it" could bring up TextEdit.
    static func isName(_ s: String) -> Bool {
        s.split(separator: " ").count <= 4
            && !s.has(#"(?i)(^| )(and|then|in|on|with|a|an|my|new|it|this|that|these|those|them|one|next|previous|last|other|tab|window|mode|и|затем|в|на|это|этот|эту|его|её|их)( |$)"#)
    }

    static func fullScreen(_ task: String) -> Bool? {
        let what = "(?:it|this|(?:the |this )?(?:video|movie|window|player))", full = "full[ -]?screen"
        if ask(task, "(?:exit|leave|close|turn off|stop) \(full)(?: mode)?|(?:выйди из|закрой) полноэкранн\\p{L}+(?: режима?)?") != nil { return false }
        let on = "(?:make \(what)|put \(what) (?:in|on|into)|show \(what) (?:in|on)|go|turn on|open \(what) in)? ?\(full)(?: mode)?"
        return ask(task, on + #"|(?:(?:сделай|открой|разверни|включи) )?(?:видео |это )?(?:на|во) весь экран"#) != nil ? true : nil
    }

    // MARK: Sound

    /// The arguments of the sound tool.
    static func sound(_ task: String) -> JSON? {
        let volume = "(?:the |my )?(?:volume|sound|audio)", media = "(?:the |this )?(?:music|video|song|movie|podcast|playback)"
        let what = "(?:\(volume)|\(media)|it)", mac = "(?:the |my )?(?:mac|computer)"
        let some = "(?: a little bit| a bit| a little| slightly| a lot)?(?: more)?", much = some + #"(?: by \w+(?: ?%| percent)?)?"#
        let to = #"(?: to| at)? (\d+|\p{L}+(?:[ -]\p{L}+)??)(?: ?%| percent)?"#
        // "turn it up" could also mean the brightness, unless something is playing.
        let sure: JSON = task.has(#"(?i)\b(turn|mute|unmute) (up |down )?it\b"#) ? ["if_playing": true] : [:]
        func with(_ args: JSON) -> JSON { args.merging(sure) { a, _ in a } }

        for (sign, up, raise, louder, ru) in [(1, "up", "increase|raise", "louder", "громче"), (-1, "down", "decrease|lower|reduce", "quieter|softer", "тише")] {
            let forms = [
                "turn \(what) \(up)\(much)", "turn \(up) \(what)\(much)", "(?:\(raise)) \(volume)\(much)", "volume \(up)\(much)", "(?:make it )?(?:a little |a bit |a lot )?(?:\(louder))",
                "(?:сделай )?(?:чуть |немного )?(?:по)?\(ru)",
            ]
            if ask(task, forms.joined(separator: "|")) != nil { return step(task).map { with(["change": sign * $0]) } }
        }
        let level = ask(task, "(?:set|turn|change|put) \(volume)(?: up| down)?\(to)|volume\(to)|" + #"(?:(?:поставь|сделай|установи) )?громкость(?: на)? (\d+)(?: ?%| процент\p{L}*)?"#)
        if let n = level?.dropFirst().compactMap({ $0 }).first.flatMap(number) { return ["volume": n] }
        if ask(task, "mute(?: \(what)| \(mac))?|turn off \(volume)|turn \(volume) off|(?:выключи|отключи) звук") != nil { return with(["mute": true]) }
        if ask(task, "unmute(?: \(what)| \(mac))?|turn on \(volume)|turn \(volume) on|(?:включи|верни) звук") != nil { return with(["mute": false]) }
        if ask(task, "pause(?: \(media)| it)?|(?:stop|останови) (?:\(media)|музыку|видео)|stop playing|пауза|поставь (?:(?:музыку|видео) )?на паузу") != nil { return ["play": false] }
        if ask(task, "play|(?:press|hit) play|(?:resume|unpause)(?: \(media)| it)?|(?:continue|resume) playing|сними с паузы|продолжи (?:музыку|видео|воспроизведение)") != nil {
            return ["play": true]
        }
        return nil
    }
    /// How many percent louder or quieter.
    private static func step(_ task: String) -> Int? {
        if let said = task.match(#"(?i) by (\w+)"#)?[1] { return number(said).flatMap { $0 > 0 ? $0 : nil } }
        return task.has("(?i)little|bit|slightly|чуть|немного") ? 5 : task.has("(?i)a lot") ? 25 : 10
    }
    /// A percentage in digits or words.
    private static func number(_ s: String) -> Int? {
        let said = ["half": 50, "max": 100, "maximum": 100, "full": 100, "minimum": 0], s = s.lowercased().replacingOccurrences(of: " ", with: "-")
        let words = NumberFormatter()
        words.numberStyle = .spellOut; words.locale = Locale(identifier: "en_US")
        return (Int(s) ?? said[s] ?? words.number(from: s)?.intValue).flatMap { (0...100).contains($0) ? $0 : nil }
    }
}
