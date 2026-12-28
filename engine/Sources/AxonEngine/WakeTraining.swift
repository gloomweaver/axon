import AVFoundation
import Foundation

/// Real sound without any wake phrase, as openWakeWord embeddings: 10.7 hours of speech, music and noise.
/// The first half teaches a model what to ignore. The second half only measures false triggers.
final class RealSound: @unchecked Sendable {
    private let data: Data, start: Int
    let rows: Int
    init(_ file: URL = Config.modelFile("validation_set_features.npy")) throws {
        guard let d = try? Data(contentsOf: file, options: .alwaysMapped), d.count > 128, d.prefix(6) == Data([0x93] + "NUMPY".utf8) else {
            throw AxonError("The sound library for training is missing. Run ./setup.sh, then build Axon again.")
        }
        data = d; start = 10 + Int(d[8]) + Int(d[9]) << 8; rows = (d.count - start) / (96 * 4)
    }
    func copy(_ row: Int, to out: UnsafeMutablePointer<Float>) {
        data.withUnsafeBytes { UnsafeMutableRawPointer(out).copyMemory(from: $0.baseAddress! + start + row * 96 * 4, byteCount: WakeHead.inputs * 4) }
    }
    /// How often a model would wake up by mistake.
    func falseTriggersPerHour(_ head: WakeHead, threshold: Float = 0.5) -> Double {
        let first = rows / 2, last = rows - WakeWord.window, block = 4096
        var found = [[Int]](repeating: [], count: (last - first + block - 1) / block)
        found.withUnsafeMutableBufferPointer { f in
            nonisolated(unsafe) let f = f
            DispatchQueue.concurrentPerform(iterations: f.count) { b in
                let from = first + b * block, n = min(block, last - from)
                var x = [Float](repeating: 0, count: n * WakeHead.inputs)
                x.withUnsafeMutableBufferPointer { p in for i in 0..<n { copy(from + i, to: p.baseAddress! + i * WakeHead.inputs) } }
                f[b] = head(x).enumerated().filter { $0.element > threshold }.map { from + $0.offset }
            }
        }
        // Triggers within two seconds of each other are one event.
        var events = 0, before = -100
        for i in found.joined() { if i - before > 25 { events += 1 }; before = i }
        return Double(events) / (Double(last - first) * 0.08 / 3600)
    }
}

/// Says texts with the voices of macOS, straight into memory.
enum SynthSpeaker {
    static var voices: [AVSpeechSynthesisVoice] { AVSpeechSynthesisVoice.speechVoices().filter { !$0.voiceTraits.contains(.isNoveltyVoice) } }

    private final class Reply: @unchecked Sendable {
        private let lock = NSLock()
        private var samples: [Float] = [], rate = 0.0, waiting: CheckedContinuation<PCM, Never>?
        init(_ k: CheckedContinuation<PCM, Never>) { waiting = k }
        func add(_ b: AVAudioPCMBuffer) {
            lock.withLock {
                rate = b.format.sampleRate
                let n = Int(b.frameLength), step = b.stride
                if let p = b.floatChannelData?[0] { for i in 0..<n { samples.append(p[i * step]) } }
                if let p = b.int16ChannelData?[0] { for i in 0..<n { samples.append(Float(p[i * step]) / 32768) } }
            }
        }
        func finish() {
            lock.withLock {
                waiting?.resume(returning: rate > 0 ? resampled(samples, from: rate) : [])
                waiting = nil
            }
        }
    }
    /// Empty when the voice cannot say the text.
    static func say(_ text: String, _ voice: AVSpeechSynthesisVoice, rate: Float, with synth: AVSpeechSynthesizer) async -> PCM {
        let u = AVSpeechUtterance(string: text)
        u.voice = voice; u.rate = rate
        // Nothing else may hold the synthesizer, and without it the reply never comes.
        defer { withExtendedLifetime(synth) {} }
        return await withCheckedContinuation { k in
            let reply = Reply(k)
            synth.write(u) { b in
                guard let b = b as? AVAudioPCMBuffer, b.frameLength > 0 else { return reply.finish() }
                reply.add(b)
            }
            // A broken voice must not hold up the rest.
            DispatchQueue.global().asyncAfter(deadline: .now() + 10) { reply.finish() }
        }
    }
    static func resampled(_ s: [Float], from rate: Double) -> PCM {
        guard let a = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1), let b = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true),
            let c = AVAudioConverter(from: a, to: b), let from = AVAudioPCMBuffer(pcmFormat: a, frameCapacity: AVAudioFrameCount(max(1, s.count))),
            let to = AVAudioPCMBuffer(pcmFormat: b, frameCapacity: AVAudioFrameCount(Double(s.count) * 16_000 / rate) + 64)
        else { return [] }
        from.frameLength = AVAudioFrameCount(s.count)
        s.withUnsafeBufferPointer { if let p = $0.baseAddress { from.floatChannelData![0].update(from: p, count: s.count) } }
        var used = false
        c.convert(to: to, error: nil) { _, status in
            status.pointee = used ? .endOfStream : .haveData
            defer { used = true }
            return used ? nil : from
        }
        return Array(UnsafeBufferPointer(start: to.int16ChannelData![0], count: Int(to.frameLength)))
    }
}

/// Trains a wake phrase on the person's recordings, the voices of macOS, and hours of real sound.
/// Everything stays in memory until the person accepts the result.
public struct WakeTrainer: Sendable {
    let phrase: WakePhrase
    /// The phrase, and ordinary sentences, in the person's voice. The sentences keep the model from learning
    /// that this voice, and not the phrase, is what counts.
    var own: [PCM], ordinary: [PCM]
    /// Tests leave out some voices to measure with them.
    var skip: @Sendable (AVSpeechSynthesisVoice) -> Bool = { _ in false }

    public init(_ phrase: WakePhrase, own: [PCM], ordinary: [PCM]) { self.phrase = phrase; self.own = own; self.ordinary = ordinary }

    static let english = [
        "Can you send me the report before lunch", "Turn on the lights in the kitchen", "I will be there in ten minutes", "Actually we should take the next exit",
        "Open the browser and check the weather", "What time does the meeting start", "Let's relax on the sofa tonight", "One two three four five six", "Thanks, that sounds good to me",
        "She asked if the action items were done",
    ]
    static let russian = [
        "Пришли мне отчёт до обеда", "Включи свет на кухне", "Я буду через десять минут", "Открой браузер и проверь погоду", "Во сколько начинается встреча", "Раз два три четыре пять шесть",
        "Спасибо, мне всё нравится", "Давай сегодня отдохнём дома",
    ]
    /// Words that share some sounds with the phrase, so the model has to listen to all of it.
    static func similar(to text: String, count: Int = 14) -> [String] {
        let words = text.split(separator: " ").map(String.init)
        var out = words.count > 1 ? words : [], rng = Dice(11)
        if words.count == 1, text.count >= 6 { out += [String(text.prefix(text.count / 2)), String(text.suffix(text.count / 2))] }
        let sets = text.has(#"\p{Cyrillic}"#) ? ["аеиоуыэюя", "бвгдзклмнпрстфхчш"] : ["aeiou", "bdfgklmnprstvz"]
        let letters = Array(text), open = letters.indices.filter { i in sets.contains { $0.contains(letters[i].lowercased()) } }
        for _ in 0..<(open.isEmpty ? 0 : count) {
            var l = letters
            for i in open.shuffled(using: &rng).prefix(max(2, open.count * 2 / 5)) {
                let set = sets.first { $0.contains(letters[i].lowercased()) }!
                l[i] = set.filter { $0 != Character(letters[i].lowercased()) }.randomElement(using: &rng)!
            }
            out.append(String(l))
        }
        return out
    }

    private struct Line: Sendable { let text: String, voice: AVSpeechSynthesisVoice, rate: Float, positive: Bool, ordinary: Bool, group: Int }
    private struct Clip: Sendable { let pcm: PCM, positive: Bool, ordinary: Bool, group: Int, own: Bool }
    /// Embeddings one after another, and where each training window starts.
    private struct Features: Sendable { var frames: [Float] = [], samples: [(row: Int, hit: Bool, own: Bool)] = [] }

    private func script() -> [Line] {
        let latin = phrase.text.applyingTransform(.toLatin, reverse: false)?.applyingTransform(.stripDiacritics, reverse: false) ?? phrase.text
        let near = Self.similar(to: phrase.text)
        var out: [Line] = []
        for (g, v) in SynthSpeaker.voices.filter({ !skip($0) }).enumerated() {
            let slavic = ["ru", "uk", "bg", "kk"].contains { v.language.hasPrefix($0) }
            // A voice reads a foreign script badly or not at all, so it gets the phrase in Latin letters.
            let lang = phrase.language()
            let home = phrase.cyrillic ? slavic : v.language.hasPrefix("en") || lang != "en" && v.language.hasPrefix(lang)
            func spelled(_ s: String) -> String { phrase.cyrillic && !slavic ? s.applyingTransform(.toLatin, reverse: false)?.applyingTransform(.stripDiacritics, reverse: false) ?? s : s }
            let name = phrase.cyrillic && !slavic ? latin : phrase.text, hey = phrase.cyrillic && slavic ? "Эй, " : "Hey "
            let ways = [name, name + "?", name + "!"] + (phrase.greets ? [] : [hey + name])
            func add(_ t: String, _ r: Float, _ positive: Bool, _ ordinary: Bool = false) { out.append(Line(text: t, voice: v, rate: r, positive: positive, ordinary: ordinary, group: g)) }
            for t in home ? ways : Array(ways.prefix(2)) { for r: Float in home ? [0.42, 0.5, 0.56] : [0.45, 0.53] { add(t, r, true) } }
            for i in 0..<(home ? near.count : min(5, near.count)) { add(spelled(near[(i + g * 5) % near.count]), 0.5, false) }
            let talk = slavic ? Self.russian : Self.english
            for i in 0..<(home ? talk.count : 3) { add(talk[(i + g * 3) % talk.count], 0.5, false, true) }
        }
        return out
    }

    static func trimmed(_ p: PCM) -> PCM? {
        let floor = max(300, (p.map { abs(Int($0)) }.max() ?? 0) / 20)
        guard let a = p.firstIndex(where: { abs(Int($0)) >= floor }), let b = p.lastIndex(where: { abs(Int($0)) >= floor }), b - a >= 1600 else { return nil }
        return Array(p[a...b])
    }
    /// A little faster and higher, or slower and deeper.
    private static func stretched(_ p: PCM, by f: Double) -> PCM {
        (0..<Int(Double(p.count - 1) / f)).map { i in
            let at = Double(i) * f, k = Int(at), t = at - Double(k)
            return Int16(Double(p[k]) * (1 - t) + Double(p[min(k + 1, p.count - 1)]) * t)
        }
    }

    /// Mixes clips with silence, noise and other speech.
    private func mix(_ clips: [Clip], part: Int, of parts: Int) throws -> Features {
        let embedder = try Embedder(), speech = clips.filter(\.ordinary)
        var rng = Dice(7 + UInt64(part) * 1009), out = Features()
        for (n, c) in clips.enumerated() where n % parts == part {
            try Task.checkCancellation()
            let same = speech.filter { $0.group == c.group }
            // 0: followed by silence. Others: followed at once by a command, as in "Axon, open Notes".
            for take in 0..<(c.own ? c.positive ? 40 : 12 : c.positive ? 3 : 1) {
                let word = c.own ? Self.stretched(c.pcm, by: 0.92 + rng.unit() * 0.16) : c.pcm
                let next = take % 3 > 0 && c.positive ? same.randomElement(using: &rng)?.pcm : nil
                let before = c.positive && rng.unit() < 0.25 ? speech.randomElement(using: &rng)?.pcm : nil
                let lead = 1280 * 16 + Int(rng.unit() * 1280), gap = Int(rng.unit() * 3200), end = lead + word.count
                let peak = Double(word.map { abs(Int($0)) }.max() ?? 1), noise = rng.unit() < 0.3 ? 0 : pow(10, rng.unit() * 2.2)
                // Own recordings may be quiet, so their loudness is set, not only turned down.
                let gain = c.own ? (2000 + rng.unit() * 22_000) / peak : 0.15 + rng.unit() * 0.85
                var all = PCM(repeating: 0, count: end + 1280 * 8)
                for i in all.indices {
                    var s: Int16 = 0
                    if i >= lead, i < end {
                        s = word[i - lead]
                    } else if let next, i >= end + gap {
                        s = i - end - gap < next.count ? next[i - end - gap] : 0
                    } else if let before, i < lead - 4800, case let k = before.count - (lead - 4800 - i), k >= 0 {
                        s = before[k]
                    }
                    all[i] = Int16(max(-32768, min(32767, Double(s) * gain + (rng.unit() + rng.unit() + rng.unit() - 1.5) * noise)))
                }
                embedder.reset()
                let first = out.frames.count / 96
                for (w, i) in stride(from: 0, through: all.count - 1280, by: 1280).enumerated() {
                    out.frames += try embedder.push(Array(all[i..<i + 1280]))
                    if w + 1 < WakeWord.window { continue }
                    let after = i + 1280 - end, hit = c.positive && after >= 0 && after < 1280 * 4
                    // Just around the end is ambiguous, so it teaches nothing useful.
                    if c.positive, !hit, after > -1280 * 3, after < 1280 * 6 { continue }
                    out.samples.append((first + w + 1 - WakeWord.window, hit, c.own))
                }
            }
        }
        return out
    }

    public struct Result: Sendable {
        public let falseTriggersPerHour: Double
        let head: WakeHead
    }
    /// Takes about a minute. `progress` goes from 0 to 1.
    public func train(progress: @escaping @Sendable (Double) -> Void) async throws -> Result {
        let real = try RealSound(), script = script(), width = max(2, min(8, ProcessInfo.processInfo.activeProcessorCount - 2))
        let spoken = try await withThrowingTaskGroup(of: [Clip].self) { g in
            // Each voice stays with one worker, because loading it takes longer than speaking.
            for w in 0..<width {
                g.addTask {
                    let synth = AVSpeechSynthesizer()
                    var out: [Clip] = []
                    for (i, l) in script.enumerated() where l.group % width == w {
                        try Task.checkCancellation()
                        if let p = Self.trimmed(await SynthSpeaker.say(l.text, l.voice, rate: l.rate, with: synth)) {
                            out.append(Clip(pcm: p, positive: l.positive, ordinary: l.ordinary, group: l.group, own: false))
                        }
                        if w == 0 { progress(0.35 * Double(i) / Double(script.count)) }
                    }
                    return out
                }
            }
            return try await g.reduce(into: []) { $0 += $1 }
        }
        guard spoken.contains(where: \.positive) else { throw AxonError("The voices of this Mac could not say “\(phrase.text)”. Choose another phrase.") }
        let clips =
            spoken + own.compactMap(Self.trimmed).map { Clip(pcm: $0, positive: true, ordinary: false, group: -1, own: true) }
            + ordinary.compactMap(Self.trimmed).map { Clip(pcm: $0, positive: false, ordinary: true, group: -1, own: true) }
        progress(0.35)
        let made = try await withThrowingTaskGroup(of: (Int, Features).self) { g in
            for p in 0..<width { g.addTask { (p, try mix(clips, part: p, of: width)) } }
            var out: [Int: Features] = [:]
            for try await (p, f) in g { out[p] = f; progress(0.35 + 0.35 * Double(out.count) / Double(width)) }
            return (0..<width).compactMap { out[$0] }
        }
        var frames: [Float] = [], samples: [(row: Int, hit: Bool, own: Bool)] = []
        for f in made { let base = frames.count / 96; frames += f.frames; samples += f.samples.map { (base + $0.row, $0.hit, $0.own) } }
        // The person's voice counts as much as half of the other voices together.
        let mine = samples.filter { $0.own && $0.hit }, others = samples.count { !$0.own && $0.hit }
        if !mine.isEmpty { for _ in 0..<max(0, others / 2 / mine.count - 1) { samples += mine } }
        let head = try fit(frames, samples, real) { progress(0.7 + 0.25 * $0) }
        let wrong = real.falseTriggersPerHour(head)
        progress(1)
        return Result(falseTriggersPerHour: wrong, head: head)
    }
    private func fit(_ frames: [Float], _ samples: [(row: Int, hit: Bool, own: Bool)], _ real: RealSound, _ progress: (Double) -> Void) throws -> WakeHead {
        // Every second window of the real sound: neighbors are nearly identical.
        let quiet = (real.rows / 2 - WakeWord.window) / 2, total = samples.count + quiet, n = WakeHead.inputs
        func gather(_ ids: ArraySlice<Int>) -> ([Float], [Float]) {
            var x = [Float](repeating: 0, count: ids.count * n), y = [Float](repeating: 0, count: ids.count)
            x.withUnsafeMutableBufferPointer { p in
                frames.withUnsafeBufferPointer { f in
                    for (k, id) in ids.enumerated() {
                        let to = p.baseAddress! + k * n
                        if id < samples.count {
                            to.update(from: f.baseAddress! + samples[id].row * 96, count: n)
                            y[k] = samples[id].hit ? 1 : 0
                        } else {
                            real.copy((id - samples.count) * 2, to: to)
                        }
                    }
                }
            }
            return (x, y)
        }
        let probe = gather(Array(stride(from: 0, to: total, by: max(1, total / 20_000)))[...]).0, rows = Float(probe.count / n)
        var mean = [Float](repeating: 0, count: n), spread = mean
        for i in probe.indices { mean[i % n] += probe[i] / rows }
        for i in probe.indices { let d = probe[i] - mean[i % n]; spread[i % n] += d * d / rows }
        var head = WakeHead(mean: mean, scale: spread.map { max(1e-3, $0.squareRoot()) }, seed: 1)
        try head.fit(samples: total, epochs: 8, seed: 2, rows: gather, progress: progress)
        return head
    }
}
