import Foundation

/// What a short spoken phrase says to an open question. Anything that is not clearly one or the other is unclear.
enum SpokenAnswer {
    case yes, no, unclear

    /// "Yeah", "okay" and "sure" are left out on purpose: they fill ordinary talk, and speech recognition makes them up from noise.
    private static let agreed: Set<String> = Set(LanguageConfig.all.flatMap(\.spoken_yes).map { $0.lowercased() })
    private static let refused: String = {
        let words = Array(Set(LanguageConfig.all.flatMap(\.spoken_no))).sorted { $0.count > $1.count || ($0.count == $1.count && $0 < $1) }.map { NSRegularExpression.escapedPattern(for: $0) }
        return words.isEmpty ? "(?!)" : "^(" + words.joined(separator: "|") + ")( |$)"
    }()
    static func read(_ text: String) -> SpokenAnswer {
        let words = text.lowercased().replacing(#"['’]"#, with: "").components(separatedBy: CharacterSet.letters.inverted).filter { !$0.isEmpty }
        let said = words.joined(separator: " ")
        if agreed.contains(said) { return .yes }
        if words.count <= 4, said.has(refused) { return .no }
        return .unclear
    }
}

/// What the person can say after the name while a task runs.
enum Steer: Equatable {
    case stop
    /// The same request again, on this target.
    case move(Mode)

    private static let patterns: (lead: String, stop: String) = {
        func alt(_ key: KeyPath<LanguageConfig, [String]>) -> String {
            Array(Set(LanguageConfig.all.flatMap { $0[keyPath: key] })).sorted { $0.count > $1.count || ($0.count == $1.count && $0 < $1) }
                .map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|")
        }
        let leadWords = alt(\.steer_lead), stopWords = alt(\.steer_stop), fillerWords = alt(\.steer_filler)
        let lead = leadWords.isEmpty ? "(?!)" : #"(?i)^(?:(?:"# + leadWords + #")\b[\s,.!…-]*)+"#
        let tail = fillerWords.isEmpty ? "" : #"(?:[\s,.!]+(?:"# + fillerWords + "))*"
        let stop = stopWords.isEmpty ? "(?!)" : #"(?i)^(?:"# + stopWords + ")" + tail + #"\W*$"#
        return (lead, stop)
    }()

    static func parse(_ text: String) -> Steer? {
        let said = text.trimmed.replacing(patterns.lead, with: "")
        if said.has(patterns.stop) { return .stop }
        let there = Intent.parse(said.replacing(#"(?i)\bsand box\b"#, with: "sandbox").replacing(#"(?i)[\s,]+(?:instead|please)\W*$"#, with: ""))
        guard let m = there.mode, !there.reset, there.task.isEmpty else { return nil }
        return .move(m)
    }
}

/// A question on the screen, and what is known about the room since it appeared.
struct OpenQuestion {
    let id: String, text: String, reply: CheckedContinuation<Bool, Error>
    /// Speech counts only after this.
    var shown: Date?
    /// When silence becomes a no. Nil when nothing listens.
    var expires: Date?
    /// Somebody said something that was not an answer, so a bare "yes" may not be meant for Axon either.
    var crowded = false
}

/// A piece of sound with the moment it arrived. Speech recognition can fall behind, so the moment it is processed says little.
struct Sound: Sendable {
    let pcm: PCM, at: Date
    /// The Mac was playing something, or it is not known whether it was.
    let playing: Bool
    /// Axon itself was talking.
    let own: Bool
}

extension Engine {
    /// The time to read a question and answer it.
    public static let patience = 15.0
    /// Nobody can read and answer faster, so earlier speech was meant for something else.
    static let settle = 0.4
    /// What the Mac plays can still be in the air, or in the phrase that just ended.
    static let echo = 3.0

    /// The panel calls this once the question is on the screen. Only then can a voice answer it, and only then does the time run.
    public func shown(_ id: String) {
        guard var q = question, q.id == id, q.shown == nil else { return }
        q.shown = Date()
        if hears, !muted {
            q.expires = Date(timeIntervalSinceNow: patience)
            q.crowded = hearing == .dictating
            Task { [weak self, patience] in
                try? await Task.sleep(for: .seconds(patience))
                // An answer given in time still counts when speech recognition is behind.
                let late = Date(timeIntervalSinceNow: 5)
                while let self, question?.id == id, hears, let end = question?.expires, reached < end, Date() < late { try? await Task.sleep(for: .milliseconds(50)) }
                if self?.answer(id, false) == true { self?.log("No answer, so not allowed: \(q.text)") }
            }
        }
        question = q
    }

    /// The question that sound from this moment may answer.
    func asking(_ at: Date) -> String? {
        guard !voice.sounding, let q = question, let end = q.expires, let shown = q.shown, at.timeIntervalSince(shown) >= Self.settle, at <= end else { return nil }
        return q.id
    }
    /// A bare "yes" is enough only while the Mac is silent and nobody else talks.
    func needsName(_ at: Date) -> Bool { question?.crowded == true || at.timeIntervalSince(played) < Self.echo }

    func heardAnswer(_ id: String, _ said: String, named: Bool, short: Bool, at: Date) {
        guard question?.id == id else { return }
        switch SpokenAnswer.read(said) {
        case .no: answer(id, false)
        case .yes where named || short && !needsName(at): answer(id, true)
        default: question?.crowded = true
        }
    }

    /// Holds the next action back while the person is talking to Axon, so that "stop" comes before it and not after.
    func yield() async throws {
        let end = Date(timeIntervalSinceNow: 8)
        while hearing == .listening, Date() < end { try await Task.sleep(for: .milliseconds(40)) }
    }

    /// Ends the current task and starts its request again on another target. What was done stays done, so the result says it.
    @discardableResult
    public func move(to m: Mode) async throws -> String {
        guard busy, m != mode, !request.isEmpty else { return "" }
        let again = request, from = mode, aloud = aloud
        cancel()
        while busy { try await Task.sleep(for: .milliseconds(10)) }
        let done = agent.done
        agent.rewind()
        let here = done.isEmpty ? "" : "Already done on \(from.place) and not undone: \(done.joined(separator: ", "))."
        return try await run(Intent(mode: m, task: again), aloud: aloud, note: [note, here].filter { !$0.isEmpty }.joined(separator: " "))
    }
}

extension Mode {
    /// For a sentence the person reads.
    var place: String {
        switch self {
        case .hostCurrent: "this screen"
        case .hostVirtual: "the hidden display"
        case .vmMacOS: "the macOS sandbox"
        case .vmLinux: "the Linux sandbox"
        }
    }
}
