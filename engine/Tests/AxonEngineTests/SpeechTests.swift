import Foundation
import Testing

@testable import AxonEngine

private final class Fake: SpeechModel, @unchecked Sendable {
    let name: String, delay: Duration
    private let lock = NSLock()
    private var _stopped = false, _broken = false
    var stopped: Bool { lock.withLock { _stopped } }
    var broken: Bool {
        get { lock.withLock { _broken } }
        set { lock.withLock { _broken = newValue } }
    }
    init(_ n: String, _ d: Duration = .zero) { name = n; delay = d }
    func transcribe(_ pcm: PCM) async throws -> String {
        try await Task.sleep(for: delay)
        if broken { throw AxonError("broken") }
        return name
    }
    func stop() { lock.withLock { _stopped = true } }
}
private final class Starts: @unchecked Sendable { var servers: [Fake] = [] }

/// Which model hears, with stand-ins for both.
struct SpeechChoiceTests {
    private let starts = Starts()
    private func server(_ delay: Duration = .zero) -> Speech.Start {
        { [starts] in let f = Fake("server", delay); starts.servers.append(f); return f }
    }
    private func until(_ what: () async -> Bool) async throws { for _ in 0..<200 where !(await what()) { try await Task.sleep(for: .milliseconds(20)) } }

    @Test func aReadyNeuralEngineNeedsNoServer() async throws {
        let s = try await Speech.start(neural: { Fake("neural") }, server: server())
        #expect(try await s.transcribe([]) == "neural")
        #expect(starts.servers.isEmpty)
    }
    @Test func withoutTheModelTheServerHears() async throws {
        let s = try await Speech.start(neural: nil, server: server())
        #expect(try await s.transcribe([]) == "server")
        await s.stop()
        #expect(starts.servers[0].stopped)
    }
    /// The first load takes minutes, and Axon hears during it.
    @Test func theServerHearsUntilTheNeuralEngineIsReady() async throws {
        let s = try await Speech.start(neural: { try await Task.sleep(for: .milliseconds(600)); return Fake("neural") }, server: server(.milliseconds(1200)), patience: .milliseconds(100))
        async let during = s.transcribe([])
        try await until { await s.neural }
        #expect(!starts.servers[0].stopped) // it still has an answer to give
        #expect(try await during == "server")
        #expect(starts.servers[0].stopped)
        #expect(try await s.transcribe([]) == "neural")
    }
    @Test func aSlowOrBrokenNeuralEngineIsNotUsed() async throws {
        let slow = try await Speech.start(neural: { Fake("neural", .milliseconds(300)) }, server: server(), limit: .milliseconds(100))
        #expect(try await slow.transcribe([]) == "server")
        let broken = try await Speech.start(neural: { throw AxonError("no") }, server: server())
        #expect(try await broken.transcribe([]) == "server")
    }
    @Test func aFailureLaterFallsBackToTheServer() async throws {
        let n = Fake("neural"), s = try await Speech.start(neural: { n }, server: server())
        n.broken = true
        #expect(try await s.transcribe([]) == "server")
        n.broken = false
        #expect(try await s.transcribe([]) == "server")
        #expect(starts.servers.count == 1)
    }
}
