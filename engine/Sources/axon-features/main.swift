// Speaks training phrases with the built-in macOS voices and writes openWakeWord features for wakeword/train.py.
// usage: axon-features DIR
import AxonEngine
import Foundation

guard CommandLine.arguments.count == 2 else { print("usage: axon-features DIR"); exit(2) }
let dir = URL(fileURLWithPath: CommandLine.arguments[1]), wavs = dir.appendingPathComponent("wav")
let yes = ["Axon", "Axon?", "Hey Axon", "Axon!"]
let near = [
    "Action", "Saxon", "Jackson", "Exxon", "Accent", "Axis", "Access", "Axe on", "Asking", "Actin", "Oxen", "Taxing", "Relaxin", "Klaxon", "Aspen", "Alexa", "Ask Ann", "Apps on", "Backs on",
    "Clacks on",
]
let talk = [
    "Can you send me the report before lunch", "Turn on the lights in the kitchen", "I will be there in ten minutes", "The access code is on the desk", "Actually we should take the next exit",
    "Open the browser and check the weather", "She asked if the action items were done", "What time does the meeting start", "He backs on to the driveway slowly", "Let's relax on the sofa tonight",
    "One two three four five six", "Thanks, that sounds good to me",
]

struct Clip: Sendable { let text: String, voice: String, rate: Int, positive: Bool, group: Int, file: URL }
struct Random: RandomNumberGenerator { var s: UInt64; mutating func next() -> UInt64 { s = s &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407; return s ^ (s >> 32) } }

func trimmed(_ c: Clip) -> PCM? {
    guard let d = try? Data(contentsOf: c.file), let p = try? Wav.decode(d), let a = p.firstIndex(where: { abs(Int($0)) >= 300 }), let b = p.lastIndex(where: { abs(Int($0)) >= 300 }) else {
        return nil
    }
    return b - a < 1600 ? nil : Array(p[a...b]) // too short: the voice could not say it
}

/// Mixes one part of the clips with silence, noise and other speech, and returns windows, labels and voices.
func features(_ clips: [Clip], part: Int, of parts: Int) throws -> (x: [Float], y: [Int32], g: [Int32]) {
    let embedder = try Embedder(), speech = clips.filter { !$0.positive && talk.contains($0.text) }
    var rng = Random(s: 7 + UInt64(part) * 1009), x: [Float] = [], y: [Int32] = [], g: [Int32] = []
    func rnd() -> Double { Double.random(in: 0..<1, using: &rng) }
    for (i, c) in clips.enumerated() where i % parts == part {
        guard let word = trimmed(c) else { continue }
        let own = speech.filter { $0.group == c.group }
        // 0: followed by silence. 1 and 2: followed at once by a command, as in "Axon, open Notes".
        for take in 0..<(c.positive ? 3 : 1) {
            let next = take > 0 ? own.randomElement(using: &rng).flatMap(trimmed) : nil
            let before = c.positive && rnd() < 0.25 ? speech.randomElement(using: &rng).flatMap(trimmed) : nil
            let lead = 1280 * 16 + Int(rnd() * 1280), gap = Int(rnd() * 3200), end = lead + word.count
            let gain = 0.15 + rnd() * 0.85, noise = rnd() < 0.3 ? 0 : pow(10, rnd() * 2.2)
            let all: PCM = (0..<(end + 1280 * 8)).map { i in
                var s: Int16 = 0
                if i >= lead, i < end {
                    s = word[i - lead]
                } else if let next, i >= end + gap {
                    s = i - end - gap < next.count ? next[i - end - gap] : 0
                } else if let before, i < lead - 4800, case let k = before.count - (lead - 4800 - i), k >= 0 {
                    s = before[k]
                }
                return Int16(max(-32768, min(32767, Double(s) * gain + (rnd() + rnd() + rnd() - 1.5) * noise)))
            }
            embedder.reset()
            var w: [[Float]] = []
            for i in stride(from: 0, through: all.count - 1280, by: 1280) {
                w.append(try embedder.push(Array(all[i..<i + 1280])))
                if w.count < WakeWord.window { continue }
                let after = i + 1280 - end // samples since the word ended
                let hit = c.positive && after >= 0 && after < 1280 * 4
                // Just around the end is ambiguous, so it teaches nothing useful.
                if c.positive, !hit, after > -1280 * 3, after < 1280 * 6 { continue }
                x += w.suffix(WakeWord.window).flatMap { $0 }
                y.append(hit ? 1 : 0); g.append(Int32(c.group))
            }
        }
    }
    return (x, y, g)
}

try FileManager.default.createDirectory(at: wavs, withIntermediateDirectories: true)
let novelty = ["Bad News", "Bahh", "Bells", "Boing", "Bubbles", "Cellos", "Good News", "Jester", "Organ", "Superstar", "Trinoids", "Whisper", "Wobble", "Zarvox"]
var clips: [Clip] = [], group = 0
for line in try await Programs.run("say", ["-v", "?"]).stdout.split(separator: "\n") {
    guard let m = try? #/^(.+?)\s+([a-z]{2,3}_\w+)\s+#/#.firstMatch(in: line), !novelty.contains(where: { m.1.hasPrefix($0) }) else { continue }
    let voice = String(m.1), g = group, english = m.2.hasPrefix("en")
    func add(_ text: String, _ positive: Bool, _ rate: Int) {
        let name = "\(voice)|\(m.2)|\(rate)|\(text)".utf8.map { String(format: "%02x", $0) }.joined()
        clips.append(Clip(text: text, voice: voice, rate: rate, positive: positive, group: g, file: wavs.appendingPathComponent(String(name.suffix(200)) + ".wav")))
    }
    for t in english ? yes : Array(yes.prefix(2)) { for r in english ? [140, 180, 230] : [170] { add(t, true, r) } }
    for i in 0..<(english ? near.count : 5) { add(near[(i + g * 5) % near.count], false, 180) }
    for i in 0..<(english ? talk.count : 2) { add(talk[(i + g * 2) % talk.count], false, 185) }
    group += 1
}
print("\(group) voices, \(clips.count) clips")
let all = clips, parts = 6
// Existing clips are reused, so changing the mixing does not cost another synthesis run.
try await withThrowingTaskGroup(of: Void.self) { t in
    for w in 0..<8 {
        t.addTask {
            for (i, c) in all.enumerated() where i % 8 == w && !FileManager.default.fileExists(atPath: c.file.path) {
                _ = try await Programs.run("say", ["-v", c.voice, "-r", "\(c.rate)", "-o", c.file.path, "--data-format=LEI16@16000", c.text])
            }
        }
    }
    try await t.waitForAll()
}
let made = try await withThrowingTaskGroup(of: (Int, ([Float], [Int32], [Int32])).self) { t in
    for p in 0..<parts {
        t.addTask {
            let r = try features(all, part: p, of: parts); return (p, (r.x, r.y, r.g))
        }
    }
    return try await t.reduce(into: [Int: ([Float], [Int32], [Int32])]()) { $0[$1.0] = $1.1 }
}
func write<T>(_ name: String, _ v: [T]) throws { try v.withUnsafeBytes { try Data($0).write(to: dir.appendingPathComponent(name)) } }
let order = (0..<parts).compactMap { made[$0] }
try write("x.f32", order.flatMap(\.0)); try write("y.i32", order.flatMap(\.1)); try write("g.i32", order.flatMap(\.2))
