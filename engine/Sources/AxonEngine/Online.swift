import Foundation

/// Requests for something on the web that name no site, such as "show me a video of a waterfall". The model says what kind of thing is wanted, and this knows where that is.
@MainActor
final class Online {
    /// Videos that were opened already, so that "another one" is a new one.
    private var shown: Set<String> = []

    /// The hidden display and Linux cannot open a page by its address yet.
    nonisolated static func works(in mode: Mode) -> Bool { mode == .hostCurrent || mode == .vmMacOS }
    nonisolated static let tool = Tool(
        name: "find_online",
        description:
            "Find something for the user on the web: a video, music, pictures, a place on a map, the weather, news, a product or any other information. Use it when the user wants a thing and names no app, site or file, or only a browser or YouTube. One call does everything: it opens the browser and the right site, searches, and starts the video or music, also in full screen. So never open the browser or YouTube first. The same video or music again gives another one. Never use it when the user names another site, such as example.com or Wikipedia: open that site.",
        schema: [
            "type": "object",
            "properties": [
                "kind": ["type": "string", "enum": places.map(\.kind) + ["other"]] as JSON,
                "query": ["type": "string", "description": "What to look for, in the user's own language, without words such as open, play or show."],
                "browser": ["type": "string", "description": "Only when the user names a browser."],
                "full_screen": ["type": "boolean", "description": "Show the video in full screen. Only when the user asks for it."],
                "only_wish": ["type": "boolean", "description": "True when this call does all that the user asked for. False when they asked a question, or when another step is left."],
            ] as JSON, "required": ["kind", "query", "only_wish"],
        ])

    /// The sites that are used when the user names none.
    nonisolated private static let places: [(kind: String, address: String)] = [
        ("video", "https://www.youtube.com/results?search_query="), ("music", "https://www.youtube.com/results?search_query="),
        ("pictures", "https://www.google.com/search?udm=2&q="), ("map", "https://www.google.com/maps/search/?api=1&query="),
        ("weather", "https://www.google.com/search?q="), ("news", "https://www.google.com/search?tbm=nws&q="), ("product", "https://www.google.com/search?udm=28&q="),
    ]
    nonisolated private static let elsewhere = "https://www.google.com/search?q="
    nonisolated private static let weatherWords: String = {
        let w = LanguageConfig.all.flatMap(\.online_weather).map { NSRegularExpression.escapedPattern(for: $0) }
        return w.isEmpty ? "(?!)" : "(?i)" + w.joined(separator: "|")
    }()
    nonisolated private static let genericBrowser: String = {
        let w = LanguageConfig.all.flatMap(\.online_generic_browser).map { NSRegularExpression.escapedPattern(for: $0) }
        return "(?i)youtube" + (w.isEmpty ? "" : "|^(?:" + w.joined(separator: "|") + ")$")
    }()
    nonisolated private static let pauseButton: String = {
        let w = LanguageConfig.all.flatMap(\.online_pause_button).map { NSRegularExpression.escapedPattern(for: $0) }
        return w.isEmpty ? "(?!)" : #"(?i)^(?:"# + w.joined(separator: "|") + #")\b.*\bk\b"#
    }()
    nonisolated private static let playButton: String = {
        let w = LanguageConfig.all.flatMap(\.online_play_button).map { NSRegularExpression.escapedPattern(for: $0) }
        return w.isEmpty ? "(?!)" : #"(?i)^(?:"# + w.joined(separator: "|") + #")\b.*\bk\b"#
    }()
    /// An unknown kind is searched like any other information.
    nonisolated static func address(_ kind: String, _ query: String) -> String {
        var q = query.trimmed
        if kind == "weather", !q.has(weatherWords) { q = (q.has(#"\p{Cyrillic}"#) ? "погода " : "weather ") + q }
        let ascii = CharacterSet(charactersIn: "\0"..."\u{7F}").intersection(.alphanumerics).union(CharacterSet(charactersIn: "-._~"))
        return (places.first { $0.kind == kind }?.address ?? elsewhere) + (q.trimmed.addingPercentEncoding(withAllowedCharacters: ascii) ?? "")
    }

    private static let browsers =
        #"^(com\.apple\.Safari|com\.google\.Chrome|org\.mozilla\.firefox|com\.microsoft\.edgemac|com\.brave\.Browser|company\.thebrowser\.Browser|com\.operasoftware\.Opera|com\.vivaldi\.Vivaldi|com\.kagi\.kagimacOS)$"#

    func open(_ args: JSON, on target: ToolClient) async throws -> ToolOutput {
        let kind = "\(args["kind"] ?? "")", query = "\(args["query"] ?? "")", named = (args["browser"] as? String ?? "").trimmed
        guard !query.trimmed.isEmpty || kind == "weather" else { return ToolOutput("find_online needs what to look for.", isError: true) }
        let plays = ["video", "music"].contains(kind), search = Self.address(kind, query)
        // What plays now would go on in its own tab, under the new sound.
        async let quiet = plays ? try? target.call("sound", ["play": false, "if_playing": true]) : nil
        let found = plays ? await Self.videos(search) : []
        _ = await quiet
        try Task.checkCancellation()
        let video = found.first { !shown.contains($0) } ?? found.first
        let page = video.map { "https://www.youtube.com/watch?v=\($0)" } ?? search
        var open: JSON = ["url": page]
        if !named.isEmpty, !named.has(Self.genericBrowser) {
            open["name"] = named
        } else if let front = try? await target.call("frontmost_app", [:]).structured, (front["bundle_id"] as? String ?? "").has(Self.browsers) {
            open["name"] = front["name"] // the one in use, otherwise the default one opens
        }
        var out = try await target.call("open_app", open)
        guard !out.isError else { return ToolOutput("\(out.text) The address is \(page)", isError: true) }
        let alone = args["only_wish"] as? Bool == true, russian = query.has(#"\p{Cyrillic}"#)
        func finish(_ answer: String) { out.structured = (out.structured ?? [:]).merging(["answer": answer]) { $1 } }
        guard plays else {
            // The weather is always a question.
            if alone, kind != "weather", kind != "other", try await Self.shows(query, out.structured?["name"] as? String, on: target) {
                finish(russian ? "Вот что нашлось: \(query.trimmed)." : "Here is what I found for \(query.trimmed).")
            } else {
                out.text += "\nThe user can see the page. Answer their question from it. If they asked none, you are done."
            }
            return out
        }
        guard let video else { out.text += "\nThese are search results. Click the first video that is not an ad."; return out }
        shown.insert(video)
        let browser = out.structured?["name"] as? String, playing = try await Self.play(browser, on: target)
        if playing { out.text += "\nIt is playing." }
        var full: ToolOutput?
        if args["full_screen"] as? Bool == true {
            // Pressed in the first moment of a video, the button does nothing, and often not later either.
            if playing { try await Task.sleep(for: .milliseconds(800)) }
            full = try await FullScreen.set(true, app: browser, on: target)
            out.text += "\n\(full!.text)"
        }
        if playing, full?.isError != true, alone {
            let music = kind == "music"
            finish(
                russian
                    ? "\(music ? "Музыка играет" : "Видео идёт")\(full == nil ? "" : " на весь экран")." : "\(music ? "The music" : "The video") is playing\(full == nil ? "" : " in full screen").")
        }
        return out
    }
    /// Whether the browser shows results. Their title has the words that were looked for. An error or a check for robots has only the address.
    private static func shows(_ query: String, _ browser: String?, on target: ToolClient) async throws -> Bool {
        guard let browser else { return false }
        let end = Date(timeIntervalSinceNow: 5)
        while Date() < end {
            let title = try await target.call("get_ui_tree", ["app_name": browser]).text.components(separatedBy: "\n").first { $0.trimmed.hasPrefix("Window ") } ?? ""
            if !title.contains("://"), title.localizedCaseInsensitiveContains(query.trimmed.prefix(40)) { return true }
            try await Task.sleep(for: .milliseconds(200))
        }
        return false
    }
    /// Browsers often open a video paused. Only the player's own button is pressed, so never an ad.
    private static func play(_ browser: String?, on target: ToolClient) async throws -> Bool {
        guard let browser else { return false }
        let end = Date(timeIntervalSinceNow: 15)
        var pressed = 0
        while Date() < end {
            try await Task.sleep(for: .milliseconds(300)) // the page from before may still be there
            let screen = try await target.call("get_ui_tree", ["app_name": browser])
            let buttons = (screen.structured?["elements"] as? [JSON] ?? []).filter { $0["role"] as? String == "Button" }
            func button(_ pattern: String) -> JSON? { buttons.first { ($0["label"] as? String ?? "").has(pattern) } }
            if button(pauseButton) != nil { return true }
            if pressed < 3, let b = button(playButton) {
                pressed += 1
                _ = try await target.call("click", ["id": elementID(b["id"])])
            }
        }
        return false
    }

    /// The real results of a YouTube search. Ads and short clips have other names in the page.
    nonisolated static func videos(in page: String) -> [String] {
        page.components(separatedBy: #""videoRenderer":{"videoId":""#).dropFirst().compactMap { $0.match(#"^([\w-]{11})""#)?[1] }
    }
    private static func videos(_ search: String) async -> [String] {
        guard let url = URL(string: search) else { return [] }
        var r = URLRequest(url: url, timeoutInterval: 6)
        r.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
        let session = URLSession(configuration: .ephemeral) // keeps no cookies
        defer { session.finishTasksAndInvalidate() }
        return (try? await session.data(for: r)).map { videos(in: String(decoding: $0.0, as: UTF8.self)) } ?? []
    }
}
