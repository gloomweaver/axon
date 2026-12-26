import AxonEngine
import Foundation

// axon-room VIDEO.wav PERSON.wav OUT.raw
// axon-room VIDEO.wav PERSON.wav mute
// Plays both files at once and writes what Axon's microphone delivers, 16 kHz Int16, until PERSON.wav ends.
// With mute it closes the microphone and opens it again instead, and tells each time whether macOS and Axon hear anything.
let a = CommandLine.arguments
guard a.count == 4 else { print("usage: axon-room VIDEO.wav PERSON.wav OUT.raw"); exit(2) }
func play(_ f: String) throws -> Process {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/afplay"); p.arguments = [f]
    try p.run()
    return p
}
actor Count { var n = 0; func add() { n += 1 } }
do {
    let video = try play(a[1]), person = try play(a[2])
    defer { video.terminate(); person.terminate() }
    var ids: [UInt32] = []
    for _ in 0..<100 where ids.count < 2 { ids = [video, person].compactMap { RoomAudio.process($0.processIdentifier) }; try await Task.sleep(for: .milliseconds(20)) }
    guard ids.count == 2 else { throw AxonError("The players made no sound.") }
    let mic = Microphone(access: { $0(true) }, source: { .processes(ids, person: ids[1]) })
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
