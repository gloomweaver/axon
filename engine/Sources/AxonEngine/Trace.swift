import Foundation

/// The course of one request, for the Debug page. To add a step from anywhere below `Engine.run`:
///
///     Trace.note(.code, "Program 1", source)
///
/// Without a request, or while recording is off, this does nothing, and the text is not even put together.
/// Traces are only for people to read. Never give one to a model.
public struct Trace: Identifiable, Equatable, Sendable {
    public enum Kind: String, Sendable { case request, route, thinking, model, code, action, result, screen, question, error, end }
    public struct Step: Equatable, Sendable {
        public let kind: Kind
        public var title: String, text: String
        /// Seconds since the request began, and how long the step itself took.
        public let at: Double, took: Double?
    }
    public let id: String
    public let steps: [Step]
    /// What the person said, as AAC.
    public var voice: Data?
    public var started: Date { Self.date(id) }
    /// How it ended.
    public var end: Step? { steps.last.flatMap { $0.kind == .end ? $0 : nil } }
    static func date(_ id: String) -> Date { Date(timeIntervalSince1970: (Double(id.prefix { $0 != "-" }) ?? 0) / 1000) }

    /// The whole request as plain text, for copying.
    public var plain: String {
        "\(started.formatted(date: .numeric, time: .standard))\n\n"
            + steps.map { s in
                let took = s.took.map { String(format: " (%.1f s)", $0) } ?? ""
                return String(format: "+%.1f s  ", s.at) + "\(s.kind.rawValue): \(s.title)\(took)\(s.text.isEmpty ? "" : "\n\(s.text)")"
            }.joined(separator: "\n\n") + "\n"
    }

    @TaskLocal static var current: Recorder?

    public static func note(_ kind: Kind, _ title: @autoclosure () -> String, _ text: @autoclosure () -> String = "", took: Double? = nil) {
        guard let r = current, r.on else { return }
        r.add(kind, title(), text(), took)
    }
    /// Takes a text such as a typed password out of everything that is recorded for this request, before and after.
    static func secret(_ text: String) { if let r = current, r.on { r.hide(text) } }
    /// Records only what kind of steps follow, not what they contain.
    static func cover() { current?.cover() }

    /// Runs a request and records how it goes.
    static func record(_ text: String, spoken: Bool, sound: PCM = [], in store: TraceStore?, _ body: () async throws -> String) async throws -> String {
        guard let store, store.isOn() else { return try await body() }
        let r = Recorder(store)
        return try await $current.withValue(r) {
            note(.request, spoken ? "Spoken" : "Typed", text)
            r.hear(sound)
            do {
                let answer = try await body()
                note(.end, "Done", answer)
                await r.finish()
                return answer
            } catch {
                if Task.isCancelled || error is CancellationError { note(.end, "Stopped") } else { note(.end, "Failed", error.localizedDescription) }
                await r.finish()
                throw error
            }
        }
    }
}

/// Keeps the steps of one request in memory and writes them when it ends. A password can turn out to be one only when it is
/// typed, long after the request named it, so nothing goes to the disk before that. If Axon crashes, the record is lost.
final class Recorder: @unchecked Sendable {
    private let store: TraceStore, start = Date(), queue = DispatchQueue(label: "axon.trace", qos: .utility)
    private let lock = NSLock()
    private var stopped = false, covered = false
    // Only used on the queue.
    private var steps: [Trace.Step] = [], secrets: Set<String> = [], size = 0, voice: Data?, silent = false
    static let longest = 20_000, room = 2_000_000

    init(_ store: TraceStore) { self.store = store }
    /// Once recording was switched off, the rest of the request stays out, also when it is switched on again.
    var on: Bool {
        lock.withLock {
            if !store.isOn() { stopped = true }
            return !stopped
        }
    }
    func cover() { lock.withLock { covered = true } }
    func add(_ kind: Trace.Kind, _ title: String, _ text: String, _ took: Double?) {
        let at = -start.timeIntervalSinceNow, covered = lock.withLock { self.covered }
        queue.async { [self] in
            guard on, size < Self.room || kind == .end else { return }
            let shown = covered ? "Not recorded, because a password manager was open." : String(clean(text).prefix(Self.longest))
            var s = Trace.Step(kind: kind, title: covered ? "" : clean(title), text: shown, at: at, took: took)
            if text.count > Self.longest, !covered { s.text += "\n(cut off here)" }
            if kind == .request, s.text != text { silent = true }
            steps.append(s)
            size += s.text.utf8.count
            if size >= Self.room, kind != .end { steps.append(.init(kind: .result, title: "The rest is not recorded", text: "This request is too long.", at: at, took: nil)) }
        }
    }
    /// Keeps the person's voice. A recording cannot be cleaned, so it goes as soon as Axon types a password or one was in the request.
    func hear(_ sound: PCM) {
        guard !sound.isEmpty else { return }
        queue.async { [self] in if on, !silent { voice = AAC.encode(sound) } }
    }
    func hide(_ text: String) {
        queue.async { [self] in
            silent = true; voice = nil
            guard text.count > 2, secrets.insert(text).inserted else { return }
            secrets.insert(String(json(["": text]).dropFirst(5).dropLast(2))) // as it stands in the arguments of a call
            // The model has often named it before it types it.
            for i in steps.indices { steps[i].title = clean(steps[i].title); steps[i].text = clean(steps[i].text) }
        }
    }
    /// Writes the record, or throws it away when recording was switched off meanwhile.
    func finish() async {
        await withCheckedContinuation { k in
            queue.async { [self] in
                // A request must not fail because its record does.
                if on { do { try store.save(steps, start, voice) } catch { NSLog("%@", error.localizedDescription) } }
                steps = []; voice = nil
                k.resume()
            }
        }
    }
    private func clean(_ s: String) -> String { secrets.reduce(Self.masked(s)) { $0.replacingOccurrences(of: $1, with: "•••") } }
    private static let secretPattern: String = {
        func alt(_ key: KeyPath<LanguageConfig, [String]>) -> String {
            Array(Set(LanguageConfig.all.flatMap { $0[keyPath: key] }))
                .sorted { $0.count > $1.count || ($0.count == $1.count && $0 < $1) }
                .map { NSRegularExpression.escapedPattern(for: $0) }
                .joined(separator: "|")
        }
        let labels = alt(\.secret_labels), connectors = alt(\.secret_connectors)
        guard !labels.isEmpty else { return "(?!)" }
        let sep = connectors.isEmpty ? "[:=]" : "(?:[:=]|(?:\(connectors))\\b)"
        return #"(?i)\b("# + labels + #")("?\s*"# + sep + #"\s*"?)[^\s"]+"#
    }()
    /// Takes out what is plainly a password or a key, wherever it stands.
    static func masked(_ s: String) -> String {
        s.replacing(secretPattern, with: "$1$2•••")
            .replacing(#"(?i)(--?(?:password|passwd|token|secret)[ =])\S+"#, with: "$1•••")
            .replacing(#"(?i)\b(bearer )\S+"#, with: "$1•••")
            .replacing(#"\b(?:sk-|gh[pousr]_|github_pat_|xox[a-z]-|AKIA|hf_)[\w-]{12,}"#, with: "•••")
            .replacing(#"-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?(?:-----END [A-Z ]*PRIVATE KEY-----|$)"#, with: "•••")
    }
}
