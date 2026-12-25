import Foundation
import Testing

@testable import AxonEngine

private let g = Guest("axon-sounds")

/// Sound triggers on Axon's own microphone class with real macOS sound. One player in the guest is the Mac's sound, the
/// other is the person. Nothing is heard or recorded on this Mac.
@Suite(.serialized, .enabled(if: guestTests), .timeLimit(.minutes(8)))
struct SoundTests {
    @Test func aSoundInAVideoIsNotThePerson() async throws {
        try await g.boot()
        let agent = try await g.sh("ps -axo comm= | grep -m1 'tart-guest-agent$'").trimmed
        let path = try await g.sh("readlink -f '\(agent)'").trimmed
        try await g.sh("bash", VMInit.grant(path, byPath: true, services: ["AudioCapture", "Microphone"]))
        try await g.sh("pkill -x tccd; sudo pkill -x tccd; sleep 1; true")
        try await g.sh("cat > /tmp/axon-room; chmod +x /tmp/axon-room", Data(contentsOf: root.appendingPathComponent("engine/.build/release/axon-room")))
        // Speech stands in for a snap, because the system voices can make it.
        try await g.sh("cd /tmp && say -o said.aiff --data-format=BEI16@16000 '[[slnc 6000]] Good morning, this is the weather for the next days. [[slnc 4000]]'")
        // The other player gives one tone. Before the Mac made any sound, Axon cannot know whether it may hear the Mac.
        let tone = (0..<14 * 16_000).map { $0 < 16_000 ? Int16(3000 * sin(Double($0) * 0.17)) : 0 }
        try await g.sh("cat > /tmp/tone.wav", Wav.encode(tone))
        let video = try await g.sh("cd /tmp && ./axon-room said.aiff tone.wav out.raw speech"), person = try await g.sh("cd /tmp && ./axon-room tone.wav said.aiff out.raw speech")
        print("SOUNDS in the video:\n\(video)SOUNDS from the person:\n\(person)")
        #expect(!video.contains("heard speech"))
        #expect(person.components(separatedBy: "heard speech").count == 2 && !person.contains("ignored"))
        try await g.close()
    }
}
