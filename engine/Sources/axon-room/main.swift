import AxonEngine
import Foundation

// axon-room VIDEO.wav PERSON.wav OUT.raw [SOUND]
// Plays both files at once and writes what Axon's microphone delivers, 16 kHz Int16, until PERSON.wav ends.
let a = CommandLine.arguments
guard a.count >= 4 else { print("usage: axon-room VIDEO.wav PERSON.wav OUT.raw [SOUND]"); exit(2) }
func play(_ f: String) throws -> Process {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/afplay"); p.arguments = [f]
    try p.run()
    return p
}
do {
    let video = try play(a[1]), person = try play(a[2])
    defer { video.terminate(); person.terminate() }
    var ids: [UInt32] = []
    for _ in 0..<100 where ids.count < 2 { ids = [video, person].compactMap { RoomAudio.process($0.processIdentifier) }; try await Task.sleep(for: .milliseconds(20)) }
    guard ids.count == 2 else { throw AxonError("The players made no sound.") }
    var out = Data()
    // With a fourth argument it also says how often that sound was heard, and how often it was the Mac's own.
    let watch = a.count > 4 ? SoundWatch() : nil
    if let watch { watch.onHeard = { print("heard \($0)") }; watch.onOwn = { print("ignored \($0)") }; watch.listen(for: [a[4]]) }
    for try await c in Microphone(access: { $0(true) }, source: { .processes(ids, person: ids[1]) }, sounds: watch).chunks() {
        c.withUnsafeBytes { out.append(contentsOf: $0) }
        if !person.isRunning { break }
    }
    try out.write(to: URL(fileURLWithPath: a[3]))
    print("\(out.count / 32000) seconds")
} catch { print("failed: \(error.localizedDescription)"); exit(1) }
