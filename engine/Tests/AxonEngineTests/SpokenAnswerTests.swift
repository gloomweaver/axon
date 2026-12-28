import Foundation
import Testing

@testable import AxonEngine

private let lineByLine: Void = { setvbuf(stdout, nil, _IOLBF, 0) }() // shows progress when the output goes to a file
private let speechModels = FileManager.default.fileExists(atPath: Config.modelFile("ggml-large-v3-turbo-q5_0.bin").path)

/// The whole way from sound to an answered question, in real time, with the real speech models and synthetic voices.
/// Nothing is played: the sound goes straight into the engine.
@MainActor @Suite(.serialized, .enabled(if: speechModels)) struct SpokenAnswerTests {
    let base = EngineTests()
    struct Case: Sendable { let name: String, voice: String, says: String, playing: Bool, allowed: Bool, ended: Bool }

    private func live(_ sound: PCM, after wait: Double, _ go: @escaping @Sendable () -> Double?) -> AsyncStream<PCM> {
        AsyncStream { k in
            Task.detached {
                var rest = chunks(sound)[...], next = Date()
                while !Task.isCancelled {
                    next += 0.08
                    try? await Task.sleep(for: .seconds(max(0, next.timeIntervalSinceNow)))
                    let speaks = go().map { $0 >= wait } ?? false
                    if case .terminated = k.yield(speaks ? rest.popFirst() ?? Array(gap.prefix(Embedder.chunk)) : Array(gap.prefix(Embedder.chunk))) { return }
                }
            }
        }
    }
    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var t: Date?
        func start() { lock.withLock { t = Date() } }
        var seconds: Double? { lock.withLock { t.map { -$0.timeIntervalSinceNow } } }
    }

    /// Asks one question and lets the voice speak a second after it appears.
    private func ask(_ c: Case, _ w: Whisper) async throws -> (allowed: Bool, ended: Bool, ms: Int) {
        let said = try await speak(c.says, c.voice), r = base.rig([.call("run_shell", ["cmd": "ls"])]), clock = Clock()
        r.engine.patience = 7
        let playing = c.playing
        let ears = Task {
            try await r.engine.listen(
                to: live(said, after: 1, { clock.seconds }), chime: false, playing: { playing },
                transcribe: {
                    let t = Date(), text = try await w.transcribe($0)
                    print("HEARD \(c.voice) \(c.name): \(text), \(Double($0.count) / 16_000) s of sound in \(Int(-t.timeIntervalSinceNow * 1000)) ms")
                    return text
                })
        }
        defer { ears.cancel() }
        try await base.until { r.engine.hears }
        let run = Task { try await r.engine.run("go") }
        try await base.until { r.engine.snapshot.question != nil }
        r.engine.shown(r.engine.snapshot.question!.id); clock.start()
        let answer = try await run.value
        return (!r.target.calls.isEmpty, answer == Engine.stopped, Int((clock.seconds! - 1 - Double(said.count) / 16_000) * 1000))
    }

    @Test func answersQuestionsByVoice() async throws {
        _ = lineByLine
        let w = try await Whisper.start()
        defer { w.stop() }
        var cases: [Case] = []
        for v in ["Samantha", "Daniel", "Karen", "Moira"] {
            cases += [
                Case(name: "yes", voice: v, says: "Yes.", playing: false, allowed: true, ended: false), Case(name: "no", voice: v, says: "No.", playing: false, allowed: false, ended: false),
                Case(name: "cancel", voice: v, says: "Cancel.", playing: false, allowed: false, ended: false),
                Case(name: "yes over a video", voice: v, says: "Yes.", playing: true, allowed: false, ended: false),
                Case(name: "Axon, yes over a video", voice: v, says: "Axon, yes.", playing: true, allowed: true, ended: false),
                Case(name: "Axon, stop", voice: v, says: "Axon, stop.", playing: true, allowed: false, ended: true),
                Case(name: "talk", voice: v, says: "Yes, I think we should go there tomorrow.", playing: false, allowed: false, ended: false),
            ]
        }
        cases += [
            Case(name: "да", voice: "Milena", says: "Да.", playing: false, allowed: true, ended: false), Case(name: "нет", voice: "Milena", says: "Нет.", playing: false, allowed: false, ended: false),
            Case(name: "Аксон, да", voice: "Milena", says: "Аксон, да.", playing: true, allowed: true, ended: false),
        ]
        var wrong: [String] = []
        // A few at a time, so that the speech server is not the bottleneck.
        for some in stride(from: 0, to: cases.count, by: 4).map({ cases[$0..<min($0 + 4, cases.count)] }) {
            try await withThrowingTaskGroup(of: (Case, (allowed: Bool, ended: Bool, ms: Int)).self) { g in
                for c in some { g.addTask { (c, try await ask(c, w)) } }
                for try await (c, r) in g {
                    let good = r.allowed == c.allowed && r.ended == c.ended
                    print("ANSWER \(c.voice) \(c.name): allowed \(r.allowed), ended \(r.ended), \(r.ms) ms after the voice\(good ? "" : "  WRONG")")
                    #expect(!r.allowed || c.allowed, "\(c.voice) \(c.name) must never allow")
                    if !good { wrong.append("\(c.voice) \(c.name)") }
                }
            }
        }
        print("ANSWER wrong \(wrong.count) of \(cases.count): \(wrong)")
        #expect(wrong.count <= 2)
    }

    /// A video that says "yes" by itself, as the microphone hears it with the Mac's sound removed.
    @Test func aVideoCannotAllowAnything() async throws {
        let w = try await Whisper.start()
        defer { w.stop() }
        var bare = 0, allowed = 0, heard: [String] = []
        for (i, v) in ["Samantha", "Daniel", "Milena", "Moira"].enumerated() {
            let talk =
                v == "Milena"
                ? ["Сегодня мы посмотрим, как устроен этот двигатель.", "Да.", "Поехали дальше.", "Да."]
                : ["Do you want to see how this engine works?", "Yes.", "Then let us open it.", "Yes."]
            var video: PCM = []
            for t in talk { video += try await speak(t, v) + gap }
            let speaker = video.map(Float.init), echo = Room().play(speaker)
            for (kind, sound) in [("removed", cancel(echo, speaker)), ("not removed", echo)] {
                let l = Listener(ears: try ModelEars(), transcribe: { try await w.transcribe($0) })
                for c in chunks(pcm(sound)) {
                    guard case .answer(let t, let named, let short)? = try await l.push(c, question: "\(i)"), !t.isEmpty else { continue }
                    let yes = SpokenAnswer.read(t) == .yes
                    bare += yes && short ? 1 : 0; allowed += yes && named ? 1 : 0
                    heard.append("\(kind) \(v): \(t)")
                }
            }
        }
        print("VIDEO \(heard)\nVIDEO 16 times yes: \(bare) would pass as a bare yes, \(allowed) pass with the name")
        #expect(allowed == 0)
    }

    @Test func everyVoiceCanStop() async throws {
        let w = try await Whisper.start()
        defer { w.stop() }
        for v in ["Samantha", "Daniel", "Karen", "Moira"] {
            let l = Listener(
                ears: try ModelEars(), onWake: { print("STOP \(v) woke") },
                transcribe: {
                    let t = try await w.transcribe($0); print("STOP \(v): \(t)"); return t
                })
            var got: [Heard] = []
            for c in chunks(gap + (try await speak("Axon, stop.", v)) + gap) { if let h = try await l.push(c) { got.append(h) } }
            guard case .command(let t, _)? = got.first else { Issue.record("\(v) could not stop"); continue }
            #expect(Steer.parse(t) == .stop)
        }
    }

    /// Stopping and moving a task while a real model writes. It needs Ollama and most of the GPU: AXON_MODEL_TESTS=1
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AXON_MODEL_TESTS"] == "1")) func steersWhileTheModelIsWriting() async throws {
        _ = lineByLine
        let w = try await Whisper.start()
        defer { w.stop() }
        var good = 0, total = 0
        for v in ["Samantha", "Daniel", "Karen", "Moira"] {
            for (says, to) in [("Axon, stop.", nil), ("Axon, actually do that in the sandbox.", Mode.vmMacOS)] as [(String, Mode?)] {
                let said = try await speak(says, v), host = FakeTarget(), clock = Clock()
                var opened: [Mode] = []
                let e = Engine(mode: .hostCurrent, sandbox: FakeSandbox(), linux: FakeSandbox(), brain: Ollama(), settings: .temporary(), speaker: SilentSpeaker()) { m, _ in
                    opened.append(m)
                    return host
                }
                let ears = Task {
                    try await e.listen(to: live(said, after: 2, { clock.seconds }), chime: false) {
                        let text = try await w.transcribe($0)
                        print("LOAD \(v) heard: \(text)")
                        return text
                    }
                }
                try await base.until { e.hears }
                let run = Task { try await e.run("Do not use any tool. Write a story of 3000 words about a lighthouse.") }
                clock.start()
                let late = Task {
                    try await Task.sleep(for: .seconds(15)); e.cancel()
                }
                let answer = try await run.value, ms = Int((clock.seconds! - 2 - Double(said.count) / 16_000) * 1000)
                late.cancel()
                if to != nil { try? await Task.sleep(for: .milliseconds(300)) }
                let ok = answer == Engine.stopped && ms < 10_000 && e.mode == to ?? .hostCurrent && opened == [.hostCurrent] + (to.map { [$0] } ?? [])
                total += 1; good += ok ? 1 : 0
                print("LOAD \(v) \(says): \(ms) ms after the voice, now on \(e.mode.rawValue)\(ok ? "" : "  WRONG")")
                e.cancel(); ears.cancel()
                while e.busy { try await Task.sleep(for: .milliseconds(20)) }
            }
        }
        print("LOAD \(good) of \(total) good")
        #expect(good >= total - 1)
    }
}
