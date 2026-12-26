import Foundation
import Testing

@testable import AxonEngine

/// What a microphone hears when the person talks while the Mac's speakers play: 40 ms late, with a small room's
/// reflections, slightly distorted, plus noise.
struct Room {
    let response: [Float]
    init() {
        var rng = Seeded(s: 11), r = [Float](repeating: 0, count: 2600)
        for i in 640..<r.count { r[i] = Float.random(in: -1...1, using: &rng) * exp(-Float(i - 640) / 420) * 0.35 }
        r[640] = 1; r[655] = -0.5; r[690] = 0.35
        response = r
    }
    func play(_ x: [Float]) -> [Float] {
        let driven = x.map { 12_000 * tanh($0 / 12_000) }
        var out = [Float](repeating: 0, count: x.count)
        for (k, h) in response.enumerated() where abs(h) > 0.002 { for i in k..<x.count { out[i] += h * driven[i - k] } }
        return out
    }
}
struct Seeded: RandomNumberGenerator { var s: UInt64; mutating func next() -> UInt64 { s = s &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407; return s ^ (s >> 32) } }

func loudness(_ x: [Float]) -> Float { sqrt(x.reduce(0) { $0 + $1 * $1 } / Float(max(1, x.count))) }
func cancel(_ mic: [Float], _ speaker: [Float], _ c: EchoCanceller = EchoCanceller()) -> [Float] {
    stride(from: 0, to: mic.count - 255, by: 256).flatMap { c.push(mic: Array(mic[$0..<$0 + 256]), speaker: Array(speaker[$0..<$0 + 256])) }
}
func pcm(_ x: [Float]) -> PCM { x.map { Int16(max(-32768, min(32767, $0))) } }

/// A few bars of chords and a beat.
func music(_ seconds: Int) -> [Float] {
    var rng = Seeded(s: 5)
    let chords: [[Float]] = [[220, 277.2, 329.6], [174.6, 220, 261.6], [196, 246.9, 293.7], [146.8, 220, 293.7]]
    return (0..<seconds * 16_000).map { i in
        let t = Float(i) / 16_000, c = chords[Int(t) % 4], beat = t.truncatingRemainder(dividingBy: 0.5)
        let tones = c.reduce(Float(0)) { s, f in s + sin(2 * .pi * f * t) + 0.5 * sin(4 * .pi * f * t) + 0.25 * sin(6 * .pi * f * t) }
        return tones * 1200 * (0.6 + 0.4 * exp(-beat * 6)) + Float.random(in: -1...1, using: &rng) * 5000 * exp(-beat * 40)
    }
}

@Suite(.serialized) struct EchoTests {
    @Test func removesTheSpeakersAndKeepsQuietRooms() {
        let sound = music(12), mic = Room().play(sound)
        let c = EchoCanceller(), out = cancel(mic, sound, c)
        let left = 20 * log10(loudness(Array(mic.suffix(48_000))) / loudness(Array(out.suffix(48_000))))
        print("music alone: \(left) dB quieter, reported \(c.removed)")
        #expect(left > 30)
        let voice = music(3), same = cancel(voice, [Float](repeating: 0, count: voice.count)) // nothing plays, so nothing may change
        let change = zip(same.dropFirst(256), voice).reduce(Float(0)) { max($0, abs($1.0 - $1.1)) }
        #expect(change < 60, "changed by \(change)")
    }

    /// Nothing is worked out while the speakers are silent. What was learned has to be there when they play again.
    @Test func picksUpWhereItWasAfterSilence() {
        let sound = music(8), quiet = [Float](repeating: 0, count: 2 * 16_000), far = sound + quiet + sound.prefix(16_000)
        var mic = Room().play(far), rng = Seeded(s: 7), voice = [Float](repeating: 0, count: mic.count)
        for i in 144_000..<152_000 { voice[i] = 800 * sin(Float(i) * 0.09) }
        for i in mic.indices { mic[i] += voice[i] + Float.random(in: -20...20, using: &rng) }
        let c = EchoCanceller(), out = cancel(mic, far, c)
        let said = zip(out[144_512..<152_000], voice[144_256...]).map { $0 - $1 }
        #expect(loudness(said) < 40, "the voice changed by \(loudness(said))")
        let again = 161_600..<175_000 // the first second of the music, which would be loud without the filter
        let left = 20 * log10(loudness(Array(mic[again])) / loudness(Array(out[again])))
        print("music after silence: \(left) dB quieter")
        #expect(left > 20)
    }

    /// The wake word and the command after it, with a Russian video and with music playing three times as loud as the person.
    @Test(.enabled(if: FileManager.default.fileExists(atPath: Config.modelFile("ggml-large-v3-turbo-q5_0.bin").path)))
    func hearsCommandsWhileTheMacPlays() async throws {
        let w = try await Whisper.start()
        defer { w.stop() }
        var video: [Float] = []
        for t in [
            "Сегодня мы посмотрим, как устроен этот двигатель и почему он так долго работает.", "Дамы и господа, начинаем первый бой, в синем углу ринга наш чемпион.",
            "А теперь давайте поговорим о погоде на следующей неделе.",
        ] {
            video += try await speak(t, "Milena").map(Float.init)
        }
        while video.count < 24 * 16_000 { video += video }
        let room = Room()
        var table: [String: Int] = [:]
        for (name, sound) in [("video", video), ("music", music(24))] {
            let echo = room.play(sound)
            for voice in ["Samantha", "Daniel", "Rishi", "Moira"] {
                let said = try await speak("Axon, open the calculator", voice).map(Float.init), at = 14 * 16_000
                for louder in [Float(10)] { // how much louder the speakers are than the person, in dB
                    let k = loudness(said) / loudness(Array(echo[at..<at + said.count])) * pow(10, louder / 20)
                    let speaker = sound.map { $0 * k }
                    var mic = echo.map { $0 * k }, rng = Seeded(s: 3)
                    for i in 0..<said.count { mic[at + i] += said[i] }
                    for i in mic.indices { mic[i] += Float.random(in: -20...20, using: &rng) }
                    for (kind, heard) in [("plain", mic), ("clean", cancel(mic, speaker))] {
                        let l = Listener(ears: try ModelEars(), transcribe: { try await w.transcribe($0) })
                        var got: [String] = []
                        for c in chunks(pcm(heard) + gap) { if case .command(let t)? = try await l.push(c) { got.append(t) } }
                        let good = got.count == 1 && got[0].lowercased().contains("calculator")
                        table["\(kind) \(name)", default: 0] += good ? 1 : 0
                        print("ECHO \(name) +\(Int(louder)) dB \(voice) \(kind): \(good ? "ok" : "MISSED") \(got)")
                    }
                }
            }
        }
        print("ECHO of 4 each: \(table)")
        #expect(table["clean video"]! >= 3 && table["clean music"]! >= 3)
    }
}
