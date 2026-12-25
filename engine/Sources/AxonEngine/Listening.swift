import AppKit
import Carbon.HIToolbox
import Foundation

public protocol Ears: AnyObject {
    func wake(_ c: PCM) throws -> Float
    func voice(_ c: PCM) throws -> Float
    func reset()
}
public final class ModelEars: Ears {
    private let word: WakeWord, detector: VoiceDetector
    public init() throws { word = try WakeWord(); detector = try VoiceDetector() }
    public func wake(_ c: PCM) throws -> Float { try word.push(c) }
    public func voice(_ c: PCM) throws -> Float { try detector.push(c) }
    public func reset() { word.reset(); detector.reset() }
}

public enum Heard: Equatable, Sendable {
    case command(String)
    case dictation(String)
}

/// The text after "Axon", or nil when the name was not said. Accepts common ways speech recognition spells it.
public func afterName(_ text: String) -> String? {
    guard let r = text.range(of: #"(?i)^\W*(?:(?:hey|ok|okay|hi)\W+)?(?:\#(spellings))\b\W*"#, options: .regularExpression) else { return nil }
    return String(text[r.upperBound...]).trimmed
}
private let spellings = "axons?|axel|axen|axan|axxon|achsen|akson|aksen|accent|exx?one?|ekson|аксон|аксен|аксель|эксон|эксен"

/// Turns a stream of 80 ms chunks into commands. The wake model only opens the gate: the transcript must
/// also start with "Axon", so a false trigger is dropped.
public actor Listener {
    private enum State { case asleep, hearing, waiting }
    private let ears: Ears, transcribe: @Sendable (PCM) async throws -> String
    private let threshold: Float = 0.5, silence = 9, followUpChunks = 80, preRoll = 20, longest = 190
    private var ring: [PCM] = [], speech: [PCM] = [], state = State.asleep, named = false, quiet = 0, waited = 0
    private var dictating = false
    private let onState: @Sendable (Status?) -> Void, onWake: @Sendable () -> Void
    private let onText: @Sendable (String, Bool) -> Void
    private var reported: Status?
    /// Gets the words of a phrase for Axon while it is spoken, and "" once it ends. Nil when the recognizer is too slow for that.
    private let onLive: (@Sendable (String) -> Void)?
    private var phrases = 0, reading = false, unread = 0
    private let liveEvery = 4

    public init(
        ears: Ears, onLive: (@Sendable (String) -> Void)? = nil, onState: @escaping @Sendable (Status?) -> Void = { _ in }, onWake: @escaping @Sendable () -> Void = {},
        onText: @escaping @Sendable (String, Bool) -> Void = { _, _ in },
        transcribe: @escaping @Sendable (PCM) async throws -> String
    ) {
        self.ears = ears; self.onLive = onLive; self.onState = onState; self.onWake = onWake; self.onText = onText; self.transcribe = transcribe
    }
    private func report() {
        let s: Status? = dictating ? .dictating : state == .asleep ? nil : .listening
        if s != reported { reported = s; onState(s) }
    }

    /// Keeps the microphone open for a while without the wake word.
    public func followUp() { endLive(); state = .waiting; named = false; waited = 0; speech = []; quiet = 0; report() }
    public func toggleDictation() { dictating.toggle(); if dictating { followUp() } else { sleep() } }
    public func sleep() { endLive(); state = .asleep; speech = []; ring = []; dictating = false; ears.reset(); report() }

    public func push(_ chunk: PCM) async throws -> Heard? {
        ring.append(chunk)
        if ring.count > preRoll { ring.removeFirst() }
        let voice = try ears.voice(chunk) > 0.5
        switch state {
        case .asleep:
            guard try ears.wake(chunk) >= threshold else { return try await secondChance(chunk, voice) }
            onWake()
            state = .hearing; named = true; quiet = 0
            speech = ring // the name itself, for the second check
            report()
            return nil
        case .waiting:
            if voice { state = .hearing; quiet = 0; speech = Array(ring.suffix(5)) } else { waited += 1; if waited >= followUpChunks { sleep() } }
            return nil
        case .hearing:
            speech.append(chunk)
            quiet = voice ? 0 : quiet + 1
            if quiet < silence, speech.count < longest { readAloud(); return nil }
            return try await finish()
        }
    }

    /// Reads what was said so far without holding up the microphone. One reading at a time, and a late one is dropped.
    private func readAloud() {
        unread += 1
        guard let onLive, !reading, unread >= liveEvery, quiet < liveEvery else { return }
        reading = true; unread = 0
        let phrase = phrases, wasNamed = named, pcm = speech.flatMap { $0 }
        Task {
            let text = (try? await transcribe(pcm))?.trimmed ?? ""
            reading = false
            let said = wasNamed ? afterName(text) ?? "" : text
            if phrase == phrases, !said.isEmpty { onLive(said) }
        }
    }
    private func endLive() { phrases += 1; unread = 0; onLive?("") }

    /// The wake model misses some voices. So every phrase is also transcribed once it ends, and forgotten
    /// at once unless it starts with the name.
    private func secondChance(_ chunk: PCM, _ voice: Bool) async throws -> Heard? {
        if speech.isEmpty {
            guard voice else { return nil }
            speech = Array(ring.suffix(5)); quiet = 0
            return nil
        }
        speech.append(chunk)
        quiet = voice ? 0 : quiet + 1
        if quiet < silence, speech.count < longest { return nil }
        let text = try await transcribe(speech.flatMap { $0 }).trimmed
        speech = []; quiet = 0
        guard afterName(text) != nil else { return nil }
        onWake()
        named = true
        return try await finish(text)
    }

    private func finish(_ known: String? = nil) async throws -> Heard? {
        let wasNamed = named, text = if let known { known } else { try await transcribe(speech.flatMap { $0 }).trimmed }
        let rest = afterName(text)
        onText(text, !wasNamed || rest != nil)
        if wasNamed, rest == nil { sleep(); return nil }
        let said = rest ?? text
        if dictating {
            if said.has(#"(?i)^(?:stop|end|finish) (?:dictation|dictating)\W*$"#) { sleep(); return nil }
            followUp()
            return text.isEmpty ? nil : .dictation(text)
        }
        if said.isEmpty { followUp(); return nil }
        if let r = said.range(of: #"(?i)^(?:start )?dictat(?:e|ion)\b[\s,.:!]*"#, options: .regularExpression) {
            dictating = true
            followUp()
            let first = String(said[r.upperBound...]).trimmed
            return first.isEmpty ? nil : .dictation(first)
        }
        sleep()
        return .command(said)
    }
}

/// Keeps whisper loaded in a local server, so each request only pays for inference.
public final class Whisper: @unchecked Sendable {
    private let helper: Helper, url: URL
    private init(_ h: Helper, _ u: URL) { helper = h; url = u }

    public static func start() async throws -> Whisper {
        let model = Config.modelFile("ggml-large-v3-turbo-q5_0.bin")
        guard FileManager.default.fileExists(atPath: model.path) else { throw AxonError("The speech model is missing. Run: ./setup.sh") }
        let port = try freePort()
        let w = Whisper(try Helper("whisper-server", ["-m", model.path, "--host", "127.0.0.1", "--port", "\(port)", "-l", "auto", "-nt"]), URL(string: "http://127.0.0.1:\(port)")!)
        for _ in 0..<150 {
            if (try? await URLSession.shared.data(for: URLRequest(url: w.url, timeoutInterval: 0.5))) != nil { return w }
            try await Task.sleep(for: .milliseconds(200))
        }
        w.stop()
        throw AxonError("whisper-server did not start.")
    }
    private static func freePort() throws -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var a = sockaddr_in(), n = socklen_t(MemoryLayout<sockaddr_in>.size)
        a.sin_family = sa_family_t(AF_INET); a.sin_addr.s_addr = inet_addr("127.0.0.1")
        let ok = withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, n) == 0 && getsockname(fd, $0, &n) == 0 } }
        guard ok else { throw AxonError("No free port") }
        return Int(UInt16(bigEndian: a.sin_port))
    }

    /// Teaches whisper how the name is spelled. App names here make it hear the name in noise.
    static let prompt = "Axon."
    /// The languages this Mac is set up for, in whisper's codes.
    static let languages: Set<String> = {
        let sources = TISCreateInputSourceList([kTISPropertyInputSourceType as String: kTISTypeKeyboardLayout as String] as CFDictionary, false)?.takeRetainedValue() as? [TISInputSource] ?? []
        let typed = sources.compactMap { s in
            TISGetInputSourceProperty(s, kTISPropertyInputSourceLanguages).flatMap { (Unmanaged<CFArray>.fromOpaque($0).takeUnretainedValue() as? [String])?.first }
        }
        return Set((["en"] + Locale.preferredLanguages + typed).map { String($0.prefix { $0 != "-" }) })
    }()
    /// Whisper guesses the language, and for one short word it often guesses wrong. A language nobody uses here is read again as English.
    public func transcribe(_ pcm: PCM) async throws -> String {
        let (text, language) = try await transcribe(pcm, "auto")
        let code = Self.codes[language] ?? language
        return language.isEmpty || Self.languages.contains(code) ? text : try await transcribe(pcm, "en").0
    }
    /// Whisper answers with English names.
    private static let codes: [String: String] = Dictionary(
        Locale.LanguageCode.isoLanguageCodes.compactMap { c in Locale(identifier: "en").localizedString(forLanguageCode: c.identifier).map { ($0.lowercased(), c.identifier) } },
        uniquingKeysWith: { a, b in a.count <= b.count ? a : b })
    private func transcribe(_ pcm: PCM, _ language: String) async throws -> (String, String) {
        let b = "axon-\(UUID().uuidString)"
        var body = Data()
        for (k, v) in [("response_format", "verbose_json"), ("temperature", "0"), ("language", language), ("prompt", Self.prompt)] {
            body += Data("--\(b)\r\nContent-Disposition: form-data; name=\"\(k)\"\r\n\r\n\(v)\r\n".utf8)
        }
        body += Data("--\(b)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"a.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8) + Wav.encode(pcm) + Data("\r\n--\(b)--\r\n".utf8)
        var r = URLRequest(url: url.appendingPathComponent("inference"), timeoutInterval: 30)
        r.httpMethod = "POST"
        r.setValue("multipart/form-data; boundary=\(b)", forHTTPHeaderField: "Content-Type")
        let (data, _) = try await URLSession.shared.upload(for: r, from: body)
        let reply = try JSONSerialization.jsonObject(with: data) as? JSON
        guard let text = reply?["text"] as? String else { throw AxonError("whisper-server gave no text.") }
        // Whisper marks non-speech as [BLANK_AUDIO], (music) and so on.
        return (text.replacing(#"\[[^\]]*\]|\([^)]*\)"#, with: "").replacing(#"\s+"#, with: " ").trimmed, reply?["language"] as? String ?? "")
    }
    public func stop() { helper.stop() }
}

/// The end of a long phrase, from a whole word on, so that one line shows the newest words.
func newest(_ text: String, _ length: Int = 55) -> String {
    guard text.count > length else { return text }
    let end = text.suffix(length)
    return "…" + (end.firstIndex(of: " ").map { end[end.index(after: $0)...] } ?? end)
}

extension Engine {
    /// Connects a source of audio, normally the microphone, to the engine. Runs until the audio ends.
    public func listen<S: AsyncSequence>(to source: S, chime: Bool = true, transcribe: (@Sendable (PCM) async throws -> String)? = nil) async throws where S.Element == PCM {
        let recognizer = transcribe == nil ? try await startRecognizer(Config.speech, log: { log($0) }) : nil, apps = AppNames.installed()
        defer { recognizer?.stop(); hearing = nil; live = "" }
        let show: @Sendable (String) -> Void = { t in Task { @MainActor [weak self] in self?.live = newest(t) } }
        let listener = Listener(
            ears: try ModelEars(), onLive: recognizer?.live == true ? show : nil,
            onState: { s in Task { @MainActor [weak self] in self?.hearing = s } },
            onWake: { if chime { Task { @MainActor in NSSound(named: "Tink")?.play() } } },
            onText: { t, named in
                Task { @MainActor [weak self] in self?.heard = t.isEmpty ? "Heard nothing after the name" : named ? "Heard: \(t)" : "Heard no \"Axon\" in: \(t)" }
            },
            transcribe: transcribe ?? { try await recognizer!.transcribe($0) })
        onPanic = { Task { await listener.sleep() } }
        onDictate = { Task { await listener.toggleDictation() } }
        for try await chunk in source {
            if muted { if hearing != nil { await listener.sleep() }; continue }
            let heard: Heard?
            do { heard = try await listener.push(chunk) } catch { fail(error); await listener.sleep(); continue }
            switch heard {
            case nil: continue
            case .dictation(let text): do { try await dictate(text) } catch { fail(error) }
            case .command(let said):
                let text = apps.fix(said)
                if busy {
                    // Speech during a task can only stop it.
                    if text.has(#"(?i)^(stop|cancel|abort|halt|стоп|отмена)\W*$"#) { cancel() }
                    continue
                }
                // Not awaited, so that "Axon, stop" is still heard while the task runs.
                Task {
                    _ = try? await run(text); if !muted { await listener.followUp() }
                }
            }
        }
    }
}
