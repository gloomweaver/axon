import Foundation

/// The course of one request, for the Debug page. To add a step from anywhere below `Engine.run`:
///
///     Trace.note(.code, "Program 1", source)
///
/// Without a request, or while recording is off, this does nothing, and the text is not even put together.
/// With `picture`, the base64 image that a model got is kept too. Traces are only for people to read. Never give one to a model.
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
    /// The sounds, pictures and films, by the number of their step.
    public var media: [Int: Media] = [:]
    /// It is encrypted, and Axon has no key for it now.
    public var hidden = false
    /// What the person said.
    public var voice: Data? { media[0]?.data }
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

    public static func note(_ kind: Kind, _ title: @autoclosure () -> String, _ text: @autoclosure () -> String = "", took: Double? = nil, picture: @autoclosure () -> String? = nil) {
        guard let r = current, r.on else { return }
        r.add(kind, title(), text(), took, picture())
    }
    /// One picture of a stream that a program watches. All that belong together become one film. `box` is the part of `area` that
    /// changed, in pixels. This returns at once, and packing happens in the background.
    static func frame(_ base64: @autoclosure () -> String, _ format: Movie.Pixels, box: CGRect, area: CGSize, time: Double) {
        guard let r = current, r.on else { return }
        r.frame(base64(), format, box, area, time)
    }
    static func screen(hasPassword: Bool) { current?.screen(hasPassword: hasPassword) }
    /// Takes a text such as a typed password out of everything that is recorded for this request, before and after.
    static func secret(_ text: String) { if let r = current, r.on { r.hide(text) } }
    /// The same for keys that a program types blindly. They can only be a password while the screen shows a field for one.
    static func typed(_ text: String) { if let r = current, r.on { r.typed(text) } }
    /// Records only what kind of steps follow, not what they contain.
    static func cover() { current?.cover() }

    /// Starts a recorder and logs the initial request so out-of-task events (such as steering notes) can append in order.
    static func start(_ text: String, spoken: Bool, sound: PCM = [], in store: TraceStore?) -> Recorder? {
        guard let store, store.isOn() else { return nil }
        let r = Recorder(store)
        r.add(.request, spoken ? "Spoken" : "Typed", text, nil)
        r.hear(sound)
        return r
    }

    /// Runs `body` under an already-started recorder and finishes it when done.
    static func record(using r: Recorder?, _ body: () async throws -> String) async throws -> String {
        guard let r else { return try await body() }
        return try await $current.withValue(r) {
            do {
                let answer = try await body()
                note(.end, "Done", answer)
                r.finish()
                return answer
            } catch {
                if Task.isCancelled || error is CancellationError { note(.end, "Stopped") } else { note(.end, "Failed", error.localizedDescription) }
                r.finish()
                throw error
            }
        }
    }

    /// Runs a request and records how it goes.
    static func record(_ text: String, spoken: Bool, sound: PCM = [], in store: TraceStore?, _ body: () async throws -> String) async throws -> String {
        try await record(using: start(text, spoken: spoken, sound: sound, in: store), body)
    }
}

/// Keeps the steps of one request in memory and writes them when it ends. A password can turn out to be one only when it is
/// typed, long after the request named it, so nothing goes to the disk before that. If Axon crashes, the record is lost.
final class Recorder: @unchecked Sendable {
    private let store: TraceStore, start = Date(), queue = DispatchQueue(label: "axon.trace", qos: .utility)
    private let lock = NSLock()
    private var stopped = false, covered = false, hidden = false, waiting = 0
    // Only used on the queue.
    private var steps: [Trace.Step] = [], secrets: Set<String> = [], size = 0, silent = false
    private var media: [Int: Media] = [:], kept = 0, film: Movie?, filmStep = 0, missed = 0, secret = 0
    static let longest = 20_000, room = 2_000_000, mediaRoom = 50_000_000, waitingRoom = 100_000_000

    init(_ store: TraceStore) { self.store = store }
    /// Once recording was switched off, the rest of the request stays out, also when it is switched on again.
    var on: Bool {
        lock.withLock {
            if !store.isOn() { stopped = true }
            return !stopped
        }
    }
    func cover() { lock.withLock { covered = true } }
    /// While the screen shows a password field, no picture of it is kept.
    func screen(hasPassword: Bool) { lock.withLock { hidden = hasPassword } }
    func add(_ kind: Trace.Kind, _ title: String, _ text: String, _ took: Double?, _ picture: String? = nil) {
        let at = -start.timeIntervalSinceNow, (covered, hidden) = lock.withLock { (self.covered, self.hidden) }
        let had = picture != nil, picture = covered || hidden ? nil : picture, n = picture?.utf8.count ?? 0, fits = reserve(n)
        queue.async { [self] in
            defer { if fits { release(n) } }
            guard on, size < Self.room || kind == .end else { return }
            if kind == .code || kind == .end { endFilm() }
            let shown = covered ? "Not recorded, because a password manager was open." : String(clean(text).prefix(Self.longest))
            var s = Trace.Step(kind: kind, title: covered ? "" : clean(title), text: shown, at: at, took: took)
            if text.count > Self.longest, !covered { s.text += "\n(cut off here)" }
            if kind == .request, s.text != text { silent = true }
            if had, picture == nil || silent { s.text += "\n(The picture is not kept, because of a password.)" }
            if let picture, !silent {
                if fits, let m = Media.picture(picture), keep(m, for: steps.count) {} else { s.text += "\n(The picture is not kept, because there were too many.)" }
            }
            steps.append(s)
            size += s.text.utf8.count
            if size >= Self.room, kind != .end { steps.append(.init(kind: .result, title: "The rest is not recorded", text: "This request is too long.", at: at, took: nil)) }
        }
    }
    /// Keeps the person's voice. A recording cannot be cleaned, so it goes as soon as Axon types a password or one was in the
    /// request. So do the pictures.
    func hear(_ sound: PCM) {
        guard !sound.isEmpty else { return }
        queue.async { [self] in if on, !silent, let d = AAC.encode(sound) { _ = keep(Media(kind: .sound, data: d), for: 0) } }
    }
    func typed(_ text: String) { if lock.withLock({ hidden }) { hide(text) } }
    func hide(_ text: String) {
        queue.async { [self] in
            silent = true; media = [:]
            if film != nil { film = nil; steps[filmStep].text = "Not kept, because Axon typed a password." }
            guard text.count > 2, secrets.insert(text).inserted else { return }
            secrets.insert(String(json(["": text]).dropFirst(5).dropLast(2))) // as it stands in the arguments of a call
            // The model has often named it before it types it.
            for i in steps.indices { steps[i].title = clean(steps[i].title); steps[i].text = clean(steps[i].text) }
        }
    }

    /// Adds a picture to the film of what a program watches. The caller waits for nothing: when this falls behind, pictures are left out.
    func frame(_ base64: String, _ format: Movie.Pixels, _ box: CGRect, _ area: CGSize, _ time: Double) {
        let at = -start.timeIntervalSinceNow, n = base64.utf8.count, closed = lock.withLock { covered || hidden }, fits = !closed && reserve(n)
        queue.async { [self] in
            defer { if fits { release(n) } }
            guard on, !silent, size < Self.room else { return }
            if film?.area != area {
                endFilm()
                film = Movie(area); filmStep = steps.count; missed = 0; secret = 0
                guard film != nil else { return }
                steps.append(.init(kind: .screen, title: "What the program watched", text: "", at: at, took: nil))
            }
            guard let film else { return }
            if closed { secret += 1; film.torn = true; return }
            guard fits, kept + film.bytes < Self.mediaRoom, let d = Data(base64Encoded: base64) else { missed += 1; film.torn = true; return }
            if !film.add(d, format, box, time) { missed += 1 }
        }
    }
    private func endFilm() {
        guard let f = film else { return }
        film = nil
        let m = f.end(), ok = m.map { keep($0, for: filmStep) } ?? false
        var t = ok ? "\(f.frames) pictures in \(String(format: "%.1f", f.seconds)) s" : "The pictures could not be kept."
        if missed > 0 { t += "\n\(missed) were left out, because they came too fast or were too many." }
        if secret > 0 { t += "\n\(secret) were left out, because of a password." }
        steps[filmStep].text = t
    }
    private func keep(_ m: Media, for step: Int) -> Bool {
        guard kept + m.data.count <= Self.mediaRoom else { return false }
        media[step] = m; kept += m.data.count
        return true
    }
    /// Pictures wait in memory until they are packed, but only so many.
    private func reserve(_ n: Int) -> Bool {
        lock.withLock {
            guard waiting + n <= Self.waitingRoom else { return false }
            waiting += n
            return true
        }
    }
    private func release(_ n: Int) { lock.withLock { waiting -= n } }

    /// Writes the record, or throws it away when recording was switched off meanwhile. The answer does not wait for this.
    func finish() {
        store.saving.enter()
        queue.async { [self] in
            // A request must not fail because its record does.
            endFilm()
            if on { do { try store.save(steps, start, media); store.finished(nil) } catch { store.finished(error) } }
            steps = []; media = [:]
            store.saving.leave()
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
