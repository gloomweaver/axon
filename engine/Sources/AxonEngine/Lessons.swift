import Foundation

/// The way Axon took through one request. What worked becomes a short memory of the app or site.
///
/// No model writes it, and it holds only names of controls made of words that interfaces use (`Words.isPlain`), key presses, and the
/// address of a search. So nothing that somebody typed, wrote or is called can be in it, and a page cannot put sentences into it. It is
/// only given out again for the app or site it came from.
struct Trail {
    /// The words of the request.
    private let asked: Set<String>
    init(_ task: String = "") { asked = Set(Words.split(task)) }
    private var steps: [(place: Memory.Place, text: String?)] = [], typed: [(place: Memory.Place, text: String)] = []
    /// The address that opens a search on a site.
    private var direct: (site: String, address: String)?
    private var labels: Set<String> = [], closed = false
    static let longest = 6

    /// Learns nothing from this request.
    mutating func close() { closed = true; steps = []; typed = []; direct = nil }

    private static let privateBrowsingPattern: String = {
        let words = Array(Set(LanguageConfig.all.flatMap(\.lesson_private_browsing)))
            .sorted { $0.count > $1.count || ($0.count == $1.count && $0 < $1) }
            .map { NSRegularExpression.escapedPattern(for: $0) }
            .joined(separator: "|")
        return words.isEmpty ? "(?!)" : #"(?i)\b(?:"# + words + #")\b"#
    }()
    private static let addressBarPattern: String = {
        let exact = Array(Set(LanguageConfig.all.flatMap(\.lesson_address_bar))).map { NSRegularExpression.escapedPattern(for: $0) }
        let prefixes = Array(Set(LanguageConfig.all.flatMap(\.lesson_address_bar_prefixes))).map { NSRegularExpression.escapedPattern(for: $0) + #"\w*"# }
        let all = (exact + prefixes).sorted { $0.count > $1.count || ($0.count == $1.count && $0 < $1) }.joined(separator: "|")
        return all.isEmpty ? "(?!)" : #"(?i)\b(?:"# + all + #")\b"#
    }()
    private static let privateHostsPattern: String = {
        let words = Array(Set(LanguageConfig.all.flatMap(\.lesson_private_hosts)))
            .sorted { $0.count > $1.count || ($0.count == $1.count && $0 < $1) }
            .map { NSRegularExpression.escapedPattern(for: $0) }
            .joined(separator: "|")
        return words.isEmpty ? "(?!)" : "(?i)" + words
    }()

    /// `page` is the address of the web page in the window.
    mutating func saw(_ app: AppRef, _ elements: some Sequence<Element>, _ text: String, page: URL?) {
        guard !closed else { return }
        let secret = elements.contains { $0.role == "SecureTextField" }
        if secret || Self.isPrivate(app, page?.host) || text.has(Self.privateBrowsingPattern) { return close() }
        labels.formUnion(elements.map(\.label))
        // The last one counts, because the way there can lead through a search engine.
        if let page, let site = page.host.map(Memory.Place.host), let a = Self.search(page, typed.filter { $0.place.site == site }.map(\.text), asked, app: app.name) { direct = (site, a) }
    }
    /// An action that worked, in the place where it began.
    mutating func did(_ c: ToolCall, _ e: Element?, at place: Memory.Place?) {
        guard !closed else { return }
        guard c.name != "run_shell" else { return close() }
        guard ["click", "type", "hotkey"].contains(c.name), let place else { return }
        // The address field belongs to the browser, not to the site.
        if place.site != nil, let l = e?.label, l.has(Self.addressBarPattern) { return }
        if c.name == "type", let t = c.args["text"] as? String { typed.append((place, t)) }
        steps.append((place, Self.describe(c, e, place)))
    }

    /// What to remember of a request that went well. Nil when there is nothing that helps next time.
    func lesson(_ task: String) -> Memory? {
        guard !closed else { return nil }
        let wanted = Words.Bag(task).meanings, does = wanted.intersection(Words.actions)
        if let d = direct, Self.isPlain(site: d.site), does.contains("search") {
            // A search that ended on another site than the one asked for did not work, whatever the model says.
            let named = Self.sites(in: task)
            guard named.isEmpty || named.contains(where: { d.site == $0 || d.site.hasSuffix(".\($0)") || $0.hasSuffix(".\(d.site)") }) else { return nil }
            return Memory(own: false, place: .init(site: d.site), text: "In \(d.site): the address \(d.address) opens a search directly, with your words in place of WORDS.", about: "search")
        }
        guard !does.isEmpty, let place = steps.first?.place, steps.count <= Self.longest, steps.allSatisfy({ $0.place.same(place) }) else { return nil }
        if let s = place.site, !Self.isPlain(site: s) { return nil }
        // Where a step names something of the person's own, the way ends.
        var way: [String] = []
        for s in steps.map(\.text).prefix(while: { $0 != nil }).compactMap({ $0 }) where s != way.last { way.append(s) }
        guard way.contains(where: { $0.contains("\"") || $0.contains("+") }) else { return nil } // the rest is plain to see
        let here = Words.Bag("\(way.joined(separator: " ")) \(place.name)").meanings
        let about = does.union(wanted.intersection(here)).sorted().joined(separator: " ")
        let p =
            place.site == nil
            ? place
            : {
                var p = Memory.Place(site: place.site); p.linux = place.linux; return p
            }()
        let m = Memory(own: false, place: p, text: "In \(place.name): \(way.joined(separator: ", then ")).", about: about)
        return m.text.count <= Memory.longest ? m : nil
    }
    /// Whether the controls that a memory names were there.
    func confirms(_ m: Memory) -> Bool {
        guard !closed, let r = try? NSRegularExpression(pattern: #""([^"]+)""#) else { return true }
        return r.matches(in: m.text, range: NSRange(m.text.startIndex..., in: m.text)).allSatisfy { Range($0.range(at: 1), in: m.text).map { labels.contains(String(m.text[$0])) } ?? true }
    }

    private static func describe(_ c: ToolCall, _ e: Element?, _ place: Memory.Place) -> String? {
        if c.name == "hotkey" {
            let k = "\(c.args["keys"] ?? "")".lowercased().replacingOccurrences(of: " ", with: "")
            guard k.has(#"^(?:(?:cmd|command|ctrl|control|alt|opt|option|shift)\+)+[a-z0-9,./]$|^(?:return|enter|escape|esc|tab|space|up|down|left|right)$"#) else { return nil }
            // Return can send a message.
            if k.has("^(?:return|enter)$"), place.name.has(Gates.messaging) { return nil }
            return "press \(k)"
        }
        guard let e else { return c.name == "type" ? "type with the keyboard, without an id" : nil }
        if e.label.isEmpty, c.name == "type", e.role.has("^[A-Za-z]{1,30}$") { return "type into the \(e.role)" }
        // What sends, buys or deletes something is never part of a way.
        guard Words.isPlain(e.label), !e.label.has(Gates.riskyLabel), e.role.has("^[A-Za-z]{1,30}$") else { return nil }
        return "\(c.name == "type" ? "type into" : "click") \(e.role) \"\(e.label)\""
    }
    /// The sites that a request names, such as example.com.
    private static func sites(in task: String) -> [String] {
        guard let r = try? NSRegularExpression(pattern: #"(?<![\w@.-])(?:[a-z0-9-]+\.)+[a-z]{2,}(?![\w-])"#, options: .caseInsensitive) else { return [] }
        return r.matches(in: task, range: NSRange(task.startIndex..., in: task)).compactMap { Range($0.range, in: task).map { Memory.Place.host(String(task[$0]).lowercased()) } }
    }
    private static func isPrivate(_ app: AppRef, _ host: String?) -> Bool {
        [Gates.sensitiveBundles, Gates.passwordApps].contains { app.bundleID.has($0) } || app.name.has(Gates.sensitiveNames) || app.name.has(Gates.passwordApps)
            || host?.has(Gates.sensitiveNames) == true
            || host?.has(privateHostsPattern) == true
    }
    /// A name in front of a domain can be a person's, and the sites next to it somebody else's.
    static func isPlain(site: String) -> Bool {
        var parts = site.split(separator: ".").map(String.init)
        guard parts.count > 1, site.has(#"^[a-z0-9.-]+$"#), parts.last?.has("^[a-z]{2,}$") == true else { return false }
        parts.removeLast(parts.count > 2 && parts[parts.count - 1].count == 2 && parts[parts.count - 2].count <= 3 ? 3 : 2)
        return parts.allSatisfy { Words.isPlain($0) || ["m", "en", "ru", "docs", "drive", "app", "web"].contains($0) }
    }
    /// The address of a search with the words taken out. Everything else in the address must be plain, and other parts of the query go.
    static func search(_ page: URL, _ typed: [String], _ asked: Set<String> = [], app: String = "") -> String? {
        guard page.scheme == "https", let host = page.host, page.user == nil, page.port == nil else { return nil }
        let words = Set(typed.map { $0.trimmed.lowercased() }.filter { !$0.isEmpty })
        /// Whether it is what was typed, or made of words of the request that are not just the name of the site or the browser.
        func isWanted(_ v: String) -> Bool {
            let v = v.replacingOccurrences(of: "+", with: " ").trimmed.lowercased(), parts = Set(Words.split(v))
            return words.contains(v) || !parts.isEmpty && parts.isSubset(of: asked) && !parts.isSubset(of: Set(Words.split("\(host) \(app)")))
        }
        func isPlain(_ path: [String]) -> Bool { path.count <= 3 && path.allSatisfy { $0.has("^[a-z]$") || $0 == "wiki" || Words.isPlain($0) && $0.has("^[A-Za-z_-]+$") } }
        var path = page.path.split(separator: "/").map(String.init)
        if let key = URLComponents(url: page, resolvingAgainstBaseURL: false)?.queryItems?.filter({ $0.value.map(isWanted) == true }).max(by: {
            Words.split($0.value ?? "").count < Words.split($1.value ?? "").count
        })?.name, key.has("^[A-Za-z_]{1,20}$"), isPlain(path) {
            return "https://\(host)/\(path.joined(separator: "/"))?\(key)=WORDS"
        }
        // Some sites have the words in the path, such as /wiki/Red_bicycle.
        guard path.count > 1, let last = path.popLast(), isWanted(last), isPlain(path) else { return nil }
        return "https://\(host)/\(path.joined(separator: "/"))/WORDS"
    }
}
