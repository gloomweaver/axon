import AxonEngine
import Foundation

// axon-room VIDEO.wav PERSON.wav OUT.raw [SOUND]
// axon-room VIDEO.wav PERSON.wav mute
// axon-room speak OUT.raw
// Plays both files at once and writes what Axon's microphone delivers, 16 kHz Int16, until PERSON.wav ends.
// With mute it closes the microphone and opens it again instead, and tells each time whether macOS and Axon hear anything.
// With speak it lets Axon speak through macOS, pauses it, cuts it off, and writes what the speakers got.
let a = CommandLine.arguments
if a.count == 3, a[1] == "speak" {
    do { try await speak(URL(fileURLWithPath: a[2])); exit(0) } catch { print("failed: \(error.localizedDescription)"); exit(1) }
}
guard a.count >= 4 else { print("usage: axon-room VIDEO.wav PERSON.wav OUT.raw [SOUND]"); exit(2) }
func play(_ f: String) throws -> Process {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/afplay"); p.arguments = [f]
    try p.run()
    return p
}
actor Count { var n = 0; func add() { n += 1 } }
@MainActor func speak(_ out: URL) async throws {
    let silence = FileManager.default.temporaryDirectory.appendingPathComponent("axon-silence.wav")
    try Wav.encode(PCM(repeating: 0, count: 60 * 16_000)).write(to: silence)
    let quiet = try play(silence.path)
    defer { quiet.terminate() }
    var id: UInt32?
    for _ in 0..<100 where id == nil { id = RoomAudio.process(quiet.processIdentifier); try await Task.sleep(for: .milliseconds(20)) }
    guard let id else { throw AxonError("The player made no sound.") }
    let heard = Heard(), room = RoomAudio(), voice = Engine().voice
    try room.start(.processes([id], person: id)) { _, speaker in heard.add(speaker) }
    func note(_ what: String) { print(String(format: "%@ %.2f", what, heard.seconds)) }
    try await Task.sleep(for: .seconds(1))
    note("say")
    voice.say("The report is ready. Отчёт готов, можно читать.")
    while voice.active { try await Task.sleep(for: .milliseconds(10)) }
    note("finished")
    try await voice.quiet()
    note("quiet")
    try await Task.sleep(for: .seconds(1))
    voice.say("One, two, three, four, five, six, seven, eight, nine, ten, eleven, twelve, thirteen, fourteen, fifteen.")
    try await Task.sleep(for: .seconds(2))
    voice.pause(); note("pause")
    try await Task.sleep(for: .seconds(2))
    voice.resume(); note("resume")
    try await Task.sleep(for: .seconds(1.5))
    voice.stop(); note("stop")
    try await Task.sleep(for: .seconds(2))
    room.stop()
    try heard.data.write(to: out)
}
final class Heard: @unchecked Sendable {
    private let lock = NSLock()
    private var all = Data()
    func add(_ s: [Float]) { lock.withLock { s.map { Int16(max(-32768, min(32767, $0))) }.withUnsafeBytes { all.append(contentsOf: $0) } } }
    var data: Data { lock.withLock { all } }
    var seconds: Double { Double(data.count) / 32_000 }
}
do {
    let video = try play(a[1]), person = try play(a[2])
    defer { video.terminate(); person.terminate() }
    var ids: [UInt32] = []
    for _ in 0..<100 where ids.count < 2 { ids = [video, person].compactMap { RoomAudio.process($0.processIdentifier) }; try await Task.sleep(for: .milliseconds(20)) }
    guard ids.count == 2 else { throw AxonError("The players made no sound.") }
    // With a fourth argument it also says how often that sound was heard, and how often it was the Mac's own.
    let watch = a.count > 4 ? SoundWatch() : nil
    if let watch { watch.onHeard = { print("heard \($0)") }; watch.onOwn = { print("ignored \($0)") }; watch.listen(for: [a[4]]) }
    let mic = Microphone(access: { $0(true) }, source: { .processes(ids, person: ids[1]) }, sounds: watch)
    if a[3] == "mute" {
        let count = Count(), reader = Task { for try await _ in mic.chunks() { await count.add() } }
        func state() async throws -> String {
            try await Task.sleep(for: .seconds(2))
            let n = await count.n
            try await Task.sleep(for: .seconds(1))
            return "\(RoomAudio.recording ? "open" : "closed") \(await count.n > n ? "hears" : "deaf")"
        }
        let on = try await state()
        mic.pause(true); let off = try await state()
        mic.pause(false); let again = try await state()
        reader.cancel()
        print("mute: \(on), \(off), \(again)")
        exit(0)
    }
    var out = Data()
    for try await c in mic.chunks() {
        c.withUnsafeBytes { out.append(contentsOf: $0) }
        if !person.isRunning { break }
    }
    try out.write(to: URL(fileURLWithPath: a[3]))
    print("\(out.count / 32000) seconds")
} catch { print("failed: \(error.localizedDescription)"); exit(1) }
