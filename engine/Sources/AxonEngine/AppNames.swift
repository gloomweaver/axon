import Foundation

/// Speech recognition does not know the names of the person's apps: "Ghostty" comes out as "ghost tea". After a word such
/// as "open", this replaces words that sound like an installed app with its real name.
public struct SpokenAppNames: Sendable {
    private let names: [(name: String, key: String)]
    public init(_ names: [String]) { self.names = names.map { ($0, Self.key($0)) }.filter { $0.1.count > 2 } }

    public static func installed() -> SpokenAppNames {
        let folders = ["/Applications", "/Applications/Utilities", "/System/Applications", "/System/Applications/Utilities", NSHomeDirectory() + "/Applications"]
        let files = folders.flatMap { (try? FileManager.default.contentsOfDirectory(atPath: $0)) ?? [] }
        return SpokenAppNames(files.filter { $0.hasSuffix(".app") }.map { String($0.dropLast(4)) })
    }

    private static let verbPattern: String = {
        let verbs = Array(Set(LanguageConfig.all.flatMap(\.app_fix_verbs)))
            .sorted { $0.count > $1.count || ($0.count == $1.count && $0 < $1) }
            .map { NSRegularExpression.escapedPattern(for: $0) }
        guard !verbs.isEmpty else { return "(?!)" }
        let articles = Array(Set(LanguageConfig.all.flatMap(\.article)))
            .sorted { $0.count > $1.count }
            .map { NSRegularExpression.escapedPattern(for: $0) }
        let optArticle = articles.isEmpty ? "" : #"(?:(?:"# + articles.joined(separator: "|") + #")\s+)?"#
        return #"(?i)\b(?:"# + verbs.joined(separator: "|") + #")\b\W+"# + optArticle
    }()

    public func fix(_ text: String) -> String {
        guard let verb = text.range(of: Self.verbPattern, options: .regularExpression) else { return text }
        var words: [Range<String.Index>] = []
        text.enumerateSubstrings(in: verb.upperBound..., options: .byWords) { _, r, _, stop in
            words.append(r); stop = words.count == 4
        }
        var best: (miss: Int, name: String, end: String.Index)?
        for last in words {
            let k = Self.key(String(text[verb.upperBound..<last.upperBound]))
            for (name, key) in names where key.first == k.first {
                let miss = Self.distance(k, key)
                // Of equally good names, the one that covers more words is the more specific.
                if miss <= key.count / 5, miss <= best?.miss ?? .max { best = (miss, name, last.upperBound) }
            }
        }
        return best.map { text.replacingCharacters(in: verb.upperBound..<$0.end, with: $0.name) } ?? text
    }

    /// Roughly how a name sounds: "Ghostty", "ghosty" and "ghost tea" become the same.
    static func key(_ s: String) -> String {
        var k = s.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en")).filter { $0.isLetter || $0.isNumber }
        for (a, b) in [("gh", "g"), ("ph", "f"), ("ck", "k"), ("ea", "i"), ("ee", "i"), ("x", "ks"), ("c", "k"), ("q", "k"), ("y", "i"), ("z", "s")] { k = k.replacingOccurrences(of: a, with: b) }
        return k.replacing(#"(.)\1+"#, with: "$1")
    }
    private static func distance(_ a: String, _ b: String) -> Int {
        let b = Array(b)
        var row = Array(0...b.count)
        for (i, x) in a.enumerated() {
            var corner = i
            row[0] = i + 1
            for (j, y) in b.enumerated() { (corner, row[j + 1]) = (row[j + 1], min(row[j + 1] + 1, row[j] + 1, corner + (x == y ? 0 : 1))) }
        }
        return row[b.count]
    }
}
