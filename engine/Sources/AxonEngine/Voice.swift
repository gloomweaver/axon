import AVFoundation
import Foundation
import NaturalLanguage

/// The voices that come with macOS. They all run on this Mac.
@MainActor
enum Voices {
    /// The slowest and the fastest that are still easy to follow.
    static let speeds: [(String, Float)] = [("very slow", 0.3), ("slow", 0.42), ("normal", AVSpeechUtteranceDefaultSpeechRate), ("fast", 0.54), ("very fast", 0.59)]

    /// Left out: the joke voices and the robotic ones that are kept for screen readers.
    static var all: [AVSpeechSynthesisVoice] {
        if let known { return known }
        // Asking macOS takes a while, so it is asked again only when a voice was added or removed.
        _ = watch
        let now = AVSpeechSynthesisVoice.speechVoices().filter { v in
            !v.voiceTraits.contains(.isNoveltyVoice) && !v.voiceTraits.contains(.isPersonalVoice) && !["com.apple.eloquence.", "com.apple.speech.synthesis."].contains { v.identifier.hasPrefix($0) }
        }
        known = now
        return now
    }
    private static var known: [AVSpeechSynthesisVoice]?
    private static let watch = NotificationCenter.default.addObserver(forName: AVSpeechSynthesizer.availableVoicesDidChangeNotification, object: nil, queue: .main) { _ in
        MainActor.assumeIsolated { known = nil }
    }
    static func language(_ v: AVSpeechSynthesisVoice) -> String { String(v.language.prefix { $0 != "-" }) }
    /// The voices for the languages of this Mac, the best one for each name.
    static var options: [Setting.Option] {
        var seen: Set<String> = []
        return all.filter { Whisper.languages.contains(language($0)) }
            .sorted { ($0.language, $0.name, -$0.quality.rawValue) < ($1.language, $1.name, -$1.quality.rawValue) }
            .filter { seen.insert($0.language + $0.name.prefix { $0 != "(" }).inserted }
            .map { v in Setting.Option(value: v.identifier, title: "\(v.name), \(Locale(identifier: "en").localizedString(forIdentifier: v.language) ?? v.language)", names: [v.name]) }
    }
    /// The chosen voice when it speaks this language, else the best one that does.
    static func pick(_ language: String, chosen: String) -> AVSpeechSynthesisVoice? {
        let fit = all.filter { Self.language($0) == language }
        if let v = fit.first(where: { $0.identifier == chosen }) { return v }
        let usual = AVSpeechSynthesisVoice(language: language)
        let top = fit.map(\.quality.rawValue).max()
        return fit.first { $0.quality.rawValue == top && $0.identifier == usual?.identifier } ?? fit.first { $0.quality.rawValue == top && $0.language == usual?.language }
            ?? fit.first { $0.quality.rawValue == top } ?? usual
    }
    /// Said after a change, so that the person hears the new voice.
    static func greeting(_ id: String) -> String {
        guard let v = AVSpeechSynthesisVoice(identifier: id) else { return "I have a new voice." }
        return language(v) == "ru" ? "Теперь у меня такой голос." : "I am \(v.name), and this is how I sound."
    }
}

/// Makes text fit to be heard.
enum Speakable {
    static let secret = "(not read aloud)"
    /// Leaves out markup, addresses, and anything that looks like a password, a key or a card number.
    static func clean(_ text: String) -> String {
        hide(text)
            .replacing(#"```[a-zA-Z]*"#, with: " ").replacing(#"!?\[([^\]]*)\]\([^)]*\)"#, with: "$1")
            .replacing(#"(?i)\b(?:https?://|www\.)(?:www\.)?([^\s/?#)>\]]+)[^\s)>\]]*"#, with: "$1")
            .replacing(#"(?m)^\s*(?:#{1,6}|[-*•>]|\|)\s+"#, with: "").replacing(#"[*`|]+|(?<!\w)_+|_+(?!\w)"#, with: "")
            .replacing(#"[ \t]+"#, with: " ").trimmed
    }
    static func hide(_ text: String) -> String {
        var t = text
        // "Your password is X", "PIN: 1234", "пароль — X"
        let what = #"pass(?:word|code|phrase|key)|pwd|pin(?: code)?|cvv|cvc|secret(?: key)?|(?:api|access|private|recovery) (?:key|token)|token|пароль|пин(?:-?код)?|секретный ключ"#
        t = t.replacing(#"(?i)\b((?:\#(what))\b[^\n.:=—–]{0,40}?(?:\s+(?:is|was|это)\s+|\s*[:=—–]\s*))["'“«`]?(?!\(not)\S+"#, with: "$1\(secret)")
        // Long runs that mix letters and digits, such as keys and tokens.
        t = t.replacing(#"\b(?=[A-Za-z0-9_+=-]*[0-9])(?=[A-Za-z0-9_+=-]*[A-Za-z])[A-Za-z0-9_+=-]{20,}"#, with: secret)
        // Card numbers, told from other long numbers by their check digit.
        let numbers = try! NSRegularExpression(pattern: #"\b[0-9](?:[ -]?[0-9]){12,18}\b"#)
        for m in numbers.matches(in: t, range: NSRange(t.startIndex..., in: t)).reversed() {
            guard let r = Range(m.range, in: t) else { continue }
            let sum = t[r].compactMap(\.wholeNumberValue).reversed().enumerated().reduce(0) { $0 + ($1.offset % 2 == 0 ? $1.element : ($1.element * 2 - 1) % 9 + 1) }
            if sum % 10 == 0 { t.replaceSubrange(r, with: secret) }
        }
        return t
    }
    /// The first sentences of an answer. Longer texts are read only when the person asks for it.
    static func short(_ text: String, limit: Int = 280) -> String {
        var out = ""
        for s in sentences(clean(text)) {
            if !out.isEmpty, out.count + s.count > limit { break }
            out += s
        }
        return out.count <= limit * 2 ? out.trimmed : String(out.prefix(limit)).replacing(#"\s+\S*$"#, with: "") + "…"
    }
    static func sentences(_ text: String) -> [String] {
        let t = NLTokenizer(unit: .sentence)
        t.string = text
        return t.tokens(for: text.startIndex..<text.endIndex).map { String(text[$0]) }
    }
    /// Pieces of one language each. A short piece is hard to tell, so it only counts as a language this Mac is set up for.
    static func parts(_ text: String, usual: Set<String>) -> [(text: String, language: String)] {
        var out: [(text: String, language: String)] = []
        for s in sentences(text) where s.contains(where: { $0.isLetter || $0.isNumber }) {
            let r = NLLanguageRecognizer()
            r.processString(s)
            var l = r.languageHypotheses(withMaximum: 1).first.flatMap { s.count >= 40 && $0.value > 0.8 ? $0.key : nil }
            if l == nil {
                r.reset(); r.languageConstraints = usual.map { NLLanguage($0) }; r.processString(s)
                l = r.dominantLanguage
            }
            let language = l.map { String($0.rawValue.prefix { $0 != "-" }) } ?? out.last?.language ?? "en"
            // Parts stay short, so that a new speed or voice is heard soon.
            if let last = out.last, last.language == language, last.text.count + s.count < 400 { out[out.count - 1].text += s } else { out.append((s, language)) }
        }
        return out
    }
}

/// Turns one piece of text into sound. Tests use one that is silent.
@MainActor
public protocol Speaker: AnyObject {
    func say(_ text: String, voice: AVSpeechSynthesisVoice?, rate: Float, done: @escaping @MainActor () -> Void)
    func pause()
    func resume()
    func stop()
}
@MainActor
public final class SystemSpeaker: NSObject, Speaker, @preconcurrency AVSpeechSynthesizerDelegate {
    private lazy var synthesizer: AVSpeechSynthesizer = {
        let s = AVSpeechSynthesizer(); s.delegate = self; return s
    }()
    private var now: AVSpeechUtterance?, done: (@MainActor () -> Void)?
    public func say(_ text: String, voice: AVSpeechSynthesisVoice?, rate: Float, done: @escaping @MainActor () -> Void) {
        let u = AVSpeechUtterance(string: text)
        u.voice = voice; u.rate = rate
        now = u; self.done = done
        synthesizer.speak(u)
    }
    public func pause() { synthesizer.pauseSpeaking(at: .immediate) }
    public func resume() { synthesizer.continueSpeaking() }
    public func stop() { now = nil; done = nil; synthesizer.stopSpeaking(at: .immediate) }
    private func ended(_ u: AVSpeechUtterance) {
        guard u === now else { return } // a late word about one that was stopped
        let d = done
        now = nil; done = nil
        d?()
    }
    public func speechSynthesizer(_: AVSpeechSynthesizer, didFinish u: AVSpeechUtterance) { ended(u) }
    public func speechSynthesizer(_: AVSpeechSynthesizer, didCancel u: AVSpeechUtterance) { ended(u) }
}

/// Whether Axon can be heard right now, for threads that receive sound.
final class Sounding: @unchecked Sendable {
    /// How long its last word stays in the air and in the sound devices.
    static let tail = 0.7
    private let lock = NSLock()
    private var on = false, ended = Date.distantPast
    func set(_ yes: Bool) {
        lock.withLock {
            if on, !yes { ended = Date() }
            on = yes
        }
    }
    var now: Bool { lock.withLock { on || Date().timeIntervalSince(ended) < Self.tail } }
}

/// What Axon says, one piece after the other.
@MainActor
public final class Voice {
    private let speaker: Speaker, settings: Settings
    private var queue: [(text: String, language: String)] = [], watch: Task<Void, Never>?
    private var round = 0
    /// True from the first word to the last, also during a pause.
    public private(set) var active = false
    private(set) var paused = false
    /// Counts the times that somebody cut it off.
    private(set) var cuts = 0
    /// Everything said since it last began, to tell an echo from the person.
    private(set) var spoken = ""
    nonisolated let sound = Sounding()
    /// True while Axon talks and shortly after. Whatever a microphone picks up then may be Axon itself.
    public nonisolated var sounding: Bool { sound.now }

    init(_ speaker: Speaker, _ settings: Settings) { self.speaker = speaker; self.settings = settings }

    /// Says it after whatever is being said already.
    public func say(_ text: String) {
        let parts = Speakable.parts(text, usual: Whisper.languages)
        guard !parts.isEmpty else { return }
        if !active { spoken = "" }
        spoken += " " + text
        queue += parts
        if !active { active = true; next() }
    }
    private func next() {
        watch?.cancel(); round += 1
        guard !queue.isEmpty else { active = false; paused = false; sound.set(false); return }
        let p = queue.removeFirst(), mine = round
        paused = false; sound.set(true)
        let rate = Voices.speeds.first { $0.0 == settings["speed"] }?.1 ?? AVSpeechUtteranceDefaultSpeechRate
        guardAgainstSilence(p.text)
        speaker.say(p.text, voice: Voices.pick(p.language, chosen: settings["voice"]), rate: rate) { [weak self] in
            if let self, mine == round { next() }
        }
    }
    private var length = 0
    /// macOS sometimes never says that it finished, for example when the sound device disappears. Axon must not wait for it forever.
    private func guardAgainstSilence(_ text: String? = nil) {
        if let text { length = text.count }
        let mine = round
        watch?.cancel()
        watch = Task { [weak self, length] in
            try? await Task.sleep(for: .seconds(15 + Double(length) / 4)) // the slowest voice says about 8 letters a second
            guard let self, !Task.isCancelled, mine == round else { return }
            speaker.stop(); next()
        }
    }
    public func pause() {
        guard active, !paused else { return }
        paused = true; watch?.cancel(); speaker.pause(); sound.set(false)
    }
    public func resume() {
        guard active, paused else { return }
        paused = false; sound.set(true); guardAgainstSilence(); speaker.resume()
    }
    /// Silence at once.
    public func stop() {
        guard active else { return }
        cuts += 1; round += 1; queue = []; watch?.cancel()
        speaker.stop()
        active = false; paused = false; sound.set(false)
    }
    /// Waits until Axon has said everything and nothing of it is left in the air. False when it was cut off.
    @discardableResult
    public func quiet() async throws -> Bool {
        let before = cuts
        while active || sounding { try await Task.sleep(for: .milliseconds(50)) }
        return cuts == before
    }

    /// Whether these words, heard while Axon talked, may be its own. When it says its own name, nothing can be told apart.
    func echoes(_ heard: String) -> Bool {
        func words(_ s: String) -> [String] { s.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty } }
        func pairs(_ w: [String]) -> [String] { w.count < 2 ? w : zip(w, w.dropFirst()).map { "\($0) \($1)" } }
        if spoken.has(#"(?i)\b(?:\#(names))\b"#) { return true }
        let said = words(heard), own = words(spoken), mine = Set(said.count < 2 ? own : pairs(own)), all = pairs(said)
        return !all.isEmpty && Double(all.filter(mine.contains).count) >= 0.5 * Double(all.count)
    }
}
