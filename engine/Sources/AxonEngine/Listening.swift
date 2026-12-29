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
    /// With the sound it was read from, when that is wanted.
    case command(String, PCM = [])
    case dictation(String)
    /// A phrase said while a question was open. The name is cut off, and named says whether it was there. Short means it was hardly longer than one word.
    case answer(String, named: Bool, short: Bool)
}

/// How speech recognition spells the name.
let names = "axons?|axel|axen|axan|axxon|achsen|akson|aksen|accent|exx?one?|ekson|аксон|аксен|аксель|эксон|эксен"
/// The text after "Axon", or nil when the name was not said. Accepts common ways whisper spells it.
public func afterName(_ text: String) -> String? {
    guard let r = text.range(of: #"(?i)^\W*(?:(?:hey|ok|okay|hi)\W+)?(?:\#(names))\b\W*"#, options: .regularExpression) else {
        return nil
    }
    return String(text[r.upperBound...]).trimmed
}

/// Turns a stream of 80 ms chunks into commands. The wake model only opens the gate: the transcript must
/// also start with "Axon", so a false trigger is dropped.
public actor Listener {
    private enum State { case asleep, hearing, waiting }
    private let ears: Ears, phrase: WakePhrase, transcribe: @Sendable (PCM) async throws -> String
    private let threshold: Float = 0.5, silence = 9, followUpChunks = 80, preRoll = 20, longest = 190
    private var ring: [PCM] = [], speech: [PCM] = [], state = State.asleep, named = false, quiet = 0, waited = 0
    private var dictating = false, alwaysListen = false
    /// The open question, and how long it has been quiet since it opened. An answer has to start after a pause.
    private var question: String?, pause = 0
    /// Whether Axon itself could be heard during the phrase being collected, and during the last one that ended.
    private var mixed = false, sinceOwn = 1000
    /// How loud Axon's own voice lately was in the microphone, and how often somebody talked over it without meaning Axon.
    private var levels: [Float] = [], interruptions = 0, margin: Float = 1.3
    /// After such a pause: how many pieces ago it was, and whether anybody was heard since. Axon's own voice ends with the pause, a person goes on.
    private var probe: Int?, goesOn = false
    public private(set) var overheard = false
    public var awake: Bool { state != .asleep }
    private let onState: @Sendable (Status?) -> Void, onWake: @Sendable () -> Void, onTalk: @Sendable () -> Void
    private let onText: @Sendable (String, Bool) -> Void, keepsSound: @Sendable () -> Bool
    private let look: @Sendable () async -> Pointed?
    private var seen: Task<Pointed?, Never>?
    private var reported: Status?
    /// Gets the words of a phrase for Axon while it is spoken, and "" once it ends.
    private let onLive: (@Sendable (String) -> Void)?
    private var phrases = 0, reading = false, unread = 0
    private let liveEvery: Int

    public init(
        ears: Ears, phrase: WakePhrase = .axon, alwaysListen: Bool = false, liveEvery: Int = 4, onLive: (@Sendable (String) -> Void)? = nil,
        onState: @escaping @Sendable (Status?) -> Void = { _ in }, onWake: @escaping @Sendable () -> Void = {}, onTalk: @escaping @Sendable () -> Void = {},
        onText: @escaping @Sendable (String, Bool) -> Void = { _, _ in },
        keepsSound: @escaping @Sendable () -> Bool = { false },
        look: @escaping @Sendable () async -> Pointed? = { nil },
        transcribe: @escaping @Sendable (PCM) async throws -> String
    ) {
        self.ears = ears; self.phrase = phrase; self.alwaysListen = alwaysListen; self.liveEvery = liveEvery; self.onLive = onLive; self.onState = onState; self.onWake = onWake; self.onTalk = onTalk; self.onText = onText; self.keepsSound = keepsSound; self.look = look; self.transcribe = transcribe
    }
    private func report() {
        let s: Status? = dictating ? .dictating : state == .asleep ? nil : .listening
        if s != reported { reported = s; onState(s) }
    }

    /// Keeps the microphone open for a while without the wake word.
    public func followUp() {
        if alwaysListen, !dictating { sleep(); return }
        state = .waiting; named = false; waited = 0; speech = []; ring = []; quiet = 0; mixed = false; endLive(); report()
    }
    public func setAlwaysListen(_ on: Bool) {
        alwaysListen = on
        if !on, state == .hearing, !named, !dictating { sleep() }
    }
    public func toggleDictation() { dictating.toggle(); if dictating { followUp() } else { sleep() } }
    public func sleep() { state = .asleep; probe = nil; speech = []; ring = []; seen = nil; dictating = false; endLive(); ears.reset(); report() }
    private func glance() { seen = Task.detached(priority: .userInitiated) { [look] in await look() } }
    /// Hands over what came with the last command and forgets it.
    public func takeSeen() -> Task<Pointed?, Never>? { defer { seen = nil }; return seen }

    /// With a question, every phrase is heard as an answer to it. `own` says that Axon is talking, or just was.
    public func push(_ chunk: PCM, question open: String? = nil, own: Bool = false) async throws -> Heard? {
        if open != question { turn(to: open) }
        if own, question != nil || state != .asleep && !named {
            // Without the name, this could be Axon's own voice. It must never answer a question, be typed, or give an order.
            ring = []; speech = []; quiet = 0; pause = 0; named = false
            if state != .asleep { state = .waiting }
            return nil
        }
        sinceOwn = own ? 0 : sinceOwn + 1
        if own { mixed = true }
        overheard = mixed
        ring.append(chunk)
        if ring.count > preRoll { ring.removeFirst() }
        let voice = try ears.voice(chunk) > 0.5
        if question != nil { return try await answer(chunk, voice) }
        switch state {
        case .asleep:
            let woke = try ears.wake(chunk) >= threshold, over = talksOver(chunk, voice, own)
            if woke || over {
                glance()
                if woke { onWake() } else { onTalk() }
                probe = woke ? nil : 0; goesOn = false
                state = .hearing; named = true; quiet = 0; mixed = sinceOwn < preRoll
                speech = woke ? ring : ring.suffix(8) // the name itself, for the second check
                report()
                return nil
            }
            if alwaysListen {
                guard !own, voice else { return nil }
                glance()
                state = .hearing; named = false; quiet = 0; mixed = sinceOwn < preRoll
                speech = Array(ring.suffix(5))
                report()
                return nil
            }
            return try await secondChance(chunk, voice)
        case .waiting:
            if voice {
                state = .hearing; quiet = 0; speech = Array(ring.suffix(5))
                if !dictating { glance() }
            } else {
                waited += 1; if waited >= followUpChunks { sleep() }
            }
            return nil
        case .hearing:
            speech.append(chunk)
            if let n = probe {
                goesOn = goesOn || n >= 3 && voice
                probe = n < 6 ? n + 1 : nil
                if n == 6, !goesOn { margin *= 1.15; interruptions -= 1; sleep(); return nil }
            }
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
        let n = phrases, wasNamed = named, pcm = speech.flatMap { $0 }
        Task {
            let text = (try? await transcribe(pcm))?.trimmed ?? ""
            reading = false
            let said = wasNamed ? (phrase.after(text) ?? "") : (phrase.after(text) ?? text)
            if n == phrases, !said.isEmpty { onLive(said) }
        }
    }
    private func endLive() { phrases += 1; unread = 0; onLive?("") }

    /// Over Axon's voice the wake model rarely recognizes the name. So anybody who is clearly louder than what is left of that voice
    /// makes it pause, and the words then decide. After a few times without the name it reads on, since people are just talking.
    private func talksOver(_ chunk: PCM, _ voice: Bool, _ own: Bool) -> Bool {
        guard own else {
            if sinceOwn > 40 { levels = []; interruptions = 0; margin = 1.3 }
            return false
        }
        let level = (chunk.reduce(Float(0)) { $0 + Float($1) * Float($1) } / Float(chunk.count)).squareRoot()
        if voice, levels.count >= 8, interruptions < 3, level > margin * max(60, levels.max()!) { interruptions += 1; return true }
        levels = levels.suffix(39) + [level]
        return false
    }

    private func turn(to open: String?) {
        // Nothing said before the question may count as an answer to it.
        if open != nil { ring = []; ears.reset() }
        question = open; speech = []; quiet = 0; pause = 0; named = false; waited = 0
        state = dictating && open == nil ? .waiting : .asleep
        report()
    }
    private func answer(_ chunk: PCM, _ voice: Bool) async throws -> Heard? {
        if try ears.wake(chunk) >= threshold, !named {
            onWake()
            named = true; speech = ring; quiet = 0 // starts afresh, since a video may have been talking for a while
            return nil
        }
        if speech.isEmpty {
            if pause < 3 {
                // Still the end of something said before the question.
                pause = voice ? 0 : pause + 1
                return voice ? .answer("", named: false, short: false) : nil
            }
            if voice { speech = Array(ring.suffix(5)); quiet = 0 }
            return nil
        }
        speech.append(chunk)
        quiet = voice ? 0 : quiet + 1
        if quiet < silence, speech.count < longest { return nil }
        let short = speech.count <= 5 + 15 + silence, all = speech.flatMap { $0 }
        speech = []; quiet = 0; named = false
        let text = try await transcribe(all).trimmed, rest = phrase.after(text)
        onText(text, true)
        return .answer(rest ?? text, named: rest != nil, short: short)
    }

    /// The wake model misses some voices. So every phrase is also transcribed once it ends, and forgotten
    /// at once unless it starts with the name.
    private func secondChance(_ chunk: PCM, _ voice: Bool) async throws -> Heard? {
        if speech.isEmpty {
            guard voice else { return nil }
            speech = Array(ring.suffix(5)); quiet = 0; mixed = sinceOwn < 5
            return nil
        }
        speech.append(chunk)
        quiet = voice ? 0 : quiet + 1
        if quiet < silence, speech.count < longest { return nil }
        let text = try await transcribe(speech.flatMap { $0 }).trimmed
        guard called(text) != nil else { speech = []; quiet = 0; return nil }
        glance() // late, but the selection is usually still there
        onWake()
        named = true
        return try await finish(text)
    }

    /// Like afterName. But someone who talks over Axon says the name in the middle of what the microphone hears.
    private func called(_ text: String) -> String? {
        phrase.after(text) ?? (overheard ? text.match(#"(?i)^.*\b(?:\#(names))\b\W*(.*)$"#)?[1]?.trimmed : nil)
    }

    static let dictate = #"(?i)^(?:start )?dictat(?:e|ion)\b[\s,.:!]*"#
    private func finish(_ known: String? = nil) async throws -> Heard? {
        let sound = speech, wasNamed = named, text = if let known { known } else { try await transcribe(speech.flatMap { $0 }).trimmed }
        let rest = wasNamed ? called(text) : phrase.after(text)
        onText(text, !wasNamed || rest != nil)
        if wasNamed, rest == nil {
            sleep()
            // Speech recognition can drop the name that the wake model heard. Stopping by mistake costs little, so "stop" still counts.
            let end = overheard ? Speakable.sentences(text).last?.trimmed ?? "" : text
            return Steer.parse(end) == .stop || overheard && Settings.plain(end).has("^(?:\(Engine.quiet))$") ? .command(end) : nil
        }
        let said = rest ?? text
        if dictating {
            if said.has(#"(?i)^(?:stop|end|finish) (?:dictation|dictating)\W*$"#) { sleep(); return nil }
            followUp()
            return text.isEmpty ? nil : .dictation(text)
        }
        if said.isEmpty {
            if alwaysListen { sleep() } else { followUp() }
            return nil
        }
        // Over Axon's own voice, the engine first checks who said it.
        if !overheard, let r = said.range(of: Self.dictate, options: .regularExpression) {
            dictating = true
            followUp()
            let first = String(said[r.upperBound...]).trimmed
            return first.isEmpty ? nil : .dictation(first)
        }
        let now = seen
        sleep()
        seen = now
        return .command(said, keepsSound() ? sound.flatMap { $0 } : [])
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

    public static func start(_ file: URL? = nil) async throws -> Whisper {
        let model = file ?? Config.modelFile("ggml-large-v3-turbo-q5_0.bin")
        guard FileManager.default.fileExists(atPath: model.path) else { throw AxonError("The speech model is missing. Run: axon models download") }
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

    /// The languages this Mac is set up for, in whisper's codes. macOS ends an app that reads its keyboards off the main thread.
    @MainActor static let languages: Set<String> = {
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
        let langs = await Self.languages
        let own = phrase.language(in: langs)
        return language.isEmpty || code == own || langs.contains(code) ? text : try await transcribe(pcm, own).0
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
        return (Self.words(text), reply?["language"] as? String ?? "")
    }
    /// Whisper marks non-speech as [BLANK_AUDIO], (music) and so on.
    static func words(_ text: String) -> String { text.replacing(#"\[[^\]]*\]|\([^)]*\)"#, with: "").replacing(#"\s+"#, with: " ").trimmed }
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
    /// `pause` closes the source while Axon is muted, and opens it again after that.
    /// `playing` says whether the Mac's speakers may be heard in it. A bare "yes" then answers nothing.
    public func listen<S: AsyncSequence>(
        to source: S, chime: Bool = true, pause: @escaping (Bool) -> Void = { _ in }, playing: @escaping @Sendable () -> Bool = { true },
        look: @escaping @Sendable () async -> Pointed? = Pointed.look, transcribe: (@Sendable (PCM) async throws -> String)? = nil
    ) async throws where S.Element == PCM {
        let recognizer = transcribe == nil ? try await startRecognizer(Config.speech, log: { log($0) }) : nil, apps = SpokenAppNames.installed()
        let whisper = recognizer as? Whisper
        let recognize: @Sendable (PCM) async throws -> String = transcribe ?? { try await recognizer!.transcribe($0) }
        let show: @Sendable (String) -> Void = { [weak self] t in Task { @MainActor in self?.live = newest(t) } }
        func makeListener(_ v: Wake) throws -> Listener {
            whisper?.phrase = v.phrase
            let l = Listener(
                ears: try ModelEars(v.head), phrase: v.phrase, alwaysListen: alwaysListen, liveEvery: recognizer?.live == true ? 4 : 8, onLive: recognizer != nil ? show : nil,
                onState: { [weak self] s in
                    Task { @MainActor in
                        self?.hearing = s; if s == .dictating { self?.hush() }
                    }
                },
                onWake: { [weak self] in
                    Task { @MainActor in
                        self?.voice.pause() // so that the rest of the command is clear
                        if chime, self?.wakeChime != false { NSSound(named: "Tink")?.play() }
                    }
                },
                onTalk: { [weak self] in Task { @MainActor in self?.voice.pause() } },
                onText: { [weak self] t, named in
                    Task { @MainActor in self?.heard = t.isEmpty ? "Heard nothing after the name" : named ? "Heard: \(t)" : "Heard no \"\(v.phrase.text)\" in: \(t)" }
                },
                keepsSound: { [traces] in traces?.isOn() == true },
                look: look, transcribe: recognize)
            onPanic = { Task { await l.sleep() } }
            onMute = { off in
                pause(off); if off { Task { await l.sleep() } }
            }
            onAlwaysListen = { on in Task { await l.setAlwaysListen(on) } }
            onDictate = { Task { await l.toggleDictation() } }
            return l
        }
        var current = wake, ears = try makeListener(current)
        speech = { pcm, phrase in
            whisper?.phrase = phrase
            return try await recognize(pcm)
        }
        defer { recognizer?.stop(); hearing = nil; hears = false; speech = nil; live = ""; audioLevel = 0 }
        if muted { pause(true) }
        // Each piece gets its time here, because the loop below falls behind while speech is recognized.
        let (sounds, out) = AsyncThrowingStream<Sound, Error>.makeStream(bufferingPolicy: .bufferingNewest(1000))
        let pump = Task.detached { [voice] in
            do {
                for try await c in source { out.yield(Sound(pcm: c, at: Date(), playing: playing(), own: voice.sounding)) }
                out.finish()
            } catch { out.finish(throwing: error) }
        }
        defer { pump.cancel() }
        hears = true
        for try await sound in sounds {
            if sound.playing { played = sound.at }
            defer { reached = sound.at }
            if muted || deaf {
                audioLevel = 0
                if hearing != nil { await ears.sleep() }; voice.resume(); continue
            }
            if !sound.pcm.isEmpty {
                let rms = (sound.pcm.reduce(Float(0)) { $0 + Float($1) * Float($1) } / Float(sound.pcm.count)).squareRoot() / 32768
                audioLevel = min(1, (rms * 6.5).squareRoot())
            }
            if let tap {
                if hearing != nil { await ears.sleep() }
                await tap(sound.pcm)
                continue
            }
            // The setup of a phrase changes what whisper expects.
            if let whisper, whisper.phrase != current.phrase { whisper.phrase = current.phrase }
            if wake.id != current.id {
                await ears.sleep()
                do { ears = try makeListener(wake); current = wake } catch { fail(error); wake = current }
            }
            let heard: Heard?
            let open = asking(sound.at)
            do { heard = try await ears.push(sound.pcm, question: open, own: sound.own) } catch { fail(error); await ears.sleep(); continue }
            switch heard {
            case nil: if voice.paused, await !ears.awake { voice.resume() } // nothing was meant for Axon, so it reads on
            case .dictation(let text): do { try await dictate(text) } catch { fail(error) }
            case .answer(let text, let named, let short):
                if named, steer(text, ears) { continue }
                if let open { heardAnswer(open, text, named: named, short: short, at: sound.at) }
            case .command(let said, let audio):
                let text = apps.fix(said)
                let seen = await ears.takeSeen()
                await command(text, ears, overheard: ears.overheard, sound: audio, seen: seen)
            }
        }
    }

    private func command(_ text: String, _ listener: Listener, overheard: Bool, sound: PCM = [], seen: Task<Pointed?, Never>?) async {
        if Steer.parse(text) == .stop || (voice.active || overheard) && Settings.plain(text).has("^(?:\(Self.quiet))$") { return cancel(whole: Steer.parse(text) == .stop) }
        if overheard, voice.echoes(text) { return voice.resume() }
        if text.has(Listener.dictate) { return toggleDictation() }
        if !busy, Intent.wantsToType(text) { voice.stop(); onType(); return }
        if settings.hear(text) != nil {
            _ = try? await run(text, spoken: true, aloud: true, sound: sound)
            return voice.resume()
        }
        let reading = voice.active
        voice.stop()
        // Speech during a task can only stop it, move it, or give a value a skill asked for, unless all that is left of the task is to read something aloud. A coding agent makes way for any request.
        if busy, !visitors.working, steer(text, listener) || fill(nil, text) || !reading { return }
        cancel()
        work(listener) {
            while self.busy { try await Task.sleep(for: .milliseconds(10)) }
            return try await self.run(text, spoken: true, aloud: true, sound: sound, seen: seen)
        }
    }

    /// Not awaited, so that "Axon, stop" is still heard while the task runs.
    private func work(_ listener: Listener, _ task: @escaping @MainActor () async throws -> String) {
        Task {
            let answer = try? await task()
            // Someone who stopped a task wants quiet, and one that moved is still running.
            guard answer != Self.stopped, (try? await voice.quiet()) == true, !muted, !busy else { return }
            await listener.followUp()
        }
    }
    /// Acts on what was said to a running task, without the model. Returns false when it was something else.
    @discardableResult
    private func steer(_ text: String, _ listener: Listener) -> Bool {
        switch Steer.parse(text) {
        case nil: return false
        case .stop: cancel()
        case .move(let m): if m != mode { work(listener) { try await self.move(to: m) } }
        }
        return true
    }
}
