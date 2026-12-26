import Foundation

/// What a person says about memories, in English or Russian. It is read only from their own words, before any model sees them, and the
/// model has no tool for it. So no text on a page can make Axon remember or forget something.
enum MemoryTalk: Equatable {
    /// "Remember that my brother is called Alex."
    case remember(String)
    /// "No, I meant the work calendar", also with "and remember that". The text is empty when it does not say what was meant.
    case correct(String, remember: Bool)
    /// "Forget that."
    case forget

    /// The end of a correction, such as "also create a memory and stuff".
    private static let saving =
        #"(?i)[\s,.;]*(?:\b(?:and|also|please|then|so|и|также|тоже|еще|пожалуйста)[\s,]+)*\b(?:(?:create|make|save|add|store|put)\s+(?:(?:a|this|that|it|as|to|in|into|your|my|new)\s+)*memor(?:y|ies)|remember\s+(?:that|this|it)|(?:создай|сделай|сохрани|добавь|запиши)\s+(?:(?:это|себе|в|новое)\s+)*(?:память|воспоминание)|запомни(?:\s+это)?)(?:\s+(?:and stuff|(?:for|of|about)\s+(?:that|this|it|next time|later|the future)|на будущее))*[\s,.;!:]*$"#
    private static let complaint =
        #"(?i)^[\s,.!]*(?:no|nope|wrong|not that|(?:that|this|it)(?:'s|’s| is| was)\s+(?:not|wrong)|нет|неправильно|неверно|не то|не это|это не|я не)\b"#
    /// What comes before the words that say what was meant.
    private static let filler =
        #"(?i)^[\s,.!;:-]*(?:(?:no|nope|wrong|not that|нет|неправильно|неверно|but|а|и)\b|(?:(?:that|this|it)(?:'s|’s| is| was)\s+)?(?:not\s+)?what\s+i\s+(?:asked|wanted|meant|said)(?:\s+for)?\b|(?:that|this|it)(?:'s|’s| is| was)\s+(?:not\s+(?:it|right|that|correct)|wrong)\b|(?:это\s+)?не\s+(?:то|это)(?:[\s,]+(?:что|о чем)\s+я\s+(?:просила?|хотела?|говорила?|имела?\s+в\s?виду))?\b|я\s+не\s+(?:это|то|об этом)\s+(?:просила?|хотела?|имела?\s+в\s?виду)\b|i\s+(?:mean|meant|wanted)\b|я\s+(?:имела?\s+в\s?виду|хотела?)\b)"#

    /// `afterRequest` is whether there is a request that a correction can be about.
    static func parse(_ text: String, afterRequest: Bool) -> MemoryTalk? {
        let t = text.trimmed.replacing(#"(?i)^(?:axon|аксон)[\s,.!:]+"#, with: "")
        if t.has(#"(?i)^(?:please )?(?:forget (?:that|it|this)|(?:undo|delete|remove) (?:that|this|the|the last) memory|забудь(?: это)?|(?:удали|отмени) (?:это |последнее )?воспоминание)[\s.!]*$"#) {
            return .forget
        }
        if afterRequest, t.has(complaint) {
            let remember = t.has(saving)
            var rest = t.replacing(saving, with: "")
            while let r = rest.range(of: filler, options: .regularExpression), !r.isEmpty { rest.removeSubrange(r) }
            return .correct(rest.trimmingCharacters(in: CharacterSet(charactersIn: " \n\t,.;:-!")), remember: remember)
        }
        // "Remember to buy milk" is for a list of tasks, and a question is not an order.
        if t.hasSuffix("?") || t.has(#"(?i)^(?:please )?remember to\b"#) { return nil }
        for p in [
            #"(?is)^(?:please |пожалуйста,? )?(?:remember|memori[sz]e|keep in mind|запомни)(?:\s*,?\s*(?:that|что)\b|\s*[:,])?\s+(.+)$"#,
            #"(?is)^(?:please |пожалуйста,? )?(?:create|make|add|save|создай|добавь|сохрани)\s+(?:(?:a|new|this|to|in|your|новое|в|это)\s+)*(?:memory|память|воспоминание)(?:\s*[:,]\s*(?:что\s+)?|\s+that\s+|\s+что\s+)(.+)$"#,
        ] {
            if let what = t.match(p)?[1]?.trimmed, !what.has(#"(?i)^(?:that|this|it|это)[.!]*$"#) { return .remember(what) }
        }
        return nil
    }
}
