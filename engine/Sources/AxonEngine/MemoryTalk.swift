import Foundation

/// What a person says about memories. Phrase lists are loaded from `languages/<lang>.json`. It is read only from their own words,
/// before any model sees them, and the model has no tool for it. So no text on a page can make Axon remember or forget something.
enum MemoryTalk: Equatable {
    /// "Remember that my brother is called Alex."
    case remember(String)
    /// "No, I meant the work calendar", also with "and remember that". The text is empty when it does not say what was meant.
    case correct(String, remember: Bool)
    /// "Forget that."
    case forget

    private struct Patterns {
        let wake, forget, saving, complaint, filler, rememberNot, rememberDirect, rememberCreate, emptyWhat: String
    }
    private static let patterns: Patterns = {
        func alt(_ key: KeyPath<LanguageConfig, [String]>) -> String {
            Array(Set(LanguageConfig.all.flatMap { $0[keyPath: key] }))
                .sorted { $0.count > $1.count || ($0.count == $1.count && $0 < $1) }
                .map { NSRegularExpression.escapedPattern(for: $0) }
                .joined(separator: "|")
        }
        let polite = alt(\.polite), wake = alt(\.memory_talk_wake), forget = alt(\.memory_talk_forget)
        let complaint = alt(\.memory_talk_complaint), filler = alt(\.memory_talk_filler)
        let lead = alt(\.memory_talk_saving_lead), verbs = alt(\.memory_talk_saving_verbs), mid = alt(\.memory_talk_saving_mid)
        let noun = alt(\.memory_talk_saving_noun), direct = alt(\.memory_talk_saving_direct), tail = alt(\.memory_talk_saving_tail)
        let remNot = alt(\.memory_talk_remember_not), remVerbs = alt(\.memory_talk_remember_verbs), remThat = alt(\.memory_talk_remember_that)
        let emptyWhat = alt(\.memory_talk_empty_what)
        let optPolite = polite.isEmpty ? "" : #"(?:(?:"# + polite + #"),?\s+)?"#
        let leadPart = lead.isEmpty ? "" : #"(?:\b(?:"# + lead + #")[\s,]+)*"#
        let tailPart = tail.isEmpty ? "" : #"(?:\s+(?:"# + tail + #"))*"#
        let midPart = mid.isEmpty ? "" : #"(?:(?:"# + mid + #")\s+)*"#
        var saveCore: [String] = []
        if !verbs.isEmpty, !noun.isEmpty { saveCore.append(#"(?:"# + verbs + #")\s+"# + midPart + #"(?:"# + noun + #")"#) }
        if !direct.isEmpty { saveCore.append(direct) }
        let saving = saveCore.isEmpty ? "(?!)" : #"(?i)[\s,.;]*"# + leadPart + #"\b(?:"# + saveCore.joined(separator: "|") + #")"# + tailPart + #"[\s,.;!:]*$"#
        let thatOpt = remThat.isEmpty ? #"(?:\s*[:,])?"# : #"(?:\s*,?\s*(?:"# + remThat + #")\b|\s*[:,])?"#
        let thatSep = remThat.isEmpty ? #"\s*[:,]\s*"# : #"(?:\s*[:,]\s*(?:(?:"# + remThat + #")\s+)?|\s+(?:"# + remThat + #")\s+)"#
        return Patterns(
            wake: wake.isEmpty ? "(?!)" : #"(?i)^(?:"# + wake + #")[\s,.!:]+"#,
            forget: forget.isEmpty ? "(?!)" : #"(?i)^"# + optPolite + #"(?:"# + forget + #")[\s.!]*$"#,
            saving: saving,
            complaint: complaint.isEmpty ? "(?!)" : #"(?i)^[\s,.!]*(?:"# + complaint + #")\b"#,
            filler: filler.isEmpty ? "(?!)" : #"(?i)^[\s,.!;:-]*(?:"# + filler + #")\b"#,
            rememberNot: remNot.isEmpty ? "(?!)" : #"(?i)^"# + optPolite + #"(?:"# + remNot + #")\b"#,
            rememberDirect: remVerbs.isEmpty ? "(?!)" : #"(?is)^"# + optPolite + #"(?:"# + remVerbs + #")"# + thatOpt + #"\s+(.+)$"#,
            rememberCreate: verbs.isEmpty || noun.isEmpty ? "(?!)" : #"(?is)^"# + optPolite + #"(?:"# + verbs + #")\s+"# + midPart + #"(?:"# + noun + #")"# + thatSep + #"(.+)$"#,
            emptyWhat: emptyWhat.isEmpty ? "(?!)" : #"(?i)^(?:"# + emptyWhat + #")[.!]*$"#
        )
    }()

    /// `afterRequest` is whether there is a request that a correction can be about.
    static func parse(_ text: String, afterRequest: Bool) -> MemoryTalk? {
        let p = patterns
        let t = text.trimmed.replacing(p.wake, with: "")
        if t.has(p.forget) { return .forget }
        if afterRequest, t.has(p.complaint) {
            let remember = t.has(p.saving)
            var rest = t.replacing(p.saving, with: "")
            while let r = rest.range(of: p.filler, options: .regularExpression), !r.isEmpty { rest.removeSubrange(r) }
            return .correct(rest.trimmingCharacters(in: CharacterSet(charactersIn: " \n\t,.;:-!")), remember: remember)
        }
        // "Remember to buy milk" is for a list of tasks, and a question is not an order.
        if t.hasSuffix("?") || t.has(p.rememberNot) { return nil }
        for pat in [p.rememberDirect, p.rememberCreate] {
            if let what = t.match(pat)?[1]?.trimmed, !what.has(p.emptyWhat) { return .remember(what) }
        }
        return nil
    }
}
