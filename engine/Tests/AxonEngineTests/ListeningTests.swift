import Foundation
import Testing

@testable import AxonEngine

/// Speaks with a built-in voice into 16 kHz samples.
func speak(_ text: String, _ voice: String = "Samantha") async throws -> PCM {
    let f = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
    defer { try? FileManager.default.removeItem(at: f) }
    _ = try await Programs.run("say", ["-v", voice, "-o", f.path, "--data-format=LEI16@16000", text])
    return try Wav.decode(Data(contentsOf: f))
}
let gap: PCM = (0..<24_000).map { _ in Int16.random(in: -3...3) }
func chunks(_ p: PCM) -> [PCM] { stride(from: 0, to: p.count - Embedder.chunk, by: Embedder.chunk).map { Array(p[$0..<$0 + Embedder.chunk]) } }

@Test func findsTheNameInATranscript() {
    #expect(afterName("Axon, open Notes.") == "open Notes.")
    #expect(afterName("Hey Axon") == "")
    #expect(afterName("Exxon, stop.") == "stop." && afterName("Accent, open Notes.") == "open Notes.")
    #expect(afterName("Accents are hard") == nil && afterName("Excellent, stop.") == nil)
    #expect(afterName("Аксон, открой заметки") == "открой заметки")
    #expect(afterName("The Saxon king") == nil)
}
@Test func wavRoundTrip() throws { #expect(try Wav.decode(Wav.encode([1, -2, 32767, -32768])) == [1, -2, 32767, -32768]) }

/// The app keeps only the stream, so the stream has to keep the microphone.
@Test func theStreamKeepsTheMicrophoneAlive() {
    weak var mic: Microphone?
    var stream: AsyncThrowingStream<PCM, Error>?
    do {
        let m = Microphone(access: { _ in })
        mic = m; stream = m.chunks()
    }
    #expect(mic != nil)
    withExtendedLifetime(stream) {}
}

/// Muting has to close the microphone, not only ignore it.
@MainActor @Test func mutingClosesTheMicrophone() async throws {
    let engine = Engine(open: { _, _ in throw AxonError("Not used") }), (sound, feed) = AsyncStream.makeStream(of: PCM.self)
    var calls: [Bool] = []
    engine.muted = true // before the microphone is there
    let work = Task { try await engine.listen(to: sound, chime: false, pause: { calls.append($0) }, transcribe: { _ in "" }) }
    while calls.isEmpty, !work.isCancelled { try await Task.sleep(for: .milliseconds(20)) }
    engine.muted = false; engine.muted = false; engine.toggleDictation()
    for _ in 0..<100 where engine.hearing != .dictating { try await Task.sleep(for: .milliseconds(20)) }
    #expect(engine.hearing == .dictating)
    engine.muted = true
    for _ in 0..<100 where engine.hearing != nil { try await Task.sleep(for: .milliseconds(20)) }
    #expect(engine.hearing == nil && calls == [true, false, true])
    feed.finish()
    try await work.value
}

/// Always listen acts on speech without needing the wake word, while still ignoring Axon's own voice.
@Test func alwaysListenActsWithoutWakeWord() async throws {
    final class FakeEars: Ears {
        var speaking = false
        func wake(_: PCM) throws -> Float { 0 }
        func voice(_: PCM) throws -> Float { speaking ? 1 : 0 }
        func reset() {}
    }
    let ears = FakeEars(), chunk = PCM(repeating: 0, count: Embedder.chunk)
    let listener = Listener(ears: ears, alwaysListen: true, transcribe: { _ in "open Notes" })
    // Axon's own speech must not trigger a command.
    ears.speaking = true
    for _ in 0..<4 { #expect(try await listener.push(chunk, own: true) == nil) }
    ears.speaking = false
    for _ in 0..<10 { #expect(try await listener.push(chunk, own: false) == nil) }
    // Normal user speech without "Axon" triggers a command once silence follows.
    ears.speaking = true
    for _ in 0..<4 { #expect(try await listener.push(chunk, own: false) == nil) }
    ears.speaking = false
    var heard: Heard?
    for _ in 0..<12 { if let h = try await listener.push(chunk, own: false) { heard = h; break } }
    #expect(heard == .command("open Notes", []))
}

private final class Counter: @unchecked Sendable { var n = 0, times: [Double] = [], heard: [String] = [] }

/// The real models on synthetic voices. Serialized, because whisper is timed.
@Suite(.serialized, .enabled(if: FileManager.default.fileExists(atPath: Config.modelFile("ggml-large-v3-turbo-q5_0.bin").path)))
struct SpeechTests {
    private func hear(_ whisper: any SpeechModel, _ voice: String, _ texts: [String]) async throws -> (heard: [Heard], wakes: Int, log: Counter) {
        let c = Counter()
        let l = Listener(
            ears: try ModelEars(), onWake: { c.n += 1 },
            transcribe: { pcm in
                let t = Date(), s = try await whisper.transcribe(pcm)
                c.times.append(-t.timeIntervalSinceNow * 1000); c.heard.append(s)
                return s
            })
        var pcm = gap
        for t in texts { pcm += try await speak(t, voice) + gap }
        var out: [Heard] = []
        for k in chunks(pcm) { if let h = try await l.push(k) { out.append(h) } }
        print("\(voice): \(c.heard) \(c.times.map { Int($0) }) ms")
        return (out, c.n, c)
    }
    @Test func hearsCommandsAndDictationAndIgnoresOtherSpeech() async throws {
        try await check(Whisper.start())
    }
    static let neural = ModelSpec.list.first { $0.name == ModelSpec.neuralSpeech }!
    @Test(.enabled(if: neural.complete(in: Config.models))) func hearsTheSameOnTheNeuralEngine() async throws {
        try await check(NeuralWhisper.start(Self.neural.place(in: Config.models)!))
    }
    private func check(_ w: any SpeechModel) async throws {
        defer { w.stop() }
        for v in ["Samantha", "Daniel", "Karen"] {
            let r = try await hear(w, v, ["Axon, open Notes and make a list"])
            guard case .command(let t, _)? = r.heard.first else { Issue.record("\(v) was not heard: \(r)"); continue }
            #expect(t.lowercased().contains("open notes") && r.heard.count == 1)
        }
        let split = try await hear(w, "Samantha", ["Axon", "open the calculator"])
        if case .command(let t, _)? = split.heard.first { #expect(t.lowercased().contains("calculator")) } else { Issue.record("split command: \(split)") }
        let d = try await hear(w, "Samantha", ["Axon, dictate", "Hello world, this is a test.", "stop dictation"])
        if case .dictation(let t)? = d.heard.first { #expect(t.contains("this is a test") && d.heard.count == 1) } else { Issue.record("dictation: \(d)") }
        #expect(try await hear(w, "Daniel", ["The Saxon king took action", "Jackson asked for access"]).heard.isEmpty)
        // The name in the prompt must not make whisper hear it in silence or noise.
        for level in [0, 30, 600] { #expect(afterName(try await w.transcribe((0..<24_000).map { _ in Int16.random(in: -Int16(level)...Int16(level)) })) == nil) }
        let ru = try await hear(w, "Milena", ["Аксон, открой заметки"])
        if case .command(let t, _)? = ru.heard.first { #expect(t.lowercased().contains("открой заметки")) } else { Issue.record("Russian: \(ru)") }
    }
    /// The wake model here only knows "Axon", so this shows that the name check follows the phrase on its own.
    @Test func hearsOtherPhrases() async throws {
        let w = try await Whisper.start()
        defer { w.stop() }
        for (name, voice, text, want) in [
            ("Jarvis", "Daniel", "Jarvis, open Notes", "open notes"), ("Hey computer", "Samantha", "Hey computer, open Notes", "open notes"),
            ("Джарвис", "Milena", "Джарвис, открой заметки", "открой заметки"),
        ] {
            let phrase = WakePhrase(name)
            w.phrase = phrase
            let l = Listener(ears: try ModelEars(), phrase: phrase, transcribe: { try await w.transcribe($0) })
            var out: [Heard] = []
            for k in chunks(gap + (try await speak(text, voice)) + gap + (try await speak("The report is on the desk", voice)) + gap) { if let h = try await l.push(k) { out.append(h) } }
            guard case .command(let t, _)? = out.first, out.count == 1 else { Issue.record("\(name): \(out)"); continue }
            // Whisper sometimes joins the words, as in "OpenNotes".
            #expect(t.lowercased().replacing(" ", with: "").contains(want.replacing(" ", with: "")), "\(name): \(t)")
        }
    }
    @Test func listeningIsCheap() throws {
        let ears = try ModelEars(), c = PCM(repeating: 0, count: Embedder.chunk), t = Date()
        for _ in 0..<200 { _ = try ears.wake(c); _ = try ears.voice(c) }
        let ms = -t.timeIntervalSinceNow * 1000 / 200
        print("listening: \(ms) ms for each 80 ms of audio")
        #expect(ms < 20)
    }
}
