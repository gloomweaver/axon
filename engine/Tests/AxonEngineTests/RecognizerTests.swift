import Foundation
import Testing

@testable import AxonEngine

/// Whisper and Apple's recognizer on the same recordings: names and commands in nine voices, alone and over a video.
/// Milena is not an English voice, so she stands in for a strong accent. Slow, so it runs only with AXON_COMPARE=1, and
/// AXON_ONLY=apple or AXON_ONLY=whisper runs one of the two.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["AXON_COMPARE"] == "1"))
struct ComparisonTests {
    static let voices = ["Samantha", "Daniel", "Karen", "Moira", "Rishi", "Tessa", "Aman", "Tara", "Milena"]
    static let commands = [
        "open Ghostty", "open the calculator", "open Visual Studio Code", "open Telegram and write to Anna", "turn on dark mode in System Settings", "in the sandbox, download the report and unzip it",
        "stop",
    ]
    struct Clip: Sendable { let voice: String, command: String, sound: String, pcm: PCM }

    static func plain(_ s: String) -> [String] { s.lowercased().replacing("[^a-z0-9 ]", with: "").split(separator: " ").map(String.init) }

    /// Each clip is cut the way Listener cuts it: 0.4 s before the voice and 0.7 s after.
    static func clips() async throws -> [Clip] {
        var video: [Float] = []
        for t in ["Сегодня мы посмотрим, как устроен этот двигатель и почему он так долго работает.", "А теперь давайте поговорим о погоде на следующей неделе."] {
            video += try await speak(t, "Milena").map(Float.init)
        }
        let echo = Room().play(video + video + video)
        let sound = video + video + video
        return try await withThrowingTaskGroup(of: [Clip].self) { g in
            for v in voices {
                g.addTask {
                    var out: [Clip] = []
                    for c in commands {
                        let said = try await speak("Axon, \(c)", v).map(Float.init), from = 8 * 16_000
                        var rng = Seeded(s: 3)
                        var alone = [Float](repeating: 0, count: 6400) + said + [Float](repeating: 0, count: 11_520)
                        for i in alone.indices { alone[i] += Float.random(in: -20...20, using: &rng) }
                        out.append(Clip(voice: v, command: c, sound: "alone", pcm: pcm(alone)))
                        for louder in [Float(0), 6] {
                            let end = from + said.count + 11_520
                            let k = loudness(said) / loudness(Array(echo[from..<from + said.count])) * pow(10, louder / 20)
                            var mic = echo[..<end].map { $0 * k }
                            for i in said.indices { mic[from + i] += said[i] }
                            for i in mic.indices { mic[i] += Float.random(in: -20...20, using: &rng) }
                            let clean = cancel(mic, sound[..<end].map { $0 * k })
                            out.append(Clip(voice: v, command: c, sound: "video +\(Int(louder)) dB", pcm: pcm(Array(clean[(from - 6400)...]))))
                        }
                    }
                    return out
                }
            }
            return try await g.reduce(into: []) { $0 += $1 }
        }
    }

    @Test func compares() async throws {
        let clips = try await Self.clips()
        var all: [(String, any Recognizer)] = []
        let apps = SpokenAppNames(["Ghostty", "Calculator", "Visual Studio Code", "Telegram", "System Settings", "Notes", "Mail", "Safari"])
        let only = ProcessInfo.processInfo.environment["AXON_ONLY"]
        if only != "apple" { all.append(("whisper", try await Whisper.start())) }
        if #available(macOS 26, *), only != "whisper" { all.append(("apple", try await AppleSpeech.start(Locale(identifier: "en-US")))) }
        for (name, r) in all {
            defer { r.stop() }
            _ = try await r.transcribe(clips[0].pcm)
            var score: [String: (name: Int, exact: Int, both: Int, n: Int)] = [:], times: [Double] = []
            for c in clips {
                let t = Date(), text = apps.fix(try await r.transcribe(c.pcm))
                times.append(-t.timeIntervalSinceNow * 1000)
                let named = afterName(text) != nil, right = Self.plain(text).suffix(Self.plain(c.command).count) == Self.plain(c.command)[...]
                for k in [c.sound, "voice \(c.voice)", "\"\(c.command)\""] {
                    let s = score[k] ?? (0, 0, 0, 0)
                    score[k] = (s.name + (named ? 1 : 0), s.exact + (right ? 1 : 0), s.both + (named && right ? 1 : 0), s.n + 1)
                }
                if !named || !right { print("COMPARE \(name) \(c.sound) \(c.voice): \"\(c.command)\" -> \"\(text)\"") }
            }
            times.sort()
            for (k, s) in score.sorted(by: { $0.key < $1.key }) { print("SCORE \(name) \(k): name \(s.name), command \(s.exact), both \(s.both) of \(s.n)") }
            print("SCORE \(name) time: median \(Int(times[times.count / 2])) ms, slowest \(Int(times.last!)) ms")
        }
    }
}

@Test func fixesAppNames() {
    let apps = SpokenAppNames(["Ghostty", "Visual Studio Code", "Notes", "Mail", "Maps", "Google Chrome", "Telegram"])
    for heard in ["Ghosti", "Gosti", "ghost tea", "goes tea", "Ghosty"] { #expect(apps.fix("Axon, open \(heard).") == "Axon, open Ghostty.") }
    #expect(apps.fix("Axon, open Visual Studio Cone and the terminal") == "Axon, open Visual Studio Code and the terminal")
    #expect(apps.fix("open the notes") == "open the Notes")
    for other in ["open the door", "open my mail", "what is a ghost tea", "open", "start dictation", "close this window", "открой заметки"] { #expect(apps.fix(other) == other) }
}

/// Hears "Axon" in the first chunk and a voice in every chunk that is not silent.
private final class ScriptedEars: Ears {
    private var first = true
    func wake(_ c: PCM) throws -> Float { defer { first = false }; return first ? 1 : 0 }
    func voice(_ c: PCM) throws -> Float { c[0] == 0 ? 0 : 1 }
    func reset() {}
}
private actor Shown { var all: [String] = []; func add(_ s: String) { all.append(s) } }

@Test func aLongPhraseKeepsItsNewestWords() {
    #expect(newest("open the notes") == "open the notes")
    #expect(newest("one two three four", 9) == "…four")
    #expect(newest("abcdefghij", 4) == "…ghij")
}

@Test func showsTheWordsWhileTheyAreSpoken() async throws {
    let words = ["Axon,", "open", "the", "notes"], shown = Shown(), (stream, sink) = AsyncStream.makeStream(of: String.self)
    let l = Listener(ears: ScriptedEars(), onLive: { sink.yield($0) }, transcribe: { pcm in words.prefix(1 + pcm.count / Embedder.chunk / 6).joined(separator: " ") })
    let watch = Task { for await s in stream { await shown.add(s) } }
    var heard: Heard?
    for i in 0..<32 {
        if let h = try await l.push(PCM(repeating: i < 22 ? 1 : 0, count: Embedder.chunk)) { heard = h }
        try await Task.sleep(for: .milliseconds(5))
    }
    sink.finish(); await watch.value
    let all = await shown.all
    #expect(heard == .command("open the notes"))
    #expect(all.contains("open") && all.contains("open the notes") && all.last == "", "\(all)")
    #expect(!all.contains { $0.contains("Axon") })
}

/// The real recognizer, through the whole listener.
@Test func hearsCommandsWithApple() async throws {
    guard #available(macOS 26, *), let locale = await AppleSpeech.locale(near: Locale(identifier: "en-US")) else { return }
    #expect(await AppleSpeech.locale(near: Locale(identifier: "ru-RU")) == nil)
    let apple = try await AppleSpeech.start(locale)
    #expect(try await apple.transcribe([]) == "")
    #expect(try await apple.transcribe(gap) == "")
    for v in ["Samantha", "Daniel", "Tessa"] {
        let shown = Shown(), (stream, sink) = AsyncStream.makeStream(of: String.self)
        let watch = Task { for await s in stream { await shown.add(s) } }
        let l = Listener(ears: try ModelEars(), onLive: { sink.yield($0) }, transcribe: { try await apple.transcribe($0) })
        var got: [Heard] = []
        for c in chunks(gap + (try await speak("Axon, open Notes and make a list", v)) + gap) {
            if let h = try await l.push(c) { got.append(h) }
            try await Task.sleep(for: .milliseconds(20))
        }
        sink.finish(); await watch.value
        print("APPLE \(v): \(got), live \(await shown.all)")
        guard case .command(let t, _)? = got.first else { Issue.record("\(v) was not heard"); continue }
        #expect(t.lowercased().contains("open notes") && got.count == 1)
    }
}
