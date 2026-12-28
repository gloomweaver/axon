import AxonEngine
import Foundation

// axon-room VIDEO.wav PERSON.wav PLAIN.raw CLEAN.raw
// Plays both files at once. PLAIN is what a microphone would hear and CLEAN is that without the video, both 16 kHz Int16.
let a = CommandLine.arguments
guard a.count == 5 else { print("usage: axon-room VIDEO.wav PERSON.wav PLAIN.raw CLEAN.raw"); exit(2) }
func play(_ f: String) throws -> Process {
    let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/afplay"); p.arguments = [f]
    try p.run()
    return p
}
do {
    let video = try play(a[1]), person = try play(a[2])
    defer { video.terminate(); person.terminate() }
    var ids: [UInt32] = []
    for _ in 0..<100 where ids.count < 2 { ids = [video, person].compactMap { RoomAudio.process($0.processIdentifier) }; usleep(20_000) }
    guard ids.count == 2 else { throw AxonError("The players made no sound.") }
    final class Buffers: @unchecked Sendable { var plain = Data(), clean = Data() }
    let room = RoomAudio(), feed = EchoFeed(), lock = NSLock(), out = Buffers()
    try room.start(.processes(ids, person: ids[1])) { mic, speaker in
        lock.withLock {
            mic.map { Int16(max(-32768, min(32767, $0))) }.withUnsafeBytes { out.plain.append(contentsOf: $0) }
            feed.push(mic, speaker).withUnsafeBytes { out.clean.append(contentsOf: $0) }
        }
    }
    person.waitUntilExit()
    room.stop()
    try lock.withLock {
        try out.plain.write(to: URL(fileURLWithPath: a[3])); try out.clean.write(to: URL(fileURLWithPath: a[4])); print("\(out.plain.count / 32000) seconds")
    }
} catch { print("failed: \(error.localizedDescription)"); exit(1) }
