import Foundation

public struct InstalledApp: Equatable {
    /// `opens` is what starts it: the path of a Mac app, or the command of a Linux app.
    public var name: String, opens: String, isBrowser: Bool, isRunning: Bool, otherNames: [String]
    public init(_ name: String, opens: String = "", isBrowser: Bool = false, isRunning: Bool = false, otherNames: [String] = []) {
        self.name = name; self.opens = opens; self.isBrowser = isBrowser; self.isRunning = isRunning; self.otherNames = otherNames
    }
}

/// Finds the app somebody means by a short, misspelled or misheard name, also when they say it in Russian.
public enum AppNames {
    public enum Match: Equatable {
        case one(InstalledApp)
        case several([String])
        /// Names that sound a little like it, but not enough to open one unasked.
        case none(near: [String])
    }

    /// `forPage` prefers browsers when several apps fit. `translations` reads the names an app has in other languages, which takes longer, so it is asked last.
    public static func match(_ said: String, in apps: [InstalledApp], browser: InstalledApp? = nil, forPage: Bool = false, translations: (InstalledApp) -> [String] = { _ in [] }) -> Match {
        let want = words(said), letters = want.joined()
        guard !want.isEmpty else { return .none(near: []) }
        func pick(_ fits: (InstalledApp) -> Bool) -> Match? {
            var found = apps.filter(fits)
            for better in [forPage ? \InstalledApp.isBrowser : nil, \.isRunning].compactMap({ $0 }) where found.count > 1 {
                let some = found.filter { $0[keyPath: better] }
                if !some.isEmpty { found = some }
            }
            return found.count > 1 ? .several(found.map(\.name)) : found.first.map(Match.one)
        }
        if let m = pick({ words($0.name) == want }) { return m }
        if let browser, browserWords.contains(want.joined(separator: " ")) { return .one(browser) }
        if let m = pick({ contains(words($0.name), want) }) ?? pick({ letters.count > 2 && abbreviates(letters[...], words($0.name)[...]) }) { return m }
        let stems = want.map(stem)
        if let m = pick({ ($0.otherNames + translations($0)).contains { words($0).map(stem) == stems } }) { return m }
        let sounding = apps.compactMap { a in ([a.name] + words(a.name)).compactMap { soundsLike(said, $0) }.min().map { (a.name, $0) } }
        if let best = sounding.map(\.1).min(), let m = pick({ a in sounding.contains { $0 == (a.name, best) } }) { return m }
        // "Chrome browser" is Google Chrome.
        let rest = want.filter { !browserWords.contains($0) }
        if !rest.isEmpty, rest.count < want.count { return match(rest.joined(separator: " "), in: apps, forPage: true, translations: translations) }
        return .none(near: closest(said, in: apps.map(\.name)))
    }

    private static let browserWords: Set<String> = ["browser", "web browser", "internet browser", "default browser", "my browser", "браузер", "браузере", "браузер по умолчанию"].reduce(into: []) { $0.insert(words($1).joined(separator: " ")) }
    private static let browsers = ["Safari", "Google Chrome", "Chromium", "Firefox", "Microsoft Edge", "Brave Browser", "Opera", "Vivaldi", "Arc"].map { InstalledApp($0) }
    /// Whether this is the name of a well-known browser, installed or not.
    public static func isBrowser(_ said: String) -> Bool { if case .one = match(said, in: browsers) { true } else { false } }

    static func words(_ s: String) -> [String] {
        var w = s.lowercased().folding(options: .diacriticInsensitive, locale: nil).split { !$0.isLetter && !$0.isNumber }.map(String.init)
        if w.count > 1, w.last == "app" { w.removeLast() }
        if w.count > 1, w.first == "the" { w.removeFirst() }
        return w
    }
    private static func contains(_ all: [String], _ part: [String]) -> Bool { all.count >= part.count && (0...(all.count - part.count)).contains { Array(all[$0..<($0 + part.count)]) == part } }
    /// "vscode" for Visual Studio Code and "calc" for Calculator: the start of every word, in order.
    private static func abbreviates(_ s: Substring, _ words: ArraySlice<String>) -> Bool {
        guard let first = words.first else { return s.isEmpty }
        return (1...max(1, s.count)).contains { n in first.hasPrefix(s.prefix(n)) && s.count >= n && abbreviates(s.dropFirst(n), words.dropFirst()) }
    }
    /// Russian changes the end of a word: "Почта" becomes "открой почту".
    private static func stem(_ w: String) -> String {
        guard isCyrillic(w), w.count > 3 else { return w }
        return String(w.reversed().drop { "аеиоуыьэюя".contains($0) }.reversed())
    }
    private static func isCyrillic(_ s: String) -> Bool { s.unicodeScalars.contains { (0x400...0x4FF).contains($0.value) } }
    private static let latin: [Character: String] = [
        "а": "a", "б": "b", "в": "v", "г": "g", "д": "d", "е": "e", "ж": "zh", "з": "z", "и": "i", "к": "k", "л": "l", "м": "m", "н": "n", "о": "o", "п": "p", "р": "r", "с": "s", "т": "t",
        "у": "u", "ф": "f", "х": "kh", "ц": "ts", "ч": "ch", "ш": "sh", "щ": "sh", "ъ": "", "ы": "y", "ь": "", "э": "e", "ю": "yu", "я": "ya",
    ]
    private static func plain(_ s: String) -> [Character] { words(s).joined().flatMap { latin[$0].map(Array.init) ?? [$0] } }

    /// The consonants, with letters that sound alike made equal.
    private static func sound(_ s: [Character]) -> [Character] {
        var out: [Character] = []
        for c in s.flatMap({ $0 == "x" ? ["k", "s"] : [$0] }) where c.isLetter && !"aeiouyh".contains(c) {
            let c: Character = "ckq".contains(c) ? "k" : c == "z" ? "s" : c == "w" ? "v" : c
            if out.last != c { out.append(c) }
        }
        return out
    }
    private static func distance(_ a: [Character], _ b: [Character]) -> Int {
        var row = Array(0...b.count)
        for (i, x) in a.enumerated() {
            var corner = row[0]; row[0] = i + 1
            for (j, y) in b.enumerated() { (corner, row[j + 1]) = (row[j + 1], min(row[j] + 1, row[j + 1] + 1, corner + (x == y ? 0 : 1))) }
        }
        return row[b.count]
    }
    /// Close enough to open the app without asking: the same consonants, and mostly the same vowels. Russian spells the vowels of English names freely.
    /// Gives how many letters differ, or nil when it is not close.
    private static func soundsLike(_ said: String, _ name: String) -> Int? {
        let a = plain(said), b = plain(name), heard = sound(a)
        guard b.count > 3, !heard.isEmpty, heard == sound(b) else { return nil }
        let d = distance(a, b)
        return Double(d) / Double(max(a.count, b.count)) <= 0.34 || isCyrillic(said) && heard.count > 2 ? d : nil
    }
    static func closest(_ name: String, in all: [String]) -> [String] {
        let n = plain(name)
        func score(_ s: String) -> Double { let a = plain(s); return Double(distance(sound(n), sound(a)) + distance(n, a)) / Double(max(n.count, a.count, 1)) }
        // One word of a longer name has to fit better than the whole name.
        return all.map { a in (a, min(score(a), (words(a).filter { $0.count > 3 }.map(score).min() ?? 1) + 0.2)) }
            .filter { $0.1 <= 0.65 }.sorted { $0.1 < $1.1 }.prefix(3).map(\.0)
    }
}
