import AppKit
import Foundation
import NaturalLanguage

/// What the person says to wake Axon, and how speech recognition spells it in their voice.
public struct WakePhrase: Codable, Equatable, Sendable {
    public var text: String
    /// Other spellings that whisper gave for the person's own recordings.
    public var spellings: [String]
    public init(_ text: String, spellings: [String] = []) { self.text = text.replacing(#"\s+"#, with: " ").trimmed; self.spellings = spellings }
    public static let axon = WakePhrase("Axon")

    private static func alt(_ key: KeyPath<LanguageConfig, [String]>) -> String {
        Array(Set(LanguageConfig.all.flatMap { $0[keyPath: key] }))
            .sorted { $0.count > $1.count || ($0.count == $1.count && $0 < $1) }
            .map { NSRegularExpression.escapedPattern(for: $0) }
            .joined(separator: "|")
    }
    private static let greetingWords: String = alt(\.wake_greetings)
    private static let greeting: String = greetingWords.isEmpty ? "(?!)" : #"(?i)^\W*(?:(?:"# + greetingWords + #")\b\W*)?"#
    public var greets: Bool { !Self.greetingWords.isEmpty && text.has(#"(?i)^(?:"# + Self.greetingWords + #")\b\W*\w"#) }

    /// The text after the phrase, or nil when it was not said. A longer phrase may be off by a letter or two, but not by its first.
    public func after(_ said: String) -> String? {
        let isAxon = Self.key(text) == Self.key(Self.axon.text)
        if isAxon, let rest = afterName(said) { return rest }
        let names = ((isAxon ? [] : [text]) + spellings).map(Self.key).filter { !$0.isEmpty }
        let greeted = greets ? nil : said.range(of: Self.greeting, options: .regularExpression)?.upperBound
        let from = greeted ?? said.startIndex, count = text.split(separator: " ").count
        var best: (miss: Int, end: String.Index)?, heard = "", words = 0
        said.enumerateSubstrings(in: from..., options: .byWords) { word, range, _, stop in
            heard += word ?? ""; words += 1
            let k = Self.key(heard)
            for n in names where k.first == n.first {
                let d = Self.distance(k, n)
                if d <= n.count / 6, d < best?.miss ?? .max { best = (d, range.upperBound) }
            }
            stop = words > count
        }
        return best.map { String(said[$0.end...]).replacing(#"^\W+"#, with: "").trimmed }
    }
    /// Learns a spelling from a recording of nothing but the phrase. False when it is too far off to trust.
    public mutating func learn(_ said: String) -> Bool {
        if after(said) == "" { return true }
        let k = Self.key(said), n = Self.key(text)
        guard !k.isEmpty, Self.distance(k, n) <= max(1, n.count / 3) else { return false }
        spellings.append(said)
        return true
    }

    /// Reduces a spelling to roughly how it sounds, in Latin letters: "Джарвис" and "Jarvis" become the same.
    static func key(_ s: String) -> String {
        var k = (s.applyingTransform(.toLatin, reverse: false) ?? s).folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en"))
        k = String(k.filter { $0.isASCII && $0.isLetter })
        for (a, b) in [("dzh", "j"), ("dz", "j"), ("ph", "f"), ("kh", "h"), ("ck", "k"), ("x", "ks"), ("c", "k"), ("q", "k"), ("w", "v"), ("z", "s"), ("y", "i")] {
            k = k.replacingOccurrences(of: a, with: b)
        }
        return k.replacing(#"(.)\1+"#, with: "$1")
    }
    static func distance(_ a: String, _ b: String) -> Int {
        let b = Array(b)
        var row = Array(0...b.count)
        for (i, x) in a.enumerated() {
            var corner = i
            row[0] = i + 1
            for (j, y) in b.enumerated() { (corner, row[j + 1]) = (row[j + 1], min(row[j + 1] + 1, row[j] + 1, corner + (x == y ? 0 : 1))) }
        }
        return row[b.count]
    }

    public var cyrillic: Bool { text.has(#"\p{Cyrillic}"#) }
    /// The language to read unclear speech in. Latin letters say little about it, so those stay English.
    func language(in known: Set<String> = ["en", "ru"]) -> String {
        if cyrillic { return known.intersection(["ru", "uk", "bg", "be", "kk", "sr", "mk"]).sorted { a, _ in a == "ru" }.first ?? "ru" }
        return text.has(#"\p{Latin}"#) ? "en" : NLLanguageRecognizer.dominantLanguage(for: text)?.rawValue ?? "en"
    }

    public struct Advice: Equatable, Sendable { public let text: String, blocks: Bool }
    private static let reservedPattern: String = {
        let parts = [greetingWords, alt(\.steer_stop), #"(?:start |stop )?dictat(?:e|ion)"#].filter { !$0.isEmpty }
        return #"(?i)^(?:"# + parts.joined(separator: "|") + ")$"
    }()
    /// What is wrong with a phrase, before anyone spends time recording it.
    public var advice: Advice? {
        let letters = text.filter(\.isLetter).count, words = text.split(separator: " ")
        if letters == 0 { return Advice(text: "Type a phrase.", blocks: true) }
        if text.has(#"[^\p{L}\p{M}\s'’-]"#) { return Advice(text: "Use only letters. Write numbers as words.", blocks: true) }
        if letters < 3 { return Advice(text: "This is too short to tell apart from other speech.", blocks: true) }
        if words.count > 4 || letters > 24 { return Advice(text: "This is too long. Use one to three words.", blocks: true) }
        if text.has(Self.reservedPattern) {
            return Advice(text: "Axon already uses this as a command or a greeting.", blocks: true)
        }
        let sounds = (text.applyingTransform(.toLatin, reverse: false) ?? text).folding(options: .diacriticInsensitive, locale: nil).lowercased()
        if sounds.split(whereSeparator: { !"aeiouy".contains($0) }).count < 2 {
            return Advice(text: "One short syllable is easy to mistake for other words. Two or more work better.", blocks: false)
        }
        let checker = NSSpellChecker.shared
        let lang = language()
        if words.allSatisfy({ checker.checkSpelling(of: $0.lowercased(), startingAt: 0, language: lang, wrap: false, inSpellDocumentWithTag: 0, wordCount: nil).location == NSNotFound }) {
            return Advice(text: "These are everyday words, so Axon may also wake up when you say them in conversation.", blocks: false)
        }
        return nil
    }
}

/// The phrase in use. Without a file here, it is "Axon" and the model that comes with the app.
public struct WakeStore: Sendable {
    let folder: URL
    public init(_ folder: URL = Config.state.appendingPathComponent("wake")) { self.folder = folder }
    struct Saved: Codable { let phrase: WakePhrase, head: WakeHead }
    private var file: URL { folder.appendingPathComponent("phrase.plist") }

    /// The phrase in use, with the model for it unless that is the one that comes with the app.
    public var current: (phrase: WakePhrase, head: WakeHead?) { let s = load(); return (s?.phrase ?? .axon, s?.head) }
    func load() -> Saved? { (try? Data(contentsOf: file)).flatMap { try? PropertyListDecoder().decode(Saved.self, from: $0) } }
    /// One file, so the name and its model can never disagree.
    func save(_ s: Saved) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let e = PropertyListEncoder()
        e.outputFormat = .binary
        try e.encode(s).write(to: file, options: .atomic)
    }
    func clear() throws { if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) } }
}
