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
    public init(_ head: WakeHead? = nil) throws { word = try WakeWord(head); detector = try VoiceDetector() }
    public func wake(_ c: PCM) throws -> Float { try word.push(c) }
    public func voice(_ c: PCM) throws -> Float { try detector.push(c) }
    public func reset() { word.reset(); detector.reset() }
}

public enum Heard: Equatable, Sendable {
    case command(String)
    case dictation(String)
}

/// The text after "Axon", or nil when the name was not said. Accepts common ways whisper spells it.
public func afterName(_ text: String) -> String? {
    guard let r = text.range(of: #"(?i)^\W*(?:(?:hey|ok|okay|hi)\W+)?(?:axons?|axel|axen|axan|axxon|achsen|akson|aksen|exon|аксон|аксен|аксель)\b\W*"#, options: .regularExpression) else { return nil }
    return String(text[r.upperBound...]).trimmed
}

/// Turns a stream of 80 ms chunks into commands. The wake model only opens the gate: the transcript must
/// also start with the phrase, so a false trigger is dropped.
public actor Listener {
    private enum State { case asleep, hearing, waiting }
    private let ears: Ears, phrase: WakePhrase, transcribe: @Sendable (PCM) async throws -> String
    private let threshold: Float = 0.5, silence = 9, followUpChunks = 80, preRoll = 20, longest = 190
    private var ring: [PCM] = [], speech: [PCM] = [], state = State.asleep, named = false, quiet = 0, waited = 0
    private var dictating = false
    private let onState: @Sendable (Status?) -> Void, onWake: @Sendable () -> Void
    private let onText: @Sendable (String, Bool) -> Void
    private var reported: Status?

    public init(
        ears: Ears, phrase: WakePhrase = .axon, onState: @escaping @Sendable (Status?) -> Void = { _ in }, onWake: @escaping @Sendable () -> Void = {},
        onText: @escaping @Sendable (String, Bool) -> Void = { _, _ in },
        transcribe: @escaping @Sendable (PCM) async throws -> String
    ) {
        self.ears = ears; self.phrase = phrase; self.onState = onState; self.onWake = onWake; self.onText = onText; self.transcribe = transcribe
    }
    private func report() {
        let s: Status? = dictating ? .dictating : state == .asleep ? nil : .listening
        if s != reported { reported = s; onState(s) }
    }

    /// Keeps the microphone open for a while without the wake word.
    public func followUp() { state = .waiting; named = false; waited = 0; speech = []; quiet = 0; report() }
    public func toggleDictation() { dictating.toggle(); if dictating { followUp() } else { sleep() } }
    public func sleep() { state = .asleep; speech = []; ring = []; dictating = false; ears.reset(); report() }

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
            if quiet < silence, speech.count < longest { return nil }
            return try await finish()
        }
    }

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
        guard phrase.after(text) != nil else { return nil }
        onWake()
        named = true
        return try await finish(text)
    }

    private func finish(_ known: String? = nil) async throws -> Heard? {
        let wasNamed = named, text = if let known { known } else { try await transcribe(speech.flatMap { $0 }).trimmed }
        let rest = phrase.after(text)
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
    private let helper: Helper, url: URL, lock = NSLock()
    private var name = WakePhrase.axon
    /// The phrase to expect. Its spelling guides whisper, and app names here make it hear the name in noise.
    public var phrase: WakePhrase {
        get { lock.withLock { name } }
        set { lock.withLock { name = newValue } }
    }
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

    /// The languages this Mac is set up for, in whisper's codes.
    static let languages: Set<String> = {
        let sources = TISCreateInputSourceList([kTISPropertyInputSourceType as String: kTISTypeKeyboardLayout as String] as CFDictionary, false)?.takeRetainedValue() as? [TISInputSource] ?? []
        let typed = sources.compactMap { s in
            TISGetInputSourceProperty(s, kTISPropertyInputSourceLanguages).flatMap { (Unmanaged<CFArray>.fromOpaque($0).takeUnretainedValue() as? [String])?.first }
        }
        return Set((["en"] + Locale.preferredLanguages + typed).map { String($0.prefix { $0 != "-" }) })
    }()
    /// Whisper guesses the language, and for one short word it often guesses wrong. A language nobody uses here is read again
    /// in the language of the phrase, which is English unless its letters say otherwise.
    public func transcribe(_ pcm: PCM) async throws -> String {
        let (text, language) = try await transcribe(pcm, "auto")
        let code = Self.codes[language] ?? language
        let own = phrase.language
        return language.isEmpty || code == own || Self.languages.contains(code) ? text : try await transcribe(pcm, own).0
    }
    /// Whisper answers with English names.
    private static let codes: [String: String] = Dictionary(
        Locale.LanguageCode.isoLanguageCodes.compactMap { c in Locale(identifier: "en").localizedString(forLanguageCode: c.identifier).map { ($0.lowercased(), c.identifier) } },
        uniquingKeysWith: { a, b in a.count <= b.count ? a : b })
    private func transcribe(_ pcm: PCM, _ language: String) async throws -> (String, String) {
        let b = "axon-\(UUID().uuidString)"
        var body = Data()
        for (k, v) in [("response_format", "verbose_json"), ("temperature", "0"), ("language", language), ("prompt", phrase.text + ".")] {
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

extension Engine {
    /// Connects a source of audio, normally the microphone, to the engine. Runs until the audio ends.
    public func listen<S: AsyncSequence>(to source: S, chime: Bool = true, transcribe: (@Sendable (PCM) async throws -> String)? = nil) async throws where S.Element == PCM {
        let whisper = transcribe == nil ? try await Whisper.start() : nil
        let recognize = transcribe ?? { try await whisper!.transcribe($0) }
        func listener(_ v: Voice) throws -> Listener {
            whisper?.phrase = v.phrase
            let l = Listener(
                ears: try ModelEars(v.head), phrase: v.phrase, onState: { s in Task { @MainActor [weak self] in self?.hearing = s } },
                onWake: { if chime { Task { @MainActor in NSSound(named: "Tink")?.play() } } },
                onText: { t, named in
                    Task { @MainActor [weak self] in self?.heard = t.isEmpty ? "Heard nothing after the name" : named ? "Heard: \(t)" : "Heard no \"\(v.phrase.text)\" in: \(t)" }
                },
                transcribe: recognize)
            onPanic = { Task { await l.sleep() } }
            onDictate = { Task { await l.toggleDictation() } }
            return l
        }
        var current = voice, ears = try listener(current)
        speech = { pcm, phrase in
            whisper?.phrase = phrase
            return try await recognize(pcm)
        }
        defer { whisper?.stop(); hearing = nil; speech = nil }
        for try await chunk in source {
            if muted { if hearing != nil { await ears.sleep() }; continue }
            if let tap {
                if hearing != nil { await ears.sleep() }
                await tap(chunk)
                continue
            }
            // The setup of a phrase changes what whisper expects.
            if let whisper, whisper.phrase != current.phrase { whisper.phrase = current.phrase }
            if voice.id != current.id {
                await ears.sleep()
                do { ears = try listener(voice); current = voice } catch { fail(error); voice = current }
            }
            let heard: Heard?
            do { heard = try await ears.push(chunk) } catch { fail(error); await ears.sleep(); continue }
            switch heard {
            case nil: continue
            case .dictation(let text): do { try await dictate(text) } catch { fail(error) }
            case .command(let text):
                if busy {
                    // Speech during a task can only stop it.
                    if text.has(#"(?i)^(stop|cancel|abort|halt|стоп|отмена)\W*$"#) { cancel() }
                    continue
                }
                // Not awaited, so that "Axon, stop" is still heard while the task runs.
                let l = ears
                Task {
                    _ = try? await run(text); if !muted { await l.followUp() }
                }
            }
        }
    }
}
