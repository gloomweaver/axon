import Foundation

/// Compares the words of a request with those of a memory. Per-language tables in `languages/<lang>.json` join words with
/// the same meaning, so this needs no model, no memory and almost no time.
enum Words {
    private static let meanings: [String: Set<String>] = {
        var all: [String: Set<String>] = [:]
        for cfg in LanguageConfig.all {
            for (meaning, words) in cfg.words_meanings {
                for w in words { all[stem(w), default: []].insert(meaning) }
            }
        }
        return all
    }()
    private static let common = Set(meanings.keys).union(LanguageConfig.all.flatMap(\.words_more).map { stem($0) })
    /// Words that say nothing about what a request is for.
    private static let empty = Set(LanguageConfig.all.flatMap(\.words_empty))

    static func split(_ s: String) -> [String] {
        s.lowercased().replacingOccurrences(of: "ё", with: "е").split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }
    static func stem(_ w: String) -> String {
        var w = w
        func cut(_ endings: [String], keep: Int) { if let e = endings.first(where: { w.hasSuffix($0) && w.count - $0.count >= keep }) { w.removeLast(e.count) } }
        if isCyrillic(w) {
            cut(
                ["ами", "ями", "ого", "его", "ому", "ему", "ыми", "ими", "ах", "ях", "ов", "ев", "ей", "ой", "ий", "ый", "ая", "яя", "ое", "ее", "ые", "ие", "ую", "юю", "ом", "ем", "ам", "ям", "ть"],
                keep: 3)
            cut(["а", "я", "о", "е", "и", "ы", "у", "ю", "ь", "й"], keep: 3)
        } else {
            if !w.hasSuffix("ss") { cut(["s"], keep: 3) }
            cut(["ing", "ed"], keep: 3)
            cut(["e"], keep: 3)
        }
        return w
    }
    private static func isCyrillic(_ w: String) -> Bool { w.unicodeScalars.contains { (0x400...0x4FF).contains($0.value) } }

    /// The words of a text that say something, and what they mean.
    struct Bag {
        let stems: Set<String>, meanings: Set<String>, sounds: Set<String>
        init(_ s: String) {
            let words = Words.split(s).filter { !Words.empty.contains($0) }
            stems = Set(words.map(Words.stem))
            meanings = stems.reduce(into: []) { $0.formUnion(Words.meanings[$1] ?? []) }
            sounds = Set(words.filter(Words.isCyrillic).compactMap(Words.sound))
        }
        /// Whether the text has this name, also when it is a Latin name in Cyrillic letters.
        func names(_ name: String) -> Bool {
            let words = Words.split(name).filter { !Words.empty.contains($0) }
            return !words.isEmpty
                && words.allSatisfy { w in
                    let s = Words.stem(w)
                    return stems.contains(s) || Words.sound(w).map(sounds.contains) == true || !meanings.isDisjoint(with: Words.names[s] ?? [])
                }
        }
        /// How much of a request is in this text. A word counts 1, and a word with only the same meaning less, because "open" fits too much.
        func overlap(_ request: Bag) -> Double {
            let same = stems.intersection(request.stems)
            let plain = same.filter { !Words.verbs.isSuperset(of: Words.meanings[$0] ?? [""]) }.count
            let covered = same.reduce(into: Set<String>()) { $0.formUnion(Words.meanings[$1] ?? []) }
            let nouns = meanings.intersection(request.meanings).subtracting(Words.verbs).subtracting(covered)
            let does = !meanings.intersection(request.meanings).intersection(Words.verbs).isEmpty
            return Double(plain + nouns.count) + (does ? 0.4 : 0)
        }
    }
    /// Meanings that say what to do, not with what.
    static let actions: Set<String> = [
        "search", "open", "create", "send", "delete", "save", "play", "pause", "next", "previous", "edit", "copy", "paste", "share", "show", "close", "sort", "select", "print", "translate",
    ]
    /// Meanings that are in most requests.
    private static let verbs: Set<String> = ["search", "open", "create", "show", "edit", "select", "done", "time", "page", "play", "next"]
    /// Apps are often called by what they are for, such as "почта" for Mail.
    private static let names: [String: Set<String>] = Dictionary(
        uniqueKeysWithValues: ["mail", "note", "calendar", "reminder", "music", "photo", "map", "file", "message", "weather", "news"].map { (stem($0), [$0]) })

    /// The consonants of a word in Latin letters, so that "ютуб" fits "youtube". Nil when too few are left to tell words apart.
    private static func sound(_ w: String) -> String? {
        var s = w
        if isCyrillic(s) {
            for (a, b) in [("ш", "s"), ("щ", "s"), ("ч", "c"), ("ж", "z"), ("х", "h"), ("ц", "c"), ("ю", "y"), ("я", "y"), ("кс", "x")] { s = s.replacingOccurrences(of: a, with: b) }
            s = s.applyingTransform(.toLatin, reverse: false)?.applyingTransform(.stripDiacritics, reverse: false) ?? s
        }
        for (a, b) in [("sh", "s"), ("ch", "c"), ("ph", "f"), ("ck", "k"), ("c", "k"), ("q", "k"), ("w", "v")] { s = s.replacingOccurrences(of: a, with: b) }
        var out = ""
        for c in s where c.isASCII && c.isLetter && !"aeiou".contains(c) && out.last != c { out.append(c) }
        return out.count >= 3 ? out : nil
    }

    /// Whether a text has only words that interfaces use, so that no name, address or message can be in it.
    static func isPlain(_ label: String) -> Bool {
        let words = split(label)
        return !words.isEmpty && words.count <= 4 && label.count <= 40 && !label.contains { "@/\\<>{}[]:".contains($0) } && words.allSatisfy { common.contains(stem($0)) }
    }
}
