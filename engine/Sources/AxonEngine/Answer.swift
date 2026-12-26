import Foundation

/// The answer as the person sees it. Small models like to add how they checked their work.
enum Answer {
    /// Leaves out sentences that explain themselves with the ids of elements or say what confirms them, and those that only say the task is over.
    static func plain(_ answer: String, ids: Set<Int>) -> String {
        let answer = answer.trimmed
        // "#1 in the charts" is no id, so it needs the look of one as well.
        let id = #"(?i)\s*\((?:id |element )?(?:#\d+|\[\d+\])\)|(?<=\b(?:button|group|element|field|link|checkbox|tab|image|menu|id)) ?(?:#\d+|\[\d+\])"#
        func hasID(_ s: String) -> Bool {
            guard let r = s.range(of: id, options: .regularExpression), let n = Int(s[r].filter(\.isNumber)) else { return false }
            return ids.contains(n)
        }
        let over = #"(?i)^(?:the |your |this )?(?:task|request) (?:is|was|has been) (?:now )?(?:successfully )?(?:done|complete|completed|finished)(?: successfully)?[.!]*$"#
        let proof = #"(?i)^I can see (?:that|from)\b|\b(?:which|this|that) (?:confirms|indicates|shows) that\b"#
        let sentences = answer.replacing(#"([.!?…]["”»)]?)\s+(?=\S)"#, with: "$1\n").components(separatedBy: "\n").map(\.trimmed).filter { !$0.isEmpty }
        let kept = sentences.enumerated().filter { !hasID($1) && !$1.has(over) && ($0 == 0 || !$1.has(proof)) }.map(\.element)
        if kept.count == sentences.count { return answer }
        if !kept.isEmpty { return kept.joined(separator: " ") }
        return hasID(answer) ? answer.replacing(id, with: "") : answer // nothing else was said, so only the ids go
    }
}
