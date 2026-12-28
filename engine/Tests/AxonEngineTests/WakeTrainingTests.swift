import AVFoundation
import Foundation
import Testing

@testable import AxonEngine

/// Trains real models on voices that the training never hears. Takes about a minute for each phrase, and is far too slow
/// in a debug build: AXON_TRAIN_TESTS=1 ./test.sh engine -c release -Xswiftc -enable-testing --filter WakeTrainingTests
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["AXON_TRAIN_TESTS"] == "1"))
struct WakeTrainingTests {
    /// The highest score while a clip plays, with room noise around it.
    private func score(_ head: WakeHead?, _ clips: [PCM]) throws -> [Float] {
        let w = try WakeWord(head)
        return try clips.map { c in
            w.reset()
            var rng = Dice(5)
            let noisy = (PCM(repeating: 0, count: 24_000) + c + PCM(repeating: 0, count: 12_000)).map { Int16(clamping: Int(Double($0) * 0.4 + (rng.unit() - 0.5) * 60)) }
            return try chunks(noisy).map { try w.push($0) }.max() ?? 0
        }
    }
    private func say(_ t: String, _ v: AVSpeechSynthesisVoice, _ rate: Float) async -> PCM { await SynthSpeaker.say(t, v, rate: rate, with: AVSpeechSynthesizer()) }
    private func share(_ s: [Float]) -> Double { Double(s.count { $0 >= 0.5 }) / Double(max(1, s.count)) }

    @Test(arguments: (ProcessInfo.processInfo.environment["AXON_TRAIN_PHRASES"] ?? "Jarvis:Samantha,Джарвис:Milena").split(separator: ",").map(String.init))
    func learnsAPhrase(_ pair: String) async throws {
        let parts = pair.split(separator: ":").map(String.init), text = parts[0]
        let person = try #require(SynthSpeaker.voices.first { $0.name.hasPrefix(parts[1]) })
        let phrase = WakePhrase(text), rates: [Float] = [0.4, 0.44, 0.48, 0.5, 0.53, 0.56]
        var own: [PCM] = [], ordinary: [PCM] = []
        for r in rates { own.append(await say(text, person, r)) }
        for t in (phrase.cyrillic ? WakeTrainer.russian : WakeTrainer.english).prefix(2) { ordinary.append(await say(t, person, 0.5)) }
        // The person's voice and every fifth other voice never appear among the training voices.
        let rest = SynthSpeaker.voices.filter { $0.identifier != person.identifier }
        let held = Set(rest.enumerated().filter { $0.offset % 5 == 0 }.map(\.element.identifier) + [person.identifier])
        var report: [String] = []
        for withOwn in [true, false] {
            var t = WakeTrainer(phrase, own: withOwn ? own : [], ordinary: withOwn ? ordinary : [])
            t.skip = { held.contains($0.identifier) }
            let start = Date(), r = try await t.train { _ in }, seconds = -start.timeIntervalSinceNow
            var mine: [PCM] = [], mineOther: [PCM] = [], others: [PCM] = [], othersOther: [PCM] = []
            for r: Float in [0.42, 0.46, 0.51, 0.55] { for s in ["", "!", "?"] { mine.append(await say(text + s, person, r)) } }
            for s in (phrase.cyrillic ? WakeTrainer.russian : WakeTrainer.english).dropFirst(2) { mineOther.append(await say(s, person, 0.5)) }
            for v in rest where held.contains(v.identifier) && (v.language.hasPrefix("en") || v.language.hasPrefix("uk")) {
                others.append(await say(text, v, 0.5)); for s in WakeTrainer.english.suffix(3) { othersOther.append(await say(s, v, 0.5)) }
            }
            report.append(
                "\(text) by \(person.name), own recordings \(withOwn): \(Int(seconds)) s, person \(share(try score(r.head, mine))) of \(mine.count), other voices \(share(try score(r.head, others))) of \(others.count), "
                    + "person's other speech \(share(try score(r.head, mineOther))), others' other speech \(share(try score(r.head, othersOther))), false triggers per hour \(r.falseTriggersPerHour)")
            if withOwn {
                #expect(share(try score(r.head, mine)) > 0.9)
                #expect(share(try score(r.head, mineOther)) < 0.1 && r.falseTriggersPerHour < 8) // the window warns from 8
            }
        }
        print(report.joined(separator: "\n"))
    }
}
