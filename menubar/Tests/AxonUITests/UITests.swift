import AppKit
import AxonDaemonCore
import AxonEngine
import Testing

@testable import AxonUI

@Test func everyMoodHasItsOwnMenuBarIconWithoutColor() throws {
    // The shape alone has to tell the states apart, on a light and on a dark menu bar.
    for light in [true, false] {
        var seen: Set<Data> = []
        for m in Mood.allCases {
            // macOS colors a template itself, so that one is always black.
            let light = light || Icons.menuBar(m).isTemplate
            let c = try #require(CGContext(data: nil, width: 44, height: 36, bitsPerComponent: 8, bytesPerRow: 44, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
            c.setFillColor(gray: light ? 1 : 0, alpha: 1); c.fill(CGRect(x: 0, y: 0, width: 44, height: 36))
            c.translateBy(x: 0, y: 36); c.scaleBy(x: 2, y: -2)
            Icons.draw(m, light: light, in: c)
            let ink = Data(bytes: try #require(c.data), count: 44 * 36).map { abs(Int($0) - (light ? 255 : 0)) > 40 ? UInt8(1) : 0 }
            seen.insert(Data(ink))
        }
        #expect(seen.count == Mood.allCases.count)
    }
}
@Test func listeningDrawsLightsInAndActingSendsThemOut() {
    let threads = Scene.spread.form.glass.body.threads
    func way(_ m: Mood) -> Double {
        let all = Scene.spread.lights(m, threads)
        #expect(!all.isEmpty && all.allSatisfy { (0..<1).contains($0.shift) && $0.period > 1 })
        return all.reduce(0) { $0 + hypot($1.position(0.9).x, $1.position(0.9).y) - hypot($1.position(0.1).x, $1.position(0.1).y) }
    }
    #expect(way(.listening) < 0)
    #expect(way(.acting) > 0)
    #expect(Scene.spread.lights(.stopped, threads).isEmpty)
}
@Test func theWebStaysBelowTheMenuBarAndInsideItsWindow() throws {
    let wide = CGRect(x: -220, y: 50, width: 440, height: 210)
    for s in [Scene.resting, .spread, .holding([Field.rect, wide.offsetBy(dx: 0, dy: 55)]), .holding([wide])] {
        let p = try #require(s.form.picture(1, look: GlassLook()))
        #expect(p.frame.minY >= 0 && p.frame.maxY < Scene.size.height && p.frame.width < Scene.size.width)
    }
}
@Test func everyChangeFlowsWithoutAJump() {
    let pod = CGRect(x: -100, y: 50, width: 200, height: 34), next = CGRect(x: -80, y: 97, width: 300, height: 34)
    let all = [Scene.resting, .spread, .holding([Field.rect]), .holding([pod]), .holding([pod, next])].map(\.form)
    for a in all {
        for b in all where a != b {
            var last = a
            #expect(a.toward(b, 1) == b)
            for i in 1...60 {
                let f = a.toward(b, Double(i) / 60)
                #expect(abs(f.spread - last.spread) < 0.12 && abs(f.cell.width - last.cell.width) < 12)
                // Nothing appears or goes away at full size.
                for k in 0..<max(f.panes.count, last.panes.count) {
                    let p = (k < f.panes.count ? f : last).panes[k]
                    // A pane that goes stays where it is.
                    if k >= b.panes.count { #expect(p.rect == a.panes[k].rect) }
                    if k < f.panes.count, k < last.panes.count { #expect(abs(p.rect.width - last.panes[k].rect.width) < 45) } else { #expect(p.grown < 0.3 || p.alpha < 0.1) }
                }
                last = f
            }
        }
    }
}
@Test func theDrawnGlassFollowsTheGlassSettings() throws {
    // How much of the wallpaper the middle of the cell lets through.
    func alpha(_ l: GlassLook) throws -> Int {
        let i = try #require(Glass(cell: CGSize(width: 78, height: 34), look: l).image(CGRect(x: -50, y: 0, width: 100, height: 50), 1)), d = try #require(i.dataProvider?.data as Data?)
        return Int(d[14 * i.bytesPerRow + 50 * 4 + 3])
    }
    let all = try [GlassLook(), GlassLook(tint: 0.5), GlassLook(tint: 1), GlassLook(solid: true)].map(alpha)
    #expect(all == all.sorted() && Set(all).count == 4 && all[3] > 235)
    #expect(GlassLook.tint(nil) == 0 && GlassLook.tint("x") == 0 && GlassLook.tint(7) == 1)
}
@Test func branchesGrowOutOfTheirTendril() {
    let all = Scene.spread.form.glass.body.threads
    for g in stride(from: 0.05, through: 1, by: 0.05) {
        let now = all.compactMap { $0.grown(g) }
        // Every branch that is there starts on glass that is there.
        for t in now where !t.main { #expect(now.contains { o in o.points[0] != t.points[0] && o.points.contains { hypot($0.x - t.points[0].x, $0.y - t.points[0].y) < 3.1 } }) }
    }
}
@MainActor @Test func theFieldCanTakeTheKeyboardBeforeItsGlassIsThere() {
    let f = Field(stage: Stage())
    #expect(f.canBecomeKey && f.input.window === f)
    #expect(f.makeFirstResponder(f.input) && f.input.currentEditor() != nil)
}
@MainActor @Test func theWindowOfThePodsKeepsItsSizeWhileItIsEmpty() {
    let stage = Stage(), w = Panels.panel(clickThrough: true), size = CGRect(origin: .zero, size: Scene.size)
    w.contentView = Panels.podsView(stage)
    w.setFrame(size, display: true)
    for _ in 0..<5 { w.layoutIfNeeded(); RunLoop.main.run(until: .now + 0.02) }
    #expect(w.frame.size == size.size)
    let pod = Pod(kind: .step, text: "MMMMMMMM", rect: CGRect(x: -100, y: 50, width: 200, height: 34))
    stage.pods = [0: pod]; stage.panes = [.init(rect: pod.rect, grown: 1)]
    for _ in 0..<20 { w.layoutIfNeeded(); RunLoop.main.run(until: .now + 0.02) }
    #expect(w.frame.size == size.size)
    // The text is really drawn, in the middle of its pane.
    let v = w.contentView!, r = v.bitmapImageRepForCachingDisplay(in: v.bounds)!
    v.cacheDisplay(in: v.bounds, to: r)
    let k = Double(r.pixelsWide) / Scene.size.width
    var inked = 0
    for x in stride(from: Int(400 * k), to: Int(480 * k), by: 1) { for y in stride(from: Int(55 * k), to: Int(80 * k), by: 1) where (r.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.9 { inked += 1 } }
    #expect(inked > 60)
    // The question keeps its size and shows its words and buttons too.
    let ask = Panels.panel(clickThrough: false), room = CGRect(x: 0, y: 0, width: 360, height: 180)
    ask.contentView = Panels.hosting(StagePane(stage: Stage(), place: 0, origin: .zero) { Ask(question: .init(id: "1", text: "Open Notes")) { _ in } })
    ask.setFrame(room, display: true)
    for _ in 0..<5 { ask.layoutIfNeeded(); RunLoop.main.run(until: .now + 0.02) }
    #expect(ask.frame.size == room.size)
}
@Test func textIsReadableOnAnyWallpaper() {
    func light(_ v: Double) -> Double { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
    for dark in [true, false] {
        let paper = dark ? 1.0 : 0.0, under = paper * (1 - Ink.shade) + (dark ? 0 : Ink.shade) // the worst wallpaper, with no help from the glass
        for ink in [Ink(dark: dark).nsColor(1), Ink(dark: dark).nsColor(0.88)] {
            let text = ink.whiteComponent * ink.alphaComponent + under * (1 - ink.alphaComponent), a = light(text), b = light(under)
            #expect((max(a, b) + 0.05) / (min(a, b) + 0.05) >= 4.5)
        }
    }
}
@MainActor @Test func longTextBreaksIntoEvenLines() throws {
    let text = Engine.missingPermission, w = Pod.balanced(text, .failure, 380)
    #expect(w <= 380 && Pod.height(text, .failure, w) == Pod.height(text, .failure, 380))
    #expect(Pod.balanced("The design review is at 9:30 and lunch with Sam at 13:00.", .answer, 340) < 300)
    #expect(!Accessibility.permission.contains("\u{a0}") && text.contains(Accessibility.permission.replacingOccurrences(of: " ", with: "\u{a0}")))
}
@Test func podsShowTheStepThenTheAnswer() {
    var s = Snapshot(status: .acting, mode: .hostCurrent, last: "", muted: false, step: "2/5 · Pressing 7 in Calculator", gist: "Now the seven")
    #expect(Pod.plan(s, mood: .acting, top: Scene.top).map(\.kind) == [.step, .gist])
    s.step = "84"; s.gist = ""; s.request = "“12 times 7”"; s.done = true
    let short = Pod.plan(s, mood: .idle, top: Scene.top)
    #expect(short.map(\.kind) == [.request, .answer] && short.allSatisfy { !$0.long })
    #expect(!short[0].rect.intersects(short[1].rect))
    s.step = String(repeating: "A long answer. ", count: 60)
    #expect(Pod.plan(s, mood: .idle, top: Scene.top)[1].long)
    s.failed = true
    #expect(Pod.plan(s, mood: .error, top: Scene.top)[1].kind == .failure)
}
@Test func theWebDoesNotMoveWithEveryWordOfTheReasoning() {
    let a = Snapshot(status: .thinking, mode: .hostCurrent, last: "", muted: false, step: "Thinking…", gist: "I need")
    let b = Snapshot(status: .thinking, mode: .hostCurrent, last: "", muted: false, step: "Thinking…", gist: "I need Calculator for this sum")
    #expect(Pod.plan(a, mood: .thinking, top: Scene.top).map(\.rect) == Pod.plan(b, mood: .thinking, top: Scene.top).map(\.rect))
}
@Test func theWebNeverCoversTheTextOfAPane() throws {
    for look in [GlassLook(), GlassLook(solid: true), GlassLook(solid: true, contrast: true, dark: true), GlassLook(tint: 1)] {
        let i = try #require(Glass(panes: [(CGRect(x: 0, y: 0, width: 200, height: 42), 21)], look: look).image(CGRect(x: 0, y: 0, width: 200, height: 42), 1))
        let d = try #require(i.dataProvider?.data as Data?)
        #expect(d[(21 * 200 + 100) * 4 + 3] < 40, "\(look)")
    }
}
@Test func noticesAnAppThatOpensOnTheSameShortcut() {
    let old = Rival.Window(id: 1, app: 10, size: CGSize(width: 800, height: 600)), panel = Rival.Window(id: 2, app: 20, size: CGSize(width: 600, height: 60))
    let own = Rival.Window(id: 3, app: 1, size: CGSize(width: 330, height: 98)), tooltip = Rival.Window(id: 4, app: 10, size: CGSize(width: 90, height: 20))
    #expect(Rival.newcomer([old], [old, own, tooltip], own: 1) == nil)
    #expect(Rival.newcomer([old], [old, own, panel], own: 1) == 20)
    var r = Rival()
    #expect(r.saw("Notes") == nil && r.saw(nil) == nil && r.saw("Notes") == nil) // chance
    #expect(r.saw("Notes") == "Notes")
    var none = Rival()
    #expect(none.saw(nil) == nil && none.saw(nil) == nil)
}
@Test func shortcutsAreReadByKeyPlace() {
    #expect(Shortcut("opt+cmd+a")?.text == "⌥⌘A" && Shortcut("Option + Space")?.text == "⌥Space")
    #expect(Shortcut("a") == nil && Shortcut("shift+a") == nil && Shortcut("off") == nil && Shortcut("cmd+a+b") == nil)
    #expect(Shortcut.choices.dropLast().allSatisfy { Shortcut($0) != nil })
}
@MainActor @Test func theAppIconIsAFullIconFile() throws {
    let f = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).icns")
    defer { try? FileManager.default.removeItem(at: f) }
    #expect(Preview.icon(to: f, sizes: [16, 32, 128]))
    #expect(try #require(NSImage(contentsOf: f)).representations.count == 3)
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
