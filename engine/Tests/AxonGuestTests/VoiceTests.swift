import Foundation
import Testing

@testable import AxonEngine

private let g = Guest("axon-voice")

/// Always asks for the same command, then finishes.
private final class OneCommand: Brain, @unchecked Sendable {
    let cmd: String
    init(_ c: String) { cmd = c }
    func chat(_ m: [Message], tools: [Tool]) async throws -> Message {
        m.last?.role == "tool" ? Message(role: "assistant", content: "done") : Message(role: "assistant", content: "", calls: [ToolCall("run_shell", ["cmd": cmd])])
    }
    func look(_: String, _: String) async throws -> String { "" }
}

/// Spoken answers and "Axon, stop" from sound to their effect in a guest. The sound goes straight into the engine, so nothing is played.
@MainActor @Suite(.serialized, .enabled(if: guestTests), .timeLimit(.minutes(6)))
struct VoiceTests {
    private func say(_ text: String) async throws -> PCM {
        let f = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: f) }
        _ = try await Programs.run("say", ["-v", "Samantha", "-o", f.path, "--data-format=LEI16@16000", text])
        return try Wav.decode(Data(contentsOf: f))
    }
    /// Runs a command as if the guest were the person's own screen, and says something once the moment has come.
    private func task(_ cmd: String, _ says: String, _ w: Whisper, when: @escaping @MainActor (Engine) async throws -> Bool) async throws -> String {
        let said = try await say(says), e = Engine(mode: .hostCurrent, sandbox: g.box, brain: OneCommand(cmd)) { _, _ in try await g.open() }
        let (sound, out) = AsyncStream<PCM>.makeStream()
        let mic = Task {
            let quiet = PCM(repeating: 0, count: Embedder.chunk)
            var rest: PCM?, next = Date()
            while !Task.isCancelled {
                if rest == nil, try await when(e) { rest = PCM(repeating: 0, count: 16_000) + said; next = Date() }
                next += 0.08
                try await Task.sleep(for: .seconds(max(0, next.timeIntervalSinceNow)))
                if let r = rest, r.count >= Embedder.chunk { out.yield(Array(r.prefix(Embedder.chunk))); rest = Array(r.dropFirst(Embedder.chunk)) } else { out.yield(quiet) }
            }
        }
        let ears = Task { try await e.listen(to: sound, chime: false, transcribe: { try await w.transcribe($0) }) }
        defer { mic.cancel(); ears.cancel() }
        try await until("the listener") { e.hears }
        let run = Task { try await e.run("go") }
        if says != "Axon, stop." || cmd.hasPrefix("touch") {
            try await until("the question", seconds: 30) { e.snapshot.question != nil }
            e.shown(e.snapshot.question!.id)
        } else {
            e.ask = { _ in true }
        }
        let answer = try await run.value
        await e.close()
        return answer
    }

    @Test func a_boots() async throws {
        try await g.boot()
        try await VMInit.deploy(g.tart, g.name) // the image can have an older daemon
        try await g.connect()
    }
    @Test func theVoiceDecidesWhetherACommandRuns() async throws {
        let w = try await Whisper.start()
        defer { w.stop() }
        for (says, runs) in [("Axon, yes.", true), ("Yes.", false), ("Axon, no.", false), ("Axon, stop.", false)] {
            try await g.sh("rm -f /tmp/voice")
            let answer = try await task("touch /tmp/voice", says, w) { $0.snapshot.question?.expires != nil }
            let ran = try await g.sh("ls /tmp/voice 2>/dev/null || true").contains("voice")
            print("VOICE \(says) \(answer), command ran: \(ran)")
            #expect(ran == runs, "\(says)")
        }
    }
    @Test func stopEndsTheRunningCommand() async throws {
        let w = try await Whisper.start()
        defer { w.stop() }
        func alive() async throws -> Bool { try await !g.sh("pgrep -f '^sleep 46.5' || true").trimmed.isEmpty }
        #expect(try await task("sleep 46.5", "Axon, stop.", w) { _ in try await alive() } == "Stopped.")
        try await until("the command's end") { try await !alive() }
    }
    @Test func stopEndsTypingBetweenTwoKeys() async throws {
        try await g.launch()
        _ = try await g.call("type", ["id": try id(try await g.tree(), "Name", "TextField"), "text": ""])
        _ = try ok(try await g.call("open_app", ["name": "axon-testapp"]))
        func typed() async throws -> Int { try await g.tree().text.match(#"TextField "Name" value="(x*)""#)?[1]?.count ?? 0 }
        let call = Task { try await g.call("type", ["text": String(repeating: "x", count: 600)]) }
        try await pause(2)
        call.cancel()
        await #expect(throws: CancellationError.self) { try await call.value }
        try await pause(0.5)
        let n = try await typed()
        try await pause(1)
        print("VOICE typing stopped after \(n) of 600")
        let later = try await typed()
        #expect(n > 0 && n < 600 && later == n)
    }
    @Test func z_cleansUp() async throws { try await g.close() }
}
