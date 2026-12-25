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
/// Linux asks for the move or resize after the button is up again.
@MainActor @Test func aLateAnswerStillMovesAndResizesTheWindow() {
    let owner = LinuxWindows(), w = LinuxWindow(id: 1, owner: owner, popup: true, framed: false), start = NSRect(x: 200, y: 200, width: 300, height: 200)
    func mouse(_ t: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat, ago: Double = 0) -> NSEvent {
        NSEvent.mouseEvent(
            with: t, location: NSPoint(x: x, y: y), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime - ago, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
    }
    func drag(_ direction: Int, ago: Double = 0) -> NSRect {
        w.setFrame(start, display: false)
        w.surface.mouseDown(with: mouse(.leftMouseDown, 290, 10, ago: ago)); w.surface.mouseUp(with: mouse(.leftMouseUp, 250, 30, ago: ago))
        w.surface.drag(direction)
        return w.frame
    }
    #expect(drag(8) == NSRect(x: 160, y: 220, width: 300, height: 200))
    #expect(drag(4) == NSRect(x: 200, y: 220, width: 260, height: 180)) // the bottom right corner
    #expect(drag(8, ago: 5) == start) // too late to be this drag
}
