import Foundation
import Testing

@testable import AxonEngine

private let g = Guest("axon-speech")

/// Axon's real voice in a guest that has no connection to this Mac's sound, so nothing is heard here.
@Suite(.serialized, .enabled(if: guestTests), .timeLimit(.minutes(8)))
struct SpeakingTests {
    @Test func speaksPausesAndFallsSilentAtOnce() async throws {
        try await g.box.destroy()
        try FileManager.default.createDirectory(at: g.vm.workspace, withIntermediateDirectories: true)
        _ = try await g.box.start()
        var failure: Error?
        do { try await check() } catch { failure = error }
        try await g.box.destroy()
        if let failure { throw failure }
    }
    private func check() async throws {
        let agent = try await g.sh("ps -axo comm= | grep -m1 'tart-guest-agent$'").trimmed, path = try await g.sh("readlink -f '\(agent)'").trimmed
        try await g.sh("bash", VMInit.grant(path, byPath: true, services: ["AudioCapture", "Microphone"]))
        try await g.sh("pkill -x tccd; sudo pkill -x tccd; sleep 1; true")
        try await g.sh("cat > /tmp/axon-room; chmod +x /tmp/axon-room", Data(contentsOf: root.appendingPathComponent("engine/.build/release/axon-room")))
        let log = try await g.sh("cd /tmp && ./axon-room speak out.raw && cp out.raw '/Volumes/My Shared Files/workspace/'")
        print("SPEAK \(log)")
        var at: [String: Double] = [:]
        for l in log.split(separator: "\n") { let w = l.split(separator: " "); if w.count == 2 { at[String(w[0])] = Double(w[1]) } }
        let raw = try Data(contentsOf: g.vm.workspace.appendingPathComponent("out.raw")), sound = raw.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        /// The last moment before `end` with sound in it.
        func last(_ from: Double, _ end: Double) -> Double? {
            let a = Int(from * 16_000), b = min(sound.count, Int(end * 16_000))
            return a < b ? sound[a..<b].lastIndex { abs(Int($0)) > 60 }.map { Double($0) / 16_000 } : nil
        }
        let say = try #require(at["say"]), finished = try #require(at["finished"]), quiet = try #require(at["quiet"]), pause = try #require(at["pause"]), resume = try #require(at["resume"]),
            stop = try #require(at["stop"])
        let end = try #require(last(say, quiet + 0.9)), paused = try #require(last(finished + 0.9, resume)), stopped = try #require(last(resume, 1000))
        print(String(format: "SPEAK last sound %.2f s after finished, %.2f s after pause, %.2f s after stop", end - finished, paused - pause, stopped - stop))
        #expect(end < quiet) // the microphone counts as Axon's own until then
        #expect(paused - pause < 0.4 && stopped > resume && stopped - stop < 0.4)
        let w = try await Whisper.start()
        defer { w.stop() }
        let first = try await w.transcribe(Array(sound[Int(say * 16_000)..<Int(quiet * 16_000)])).lowercased()
        print("SPEAK heard: \(first)")
        #expect(first.contains("report") || first.contains("отч"))
    }
}
