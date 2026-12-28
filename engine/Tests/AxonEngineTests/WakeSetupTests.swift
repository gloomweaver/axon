import AVFoundation
import Foundation
import Testing

@testable import AxonEngine

/// Goes through the whole setup with computer voices as the microphone. Nothing is played aloud.
@MainActor
@Suite(.serialized, .enabled(if: FileManager.default.fileExists(atPath: Config.modelFile("silero_vad.onnx").path)))
struct WakeSetupTests {
    private final class Room: @unchecked Sendable { var said = "" }
    private let engine: Engine, room = Room(), mic: AsyncStream<PCM>.Continuation, listening: Task<Void, Error>, store: WakeStore

    init() async throws {
        store = WakeStore(FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        engine = Engine(store: store)
        let (stream, k) = AsyncStream.makeStream(of: PCM.self)
        mic = k
        listening = Task { [engine, room] in try await engine.listen(to: stream, chime: false, transcribe: { _ in room.said }) }
        try await until { engine.speech != nil }
    }
    private func until(_ done: () -> Bool) async throws {
        for _ in 0..<1000 where !done() { try await Task.sleep(for: .milliseconds(10)) }
        try #require(done())
    }
    private func hear(_ text: String, as said: String? = nil) async throws {
        room.said = said ?? text
        let v = try #require(SynthSpeaker.voices.first { $0.name.hasPrefix("Samantha") })
        for c in chunks(await SynthSpeaker.say(text, v, rate: 0.5, with: AVSpeechSynthesizer()) + gap) { mic.yield(c) }
    }
    private func setup() -> WakeSetup {
        let s = WakeSetup(engine)
        s.train = { t, progress in
            #expect(t.own.count == WakeSetup.takes && t.ordinary.count == 2)
            progress(0.5)
            // A model that knows nothing: the name check has to find the phrase alone.
            return .init(falseTriggersPerHour: 0, head: WakeHead(mean: .init(repeating: 0, count: WakeHead.inputs), scale: .init(repeating: 1e6, count: WakeHead.inputs), seed: 1))
        }
        return s
    }
    private func recordAll(_ s: WakeSetup) async throws {
        s.record("Jarvis")
        for i in 1...WakeSetup.takes { try await hear("Jarvis"); try await until { s.done == i || s.step == .reading } }
        #expect(s.step == .reading)
        for t in s.sentences { let n = s.done; try await hear(t); try await until { s.done > n || s.step != .reading } }
    }

    @Test func theNewPhraseReplacesTheOldOneOnlyWhenAccepted() async throws {
        defer { listening.cancel(); try? FileManager.default.removeItem(at: store.folder) }
        let s = setup()
        s.record("Stop")
        #expect(s.step == .choosing)
        try await recordAll(s)
        try await until { s.step == .trying }
        #expect(engine.phrase == .axon && store.current.phrase == .axon && !s.recommended)
        try await hear("Good morning everyone")
        try await hear("Jarvis"); try await until { s.done == 1 }
        try await hear("Jarvis"); try await until { s.done == 2 }
        #expect(s.recommended)
        try s.accept()
        #expect(engine.phrase.text == "Jarvis" && store.current.phrase.text == "Jarvis" && engine.tap == nil && s.step == .choosing)
        // The listener follows without a restart.
        try await hear("Jarvis"); try await until { engine.heard == "Heard: Jarvis" }
        try engine.useDefaultPhrase()
        #expect(engine.phrase == .axon && store.current.head == nil)
    }
    @Test func cancelingKeepsTheOldPhrase() async throws {
        defer { listening.cancel() }
        let s = setup()
        try await recordAll(s)
        try await until { s.step == .trying }
        s.cancel()
        #expect(engine.phrase == .axon && engine.tap == nil && s.step == .choosing && store.current.phrase == .axon)
    }
    @Test func aPhraseThatIsNeverUnderstoodIsRefused() async throws {
        defer { listening.cancel() }
        let s = setup()
        s.record("Jarvis")
        for _ in 0..<4 { let n = s.note; try await hear("Jarvis", as: "Good morning \(UUID().uuidString.prefix(3))"); try await until { s.note != n || s.step != .recording } }
        guard case .failed = s.step else { Issue.record("\(s.step)"); return }
        #expect(engine.tap == nil)
    }
}
