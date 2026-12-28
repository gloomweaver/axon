import Foundation

/// Scrubs personal data and secrets from text before it can leave this Mac to a cloud provider,
/// with deterministic reversible placeholders for non-secret values so tool calls keep working.
public struct PrivacyGuard: Sendable {
    private let username: String
    private let fullName: String
    private let homeDir: String

    public init(
        username: String = NSUserName(),
        fullName: String = NSFullUserName(),
        homeDir: String = NSHomeDirectory()
    ) {
        self.username = username
        self.fullName = fullName
        self.homeDir = homeDir
    }

    public struct Session: Sendable {
        fileprivate var forward: [String: String] = [:]
        fileprivate var reverse: [String: String] = [:]
        fileprivate var counts: [String: Int] = [:]

        public init() {}

        mutating func placeholder(for raw: String, kind: String, reversible: Bool) -> String {
            if let existing = forward[raw] { return existing }
            let n = (counts[kind] ?? 0) + 1
            counts[kind] = n
            let token = "[\(kind)_\(n)]"
            forward[raw] = token
            if reversible { reverse[token] = raw }
            return token
        }

        /// Restores reversible (non-secret) placeholders in a model reply or tool argument.
        public func restore(_ text: String) -> String {
            var out = text
            for (token, original) in reverse {
                out = out.replacingOccurrences(of: token, with: original)
            }
            return out
        }

        /// Recursively restores reversible placeholders inside JSON tool arguments.
        public func restore(_ args: JSON) -> JSON {
            var out: JSON = [:]
            for (k, v) in args {
                if let s = v as? String {
                    out[k] = restore(s)
                } else if let nested = v as? JSON {
                    out[k] = restore(nested)
                } else if let arr = v as? [String] {
                    out[k] = arr.map { restore($0) }
                } else {
                    out[k] = v
                }
            }
            return out
        }
    }

    // Compiled once, thread-safe.
    private static let secretPatterns: [NSRegularExpression] = [
        // OpenAI / OpenRouter / Anthropic / Stripe / Slack / GitHub / AWS / JWT / Bearer tokens
        #"\bsk-(?:or-v1-|proj-|ant-)?[A-Za-z0-9_\-]{20,}\b"#,
        #"\b(?:ghp|gho|ghu|ghs|ghr|github_pat)_[A-Za-z0-9_]{20,}\b"#,
        #"\bAKIA[0-9A-Z]{16}\b"#,
        #"\bxox[baprs]-[A-Za-z0-9\-]{10,}\b"#,
        #"\beyJ[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}\b"#,
        #"(?i)\bBearer\s+[A-Za-z0-9._\-]{16,}"#,
        #"-----BEGIN [A-Z ]+ PRIVATE KEY-----[\s\S]*?-----END [A-Z ]+ PRIVATE KEY-----"#,
    ].compactMap { try? NSRegularExpression(pattern: $0) }

    private static let querySecretPattern = try! NSRegularExpression(
        pattern: #"(?i)([?&](?:token|key|api_key|apikey|secret|auth|session|sid|access_token|password|passwd|pwd)=)([^&\s"']+)"#
    )
    private static let emailPattern = try! NSRegularExpression(
        pattern: #"\b[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}\b"#
    )
    private static let ssnPattern = try! NSRegularExpression(
        pattern: #"\b\d{3}-\d{2}-\d{4}\b"#
    )
    private static let cardCandidatePattern = try! NSRegularExpression(
        pattern: #"\b(?:\d[ \-]?){13,19}\b"#
    )
    private static let phonePattern = try! NSRegularExpression(
        pattern: #"(?<!\w)(?:\+\d{1,3}[\s.\-]?)?(?:\(\d{3}\)|\d{3})[\s.\-]\d{3}[\s.\-]\d{4}(?!\w)"#
    )
    private static let privateIPPattern = try! NSRegularExpression(
        pattern: #"\b(?:10\.\d{1,3}\.\d{1,3}\.\d{1,3}|192\.168\.\d{1,3}\.\d{1,3}|172\.(?:1[6-9]|2\d|3[0-1])\.\d{1,3}\.\d{1,3})\b"#
    )

    /// Scrubs personal data and secrets from `text`, updating `session` for reversible non-secret tokens.
    public func scrub(_ text: String, session: inout Session) -> String {
        guard !text.isEmpty else { return text }
        var out = text

        // 1. Secrets & credentials (NEVER reversible)
        for rx in Self.secretPatterns {
            out = replaceMatches(in: out, regex: rx) { raw in
                session.placeholder(for: raw, kind: "SECRET", reversible: false)
            }
        }
        out = replaceCaptureGroup(in: out, regex: Self.querySecretPattern, group: 2) { raw in
            session.placeholder(for: raw, kind: "SECRET", reversible: false)
        }

        // 2. Credit cards (Luhn-validated, NEVER reversible) and SSNs
        out = replaceMatches(in: out, regex: Self.cardCandidatePattern) { raw in
            let digits = raw.filter(\.isNumber)
            guard digits.count >= 13, digits.count <= 19, Self.passesLuhn(digits) else { return raw }
            return session.placeholder(for: raw, kind: "CARD", reversible: false)
        }
        out = replaceMatches(in: out, regex: Self.ssnPattern) { raw in
            session.placeholder(for: raw, kind: "ID", reversible: false)
        }

        // 3. Emails, phones, private IPs (BEFORE username/fullName so alice@example.com becomes [EMAIL_1] intact)
        out = replaceMatches(in: out, regex: Self.emailPattern) { raw in
            session.placeholder(for: raw, kind: "EMAIL", reversible: true)
        }
        out = replaceMatches(in: out, regex: Self.phonePattern) { raw in
            session.placeholder(for: raw, kind: "PHONE", reversible: true)
        }
        out = replaceMatches(in: out, regex: Self.privateIPPattern) { raw in
            session.placeholder(for: raw, kind: "IP", reversible: true)
        }

        // 4. Home directory, full name (before username so "Alice Smith" is scrubbed whole), and macOS username
        if !homeDir.isEmpty, homeDir != "/" {
            out = out.replacingOccurrences(of: homeDir, with: "/Users/[USER]")
        }
        if fullName.count >= 4, fullName != username {
            let escaped = NSRegularExpression.escapedPattern(for: fullName)
            if let rx = try? NSRegularExpression(pattern: "\\b\(escaped)\\b", options: .caseInsensitive) {
                out = replaceMatches(in: out, regex: rx) { _ in "[FULL_NAME]" }
            }
        }
        if username.count >= 3 {
            let escaped = NSRegularExpression.escapedPattern(for: username)
            if let rx = try? NSRegularExpression(pattern: "\\b\(escaped)\\b", options: .caseInsensitive) {
                out = replaceMatches(in: out, regex: rx) { _ in "[USER]" }
            }
        }

        return out
    }

    /// True when any message in the conversation touches a password manager, secure field, or sensitive context.
    public static func isSensitive(_ messages: [Message]) -> Bool {
        for m in messages {
            if m.secret { return true }
            if m.content.contains("SecureTextField") || (m.tree?.contains("SecureTextField") == true) { return true }
        }
        return false
    }

    private func replaceMatches(in text: String, regex: NSRegularExpression, transform: (String) -> String) -> String {
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }
        var result = text
        for m in matches.reversed() {
            guard let range = Range(m.range, in: result) else { continue }
            let raw = String(result[range])
            let rep = transform(raw)
            if rep != raw { result.replaceSubrange(range, with: rep) }
        }
        return result
    }

    private func replaceCaptureGroup(in text: String, regex: NSRegularExpression, group: Int, transform: (String) -> String) -> String {
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }
        var result = text
        for m in matches.reversed() {
            guard m.numberOfRanges > group, let range = Range(m.range(at: group), in: result) else { continue }
            let raw = String(result[range])
            let rep = transform(raw)
            if rep != raw { result.replaceSubrange(range, with: rep) }
        }
        return result
    }

    static func passesLuhn(_ digits: String) -> Bool {
        var sum = 0, alt = false
        for ch in digits.reversed() {
            guard let d = ch.wholeNumberValue else { return false }
            var v = d
            if alt {
                v *= 2
                if v > 9 { v -= 9 }
            }
            sum += v
            alt.toggle()
        }
        return sum % 10 == 0
    }
}
