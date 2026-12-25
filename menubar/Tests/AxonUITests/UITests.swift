import AppKit
import Testing

@testable import AxonUI

@Test func everyMoodIsDistinctWithoutMotion() {
    // People who turn motion off must still be able to tell the states apart.
    let looks = Mood.allCases.map { m -> String in
        let p = Pose.at(m, 0, still: true); return "\(p.levels)|\(p.nucleus)|\(p.palette)"
    }
    #expect(Set(looks).count == Mood.allCases.count)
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

@MainActor @Test func clicksLandInTheShownPartOfTheSandbox() {
    let c = VNCClient(url: "vnc://:pw@127.0.0.1:5900")!, v = PeekView(client: c)
    c.size = CGSize(width: 2880, height: 1800)
    v.setFrameSize(NSSize(width: 720, height: 450))
    #expect(v.place(NSPoint(x: 0, y: 450)) == .zero && v.place(NSPoint(x: 720, y: 0)) == CGPoint(x: 2880, y: 1800))
    v.part = CGRect(x: 0.25, y: 0.5, width: 0.25, height: 0.25)
    #expect(v.place(NSPoint(x: 0, y: 450)) == CGPoint(x: 720, y: 900) && v.place(NSPoint(x: 360, y: 225)) == CGPoint(x: 1080, y: 1125))
    // A view with another shape has bars at the sides, which count as outside.
    v.setFrameSize(NSSize(width: 920, height: 450))
    #expect(v.place(NSPoint(x: 100, y: 450)) == CGPoint(x: 720, y: 900))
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
