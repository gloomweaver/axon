import AVFoundation
import Foundation
import Testing

@testable import AxonEngine

private let g = Guest("axon-test")

/// Axon's own microphone class with real macOS sound: one player in the guest is the video, the other is the person.
/// The guest runs without a connection to this Mac's sound, so nothing is heard or recorded here.
@Suite(.serialized, .enabled(if: guestTests), .timeLimit(.minutes(8)))
struct HearingTests {
    private func wav(_ name: String, _ samples: PCM) throws {
        try Wav.encode(samples).write(to: g.vm.workspace.appendingPathComponent(name))
    }
    private func say(_ text: String, _ voice: String) async throws -> PCM {
        let f = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: f) }
        _ = try await Programs.run("say", ["-v", voice, "-o", f.path, "--data-format=LEI16@16000", text])
        return try Wav.decode(Data(contentsOf: f))
    }
    private func commands(_ sound: PCM, _ w: Whisper) async throws -> [String] {
        let l = Listener(ears: try ModelEars(), transcribe: { try await w.transcribe($0) })
        var out: [String] = []
        let all = sound + PCM(repeating: 0, count: 24_000)
        for i in stride(from: 0, to: all.count - Embedder.chunk, by: Embedder.chunk) {
            if case .command(let t, _)? = try await l.push(Array(all[i..<i + Embedder.chunk])) { out.append(t) }
        }
        return out
    }

    private func prepare() async throws {
        try await g.boot()
        let agent = try await g.sh("ps -axo comm= | grep -m1 'tart-guest-agent$'").trimmed
        let path = try await g.sh("readlink -f '\(agent)'").trimmed
        try await g.sh("bash", VMInit.grant(path, byPath: true, services: ["AudioCapture", "Microphone"]))
        try await g.sh("pkill -x tccd; sudo pkill -x tccd; sleep 1; true")
        try await g.sh("cat > /tmp/axon-room; chmod +x /tmp/axon-room", Data(contentsOf: root.appendingPathComponent("engine/.build/release/axon-room")))
    }

    /// Muted, macOS must not count Axon among the apps that record.
    @Test func mutingLetsGoOfTheMicrophone() async throws {
        try await prepare()
        try wav("tone.wav", (0..<20 * 16_000).map { Int16(3000 * sin(Double($0) * 0.17)) })
        let log = try await g.sh("cd /tmp && cp '/Volumes/My Shared Files/workspace/tone.wav' . && ./axon-room tone.wav tone.wav mute")
        print(log)
        #expect(log.contains("mute: open hears, closed deaf, open hears"))
    }

    @Test func hearsThePersonOverAVideo() async throws {
        try await prepare()
        var video: PCM = []
        for t in ["Сегодня мы посмотрим, как устроен этот двигатель и почему он так долго работает.", "Дамы и господа, начинаем первый бой, в синем углу ринга наш чемпион."] {
            video += try await say(t, "Milena")
        }
        while video.count < 22 * 16_000 { video += video }
        try wav("video.wav", video)
        let w = try await Whisper.start()
        defer { w.stop() }
        var plain = 0, clean = 0
        for voice in ["Samantha", "Daniel", "Rishi", "Moira"] {
            let said = try await say("Axon, open the calculator", voice), at = 14 * 16_000
            let person = PCM(repeating: 0, count: at) + said + PCM(repeating: 0, count: 32_000)
            try wav("person.wav", person)
            try await g.sh("cd /tmp && cp '/Volumes/My Shared Files/workspace/'{video,person}.wav . && ./axon-room video.wav person.wav out.raw && cp out.raw '/Volumes/My Shared Files/workspace/'")
            let raw = try Data(contentsOf: g.vm.workspace.appendingPathComponent("out.raw"))
            let heard = raw.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
            let mixed = zip(person, video).map { Int16(max(-32768, min(32767, Int($0) + Int($1)))) }
            let a = try await commands(mixed, w), b = try await commands(heard, w)
            print("HEARING \(voice): plain \(a), Axon \(b), \(heard.count / 16_000) s")
            func good(_ c: [String]) -> Bool { c.count == 1 && c[0].lowercased().contains("calculator") }
            plain += good(a) ? 1 : 0; clean += good(b) ? 1 : 0
        }
        print("HEARING of 4: plain \(plain), Axon \(clean)")
        #expect(clean >= 3 && clean > plain)
    }
}
