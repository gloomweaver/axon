import AxonEngine
import Foundation
import Testing

@testable import AxonUI

@Test func everyMoodIsDistinctWithoutMotion() {
    // People who turn motion off must still be able to tell the states apart.
    let looks = Mood.allCases.map { m -> String in
        let p = Pose.at(m, 0, still: true); return "\(p.levels)|\(p.nucleus)|\(p.palette)"
    }
    #expect(Set(looks).count == Mood.allCases.count)
}
@MainActor @Test func theMenuMentionsModelsOnlyWhenSomethingIsMissing() {
    #expect(ModelsLine.text(ModelStore([], missing: true)) == nil)
    #expect(ModelsLine.text(ModelStore(ModelSpec.list, missing: true))?.hasPrefix("Download the models (") == true)
}
@Test func brightnessStaysInRange() {
    for m in Mood.allCases {
        for i in 0..<300 {
            let p = Pose.at(m, Double(i) * 0.037)
            for v in p.levels + [p.nucleus, p.glow, p.spark, p.signal, p.ring, p.burst] { #expect(v >= 0 && v <= 1.0001) }
        }
    }
}
@Test func vncSignInMatchesAKnownAnswer() {
    // DES with key "password" bit-reversed, checked against openssl des-ecb.
    let r = VNCClient.respond(to: Data(0..<16), password: "password-longer-than-8")
    #expect(r == VNCClient.respond(to: Data(0..<16), password: "password"))
    #expect(r.map { String(format: "%02x", $0) }.joined() == "b866924125c8eebb9debc1db61c538e2")
}
@Test func peekOnlyConnectsLocally() {
    #expect(VNCClient(url: "vnc://:pw@127.0.0.1:5900") != nil)
    #expect(VNCClient(url: "vnc://:pw@example.com:5900") == nil)
}

@MainActor @Test func linuxKeysHaveX11Names() {
    #expect(LinuxSurface.name(0, "a") == "a" && LinuxSurface.name(0, "A") == "A" && LinuxSurface.name(18, "!") == "exclam")
    #expect(LinuxSurface.name(36, "\r") == "Return" && LinuxSurface.name(0, "ф") == "U0444" && LinuxSurface.name(0, "é") == "U00E9")
    #expect(LinuxSurface.name(200, "\u{F739}") == nil)
    #expect(LinuxSurface.modifiers([.command, .shift]) == ["shift", "control"]) // Command-Shift-Z works as Control-Shift-Z
}
@MainActor @Test func linuxFramesSurviveTheTripThroughMacCoordinates() {
    let f = CGRect(x: 100, y: 60, width: 720, height: 998)
    #expect(LinuxWindows.toLinux(LinuxWindows.toMac(f)) == f)
}
