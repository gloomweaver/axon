import Foundation

/// Site searches, switching apps, volume and playback. Every pattern has to match the whole request.
/// Whatever is left over could be a second step, and then the model has to do it.
/// All natural-language word lists are loaded dynamically from `Resources/languages/<lang>.json`.
extension Shortcut {
    private static let siteURLs: [String: String] = [
        "youtube": "https://www.youtube.com/results?search_query=",
        "google": "https://www.google.com/search?q=",
        "wikipedia": "https://en.wikipedia.org/w/index.php?search=",
        "duckduckgo": "https://duckduckgo.com/?q=",
        "bing": "https://www.bing.com/search?q=",
        "reddit": "https://www.reddit.com/search/?q=",
        "github": "https://github.com/search?q=",
    ]

    static let appAliases: [String: String] = {
        var out: [String: String] = [:]
        for cfg in LanguageConfig.all {
            for (k, v) in cfg.app_aliases { out[k.lowercased()] = v }
        }
        return out
    }()

    private struct PhrasePatterns {
        var askPrefix, askSuffix: String
        var siteMatchers: [(pattern: String, address: String)]
        var searchForms: [(pattern: String, site: Int, query: Int)]
        var searchMore: [String]
        var sitePattern: String
        var switchApp: String
        var fullScreenOn, fullScreenOff, closeTab: String
        var soundIfPlaying: String
        var soundUpForms: [String], soundDownForms: [String]
        var soundLevel: String
        var soundMute, soundUnmute, soundPause, soundPlay: String
        var soundBy, soundSmallMod, soundBigMod: String
        var soundNumbers: [String: Int]
    }

    private static let phrases: PhrasePatterns = {
        let lists = LanguageConfig.all
        func alt(_ key: KeyPath<LanguageConfig, [String]>) -> String {
            let unique = Array(Set(lists.flatMap { $0[keyPath: key] })).sorted { $0.count > $1.count || ($0.count == $1.count && $0 < $1) }
            return unique.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|")
        }
        func altOf(_ values: [String]) -> String {
            let unique = Array(Set(values)).sorted { $0.count > $1.count || ($0.count == $1.count && $0 < $1) }
            return unique.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|")
        }
        func optGroup(_ pat: String, leadingSpace: Bool = false, trailingSpace: Bool = false) -> String {
            guard !pat.isEmpty else { return "" }
            return "(?:\(leadingSpace ? " " : "")(?:\(pat))\(trailingSpace ? " " : ""))?"
        }

        let politePrefix = alt(\.polite_prefix), politeSuffix = alt(\.polite)
        let askPrefix = politePrefix.isEmpty ? "" : "(?:(?:\(politePrefix)),? )?"
        let askSuffix = politeSuffix.isEmpty ? "" : "(?:,? (?:\(politeSuffix)))?"

        let inBrowser = alt(\.in_browser), browsers = alt(\.browsers)
        let browserGroup = browsers.isEmpty ? "(?!)" : "(\(browsers))"
        let inBrowserClause = inBrowser.isEmpty || browsers.isEmpty ? "" : "(?: (?:\(inBrowser)) \(browserGroup))?"
        let leadBrowser = inBrowser.isEmpty || browsers.isEmpty ? "" : "(?:(?:\(inBrowser)) \(browserGroup),? )?"

        // Search sites
        var siteNamesByKey: [String: [String]] = [:]
        for cfg in lists {
            for (k, names) in cfg.search_sites { siteNamesByKey[k, default: []] += names }
        }
        let siteMatchers: [(pattern: String, address: String)] = siteNamesByKey.keys.sorted().compactMap { k in
            guard let addr = siteURLs[k] else { return nil }
            let pat = altOf(siteNamesByKey[k] ?? [])
            return pat.isEmpty ? nil : (pat, addr)
        }
        let allSiteNames = altOf(siteNamesByKey.values.flatMap { $0 })
        let tlds = alt(\.tlds)
        let tldSuffix = tlds.isEmpty ? "" : #"(?:\.(?:"# + tlds + "))?"
        let siteGroup = allSiteNames.isEmpty ? "(?!)" : #"(?:www\.|en\.)?("# + allSiteNames + ")" + tldSuffix

        let searchSiteVerbs = alt(\.search_site_verbs), searchFor = alt(\.search_for)
        let searchForVerbs = alt(\.search_for_verbs), searchOn = alt(\.search_on)
        let openPage = alt(\.open_page), searchAndFor = alt(\.search_and_for)
        let searchPrefixVerbs = alt(\.search_prefix_verbs), searchSitePrep = alt(\.search_site_prep)

        var searchForms: [(pattern: String, site: Int, query: Int)] = []
        if !allSiteNames.isEmpty {
            if !searchSiteVerbs.isEmpty, !searchFor.isEmpty {
                searchForms.append(("\(leadBrowser)(?:\(searchSiteVerbs)) \(siteGroup)\(inBrowserClause) (?:\(searchFor)) (.+?)\(inBrowserClause)", 2, 4))
            }
            if !searchForVerbs.isEmpty, !searchOn.isEmpty {
                searchForms.append(("\(leadBrowser)(?:\(searchForVerbs)) (.+?) (?:\(searchOn)) \(siteGroup)\(inBrowserClause)", 3, 2))
            }
            if !openPage.isEmpty, !searchAndFor.isEmpty {
                searchForms.append(("\(leadBrowser)(?:\(openPage)) \(siteGroup)\(inBrowserClause) (?:\(searchAndFor)) (.+?)\(inBrowserClause)", 2, 4))
            }
            if !searchPrefixVerbs.isEmpty, !searchSitePrep.isEmpty {
                searchForms.append(("(?:\(searchPrefixVerbs)) (?:\(searchSitePrep)) \(siteGroup) (.+?)\(inBrowserClause)", 1, 2))
                searchForms.append(("(?:\(searchPrefixVerbs)) (.+?) (?:\(searchSitePrep)) \(siteGroup)\(inBrowserClause)", 2, 1))
            }
        }

        let sitePattern = openPage.isEmpty || allSiteNames.isEmpty || inBrowser.isEmpty || browsers.isEmpty
            ? "(?!)"
            : "(?:\(openPage)) (\(allSiteNames)) (?:\(inBrowser)) \(browserGroup)"

        var searchMore: [String] = [#"[,;:\n]|[.!?] "#]
        let stopWords = alt(\.search_stop_words)
        if !stopWords.isEmpty { searchMore.append(#"\b(?:"# + stopWords + #")\b"#) }
        let stopPrefixes = alt(\.search_stop_prefixes)
        if !stopPrefixes.isEmpty { searchMore.append(#"\b(?:"# + stopPrefixes + #")\w+"#) }
        let stopPhrases = alt(\.search_stop_phrases)
        if !stopPhrases.isEmpty { searchMore.append(#"\b(?:"# + stopPhrases + #")\b"#) }
        let placePrep = alt(\.search_place_prep), placeNouns = alt(\.search_place_nouns)
        if !placePrep.isEmpty, !placeNouns.isEmpty {
            searchMore.append(#"\b(?:"# + placePrep + #") .*\b(?:"# + placeNouns + ")$")
        }

        // Switch app
        let article = alt(\.article), appSuffix = alt(\.app_suffix)
        let nameCapture = #"([\p{L}\p{N}][\p{L}\p{N} +&'-]*?)"# + optGroup(appSuffix, leadingSpace: true)
        let optArticle = optGroup(article, trailingSpace: true)
        var switchParts: [String] = []
        let switchPrefix = alt(\.switch_app_prefix)
        if !switchPrefix.isEmpty { switchParts.append("(?:\(switchPrefix)) \(optArticle)\(nameCapture)") }
        for pair in lists.flatMap(\.switch_app_wrap) where pair.count == 2 {
            let head = NSRegularExpression.escapedPattern(for: pair[0]), tail = NSRegularExpression.escapedPattern(for: pair[1])
            switchParts.append("\(head) \(optArticle)\(nameCapture) \(tail)")
        }
        let switchApp = switchParts.isEmpty ? "(?!)" : switchParts.joined(separator: "|")

        // Sound
        let det = optGroup(alt(\.sound_det), trailingSpace: true)
        let volNoun = alt(\.sound_volume), medNoun = alt(\.sound_media)
        let pronoun = alt(\.sound_pronoun), macNoun = alt(\.sound_mac)
        let volume = volNoun.isEmpty ? "(?!)" : "\(det)(?:\(volNoun))"
        let media = medNoun.isEmpty ? "(?!)" : "\(det)(?:\(medNoun))"
        let mac = macNoun.isEmpty ? "(?!)" : "\(det)(?:\(macNoun))"
        let whatParts = [volume, media, pronoun].filter { !$0.isEmpty && $0 != "(?!)" }
        let what = whatParts.isEmpty ? "(?!)" : "(?:\(whatParts.joined(separator: "|")))"

        let smallMod = alt(\.sound_small_mod), bigMod = alt(\.sound_big_mod), moreWord = alt(\.sound_more)
        let allMod = altOf(lists.flatMap(\.sound_small_mod) + lists.flatMap(\.sound_big_mod))
        let byWord = alt(\.sound_by), toWord = alt(\.sound_to), pctWord = alt(\.sound_percent)
        let pctSuffix = pctWord.isEmpty ? #"(?: ?%)?"# : #"(?: ?%| (?:"# + pctWord + "))?"
        let some = optGroup(allMod, leadingSpace: true) + optGroup(moreWord, leadingSpace: true)
        let byClause = byWord.isEmpty ? "" : #"(?: (?:"# + byWord + #") \w+"# + pctSuffix + ")?"
        let much = some + byClause

        let turn = alt(\.sound_turn), up = alt(\.sound_up), down = alt(\.sound_down)
        let raise = alt(\.sound_raise), lower = alt(\.sound_lower)
        let makeIt = alt(\.sound_make_it), louder = alt(\.sound_louder), quieter = alt(\.sound_quieter)

        func dirForms(dir: String, verb: String, comp: String) -> [String] {
            var out: [String] = []
            if !turn.isEmpty, !dir.isEmpty {
                out.append("(?:\(turn)) \(what) (?:\(dir))\(much)")
                out.append("(?:\(turn)) (?:\(dir)) \(what)\(much)")
            }
            if !verb.isEmpty { out.append("(?:\(verb)) \(volume)\(much)") }
            if !dir.isEmpty { out.append("\(volume) (?:\(dir))\(much)") }
            if !comp.isEmpty {
                out.append("\(optGroup(makeIt, trailingSpace: true))\(optGroup(allMod, trailingSpace: true))(?:\(comp))")
            }
            return out
        }

        let upForms = dirForms(dir: up, verb: raise, comp: louder)
        let downForms = dirForms(dir: down, verb: lower, comp: quieter)

        let setVerbs = alt(\.sound_set)
        let upDown = altOf(lists.flatMap(\.sound_up) + lists.flatMap(\.sound_down))
        let optUpDown = optGroup(upDown, leadingSpace: true)
        let toPrefix = toWord.isEmpty ? "" : "(?: (?:\(toWord)))?"
        let toValue = toPrefix + #" (\d+|\p{L}+(?:[ -]\p{L}+)??)"# + pctSuffix
        let soundLevel = "(?:\(optGroup(setVerbs, trailingSpace: true))\(volume)\(optUpDown)\(toValue))"

        let muteVerb = alt(\.sound_mute_verb), unmuteVerb = alt(\.sound_unmute_verb)
        let offWord = alt(\.sound_off), onWord = alt(\.sound_on)
        let muteExact = alt(\.sound_mute_exact), unmuteExact = alt(\.sound_unmute_exact)

        let ifPlayingVerbs = altOf(lists.flatMap(\.sound_turn) + lists.flatMap(\.sound_mute_verb) + lists.flatMap(\.sound_unmute_verb))
        let soundIfPlaying = ifPlayingVerbs.isEmpty || pronoun.isEmpty
            ? "(?!)"
            : #"(?i)\b(?:"# + ifPlayingVerbs + #") "# + optGroup(upDown, trailingSpace: true) + #"(?:"# + pronoun + #")\b"#

        var muteParts: [String] = []
        if !muteVerb.isEmpty {
            let target = [what, mac].filter { !$0.isEmpty && $0 != "(?!)" }.joined(separator: "|")
            muteParts.append("(?:\(muteVerb))\(target.isEmpty ? "" : "(?: (?:\(target)))?")")
        }
        if !turn.isEmpty, !offWord.isEmpty {
            muteParts.append("(?:\(turn)) (?:\(offWord)) \(volume)")
            muteParts.append("(?:\(turn)) \(volume) (?:\(offWord))")
        }
        if !muteExact.isEmpty { muteParts.append("(?:\(muteExact))") }

        var unmuteParts: [String] = []
        if !unmuteVerb.isEmpty {
            let target = [what, mac].filter { !$0.isEmpty && $0 != "(?!)" }.joined(separator: "|")
            unmuteParts.append("(?:\(unmuteVerb))\(target.isEmpty ? "" : "(?: (?:\(target)))?")")
        }
        if !turn.isEmpty, !onWord.isEmpty {
            unmuteParts.append("(?:\(turn)) (?:\(onWord)) \(volume)")
            unmuteParts.append("(?:\(turn)) \(volume) (?:\(onWord))")
        }
        if !unmuteExact.isEmpty { unmuteParts.append("(?:\(unmuteExact))") }

        let pauseExact = alt(\.sound_pause_exact), pauseVerb = alt(\.sound_pause_verb), stopMediaVerb = alt(\.sound_stop_media_verb)
        let mediaOrPronoun = [media, pronoun].filter { !$0.isEmpty && $0 != "(?!)" }.joined(separator: "|")
        var pauseParts: [String] = []
        if !pauseExact.isEmpty { pauseParts.append("(?:\(pauseExact))") }
        if !pauseVerb.isEmpty, !mediaOrPronoun.isEmpty { pauseParts.append("(?:\(pauseVerb)) (?:\(mediaOrPronoun))") }
        if !stopMediaVerb.isEmpty, !medNoun.isEmpty { pauseParts.append("(?:\(stopMediaVerb)) \(media)") }

        let playExact = alt(\.sound_play_exact), playVerb = alt(\.sound_play_verb), playMediaVerb = alt(\.sound_play_media_verb)
        var playParts: [String] = []
        if !playExact.isEmpty { playParts.append("(?:\(playExact))") }
        if !playVerb.isEmpty, !mediaOrPronoun.isEmpty { playParts.append("(?:\(playVerb)) (?:\(mediaOrPronoun))") }
        if !playMediaVerb.isEmpty, !medNoun.isEmpty { playParts.append("(?:\(playMediaVerb)) \(media)") }

        var soundNumbers: [String: Int] = [:]
        for cfg in lists {
            for (k, v) in cfg.sound_numbers { soundNumbers[k.lowercased()] = v }
        }

        let fullScreenOn = alt(\.fullscreen_on), fullScreenOff = alt(\.fullscreen_off), closeTab = alt(\.close_tab)

        return PhrasePatterns(
            askPrefix: askPrefix, askSuffix: askSuffix,
            siteMatchers: siteMatchers, searchForms: searchForms, searchMore: searchMore,
            sitePattern: sitePattern,
            switchApp: switchApp,
            fullScreenOn: fullScreenOn.isEmpty ? "(?!)" : fullScreenOn,
            fullScreenOff: fullScreenOff.isEmpty ? "(?!)" : fullScreenOff,
            closeTab: closeTab.isEmpty ? "(?!)" : closeTab,
            soundIfPlaying: soundIfPlaying,
            soundUpForms: upForms, soundDownForms: downForms,
            soundLevel: soundLevel,
            soundMute: muteParts.isEmpty ? "(?!)" : muteParts.joined(separator: "|"),
            soundUnmute: unmuteParts.isEmpty ? "(?!)" : unmuteParts.joined(separator: "|"),
            soundPause: pauseParts.isEmpty ? "(?!)" : pauseParts.joined(separator: "|"),
            soundPlay: playParts.isEmpty ? "(?!)" : playParts.joined(separator: "|"),
            soundBy: byWord.isEmpty ? "(?!)" : #"(?i) (?:"# + byWord + #") (\w+)"#,
            soundSmallMod: smallMod.isEmpty ? "(?!)" : #"(?i)\b(?:"# + smallMod + #")\b"#,
            soundBigMod: bigMod.isEmpty ? "(?!)" : #"(?i)\b(?:"# + bigMod + #")\b"#,
            soundNumbers: soundNumbers
        )
    }()

    private static let spellOut: NumberFormatter = {
        let f = NumberFormatter()
        f.numberStyle = .spellOut
        f.locale = Locale(identifier: "en_US")
        return f
    }()

    /// The one tool call that does what was asked, or nil when the model has to work it out.
    static func call(for task: String, mode: Mode = .hostCurrent) -> ToolCall? {
        if let page = pageToOpen(task) ?? search(task) ?? site(task) { return ToolCall("open_app", page) }
        if let app = appToOpen(task) ?? appToSwitchTo(task) { return ToolCall("open_app", ["name": app]) }
        if let on = fullScreen(task) { return ToolCall("full_screen", ["on": on]) }
        if closeTab(task) { return ToolCall("hotkey", ["keys": mode == .vmLinux ? "ctrl+w" : "cmd+w"]) }
        return sound(task).map { ToolCall("sound", $0) }
    }

    static func closeTab(_ task: String) -> Bool { ask(task, phrases.closeTab) != nil }

    private static func ask(_ task: String, _ pattern: String) -> [String?]? {
        task.trimmed.match("(?i)^" + phrases.askPrefix + "(?:" + pattern + ")" + phrases.askSuffix + #"[.!?]*$"#)
    }

    // MARK: Search

    /// The arguments of open_app for "search YouTube for lofi in Safari". Without a browser the default one is used.
    static func search(_ task: String) -> [String: String]? {
        for f in phrases.searchForms {
            guard let m = ask(task, f.pattern), let named = m[f.site], let words = m[f.query] else { continue }
            let query = words.trimmingCharacters(in: CharacterSet(charactersIn: " \"“”«»"))
            guard !query.isEmpty, query.split(separator: " ").count <= 12, !phrases.searchMore.contains(where: { query.has("(?i)" + $0) }),
                var address = phrases.siteMatchers.first(where: { named.has("(?i)^(\($0.pattern))$") })?.address,
                let encoded = query.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn: "-._~").union(.alphanumerics).intersection(CharacterSet(charactersIn: "\0"..."\u{7F}")))
            else { return nil }
            if query.has(#"\p{Cyrillic}"#) { address = address.replacingOccurrences(of: "en.wikipedia", with: "ru.wikipedia") }
            let browsers = m.enumerated().filter { ![0, f.site, f.query].contains($0.offset) }.compactMap(\.element)
            guard browsers.count <= 1 else { return nil }
            var args = ["url": address + encoded]
            if let b = browsers.first { args["name"] = b }
            return args
        }
        return nil
    }

    /// "open YouTube in Brave". Without a browser it could be an app.
    static func site(_ task: String) -> [String: String]? {
        guard let m = ask(task, phrases.sitePattern), let named = m[1], let b = m[2],
            let page = phrases.siteMatchers.first(where: { named.has("(?i)^(\($0.pattern))$") }).flatMap({ URL(string: $0.address) }), let host = page.host
        else { return nil }
        return ["name": b, "url": "https://\(host)/"]
    }

    // MARK: Apps

    /// The name in "switch to Safari". It may turn out not to be an app.
    static func appToSwitchTo(_ task: String) -> String? {
        guard let app = ask(task, phrases.switchApp)?.dropFirst().compactMap({ $0 }).first else { return nil }
        return isName(app) ? app : nil
    }

    static func fullScreen(_ task: String) -> Bool? {
        if ask(task, phrases.fullScreenOff) != nil { return false }
        return ask(task, phrases.fullScreenOn) != nil ? true : nil
    }

    // MARK: Sound

    /// The arguments of the sound tool.
    static func sound(_ task: String) -> JSON? {
        // "turn it up" could also mean the brightness, unless something is playing.
        let sure: JSON = task.has(phrases.soundIfPlaying) ? ["if_playing": true] : [:]
        func with(_ args: JSON) -> JSON { args.merging(sure) { a, _ in a } }

        for (sign, forms) in [(1, phrases.soundUpForms), (-1, phrases.soundDownForms)] where !forms.isEmpty {
            if ask(task, forms.joined(separator: "|")) != nil { return step(task).map { with(["change": sign * $0]) } }
        }
        if let n = ask(task, phrases.soundLevel)?.dropFirst().compactMap({ $0 }).first.flatMap(number) { return ["volume": n] }
        if ask(task, phrases.soundMute) != nil { return with(["mute": true]) }
        if ask(task, phrases.soundUnmute) != nil { return with(["mute": false]) }
        if ask(task, phrases.soundPause) != nil { return ["play": false] }
        if ask(task, phrases.soundPlay) != nil { return ["play": true] }
        return nil
    }
    /// How many percent louder or quieter.
    private static func step(_ task: String) -> Int? {
        if let said = task.match(phrases.soundBy)?[1] { return number(said).flatMap { $0 > 0 ? $0 : nil } }
        return task.has(phrases.soundSmallMod) ? 5 : task.has(phrases.soundBigMod) ? 25 : 10
    }
    /// A percentage in digits or words.
    private static func number(_ s: String) -> Int? {
        let s = s.lowercased().replacingOccurrences(of: " ", with: "-")
        return (Int(s) ?? phrases.soundNumbers[s] ?? spellOut.number(from: s)?.intValue).flatMap { (0...100).contains($0) ? $0 : nil }
    }
}
