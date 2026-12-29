import AppKit
import AxonDaemonCore
import AxonEngine
import Foundation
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
@MainActor @Test func theMenuMentionsModelsOnlyWhenSomethingIsMissing() {
    #expect(ModelsLine.text(ModelStore([], missing: true)) == nil)
    #expect(ModelsLine.text(ModelStore(ModelSpec.list, missing: true))?.hasPrefix("Download the models (") == true)
}
/// The two ways to draw the glass have to look the same, in every state and halfway between.
@Test(.enabled(if: GlassGPU.shared != nil)) func theGPUDrawsTheSameGlass() async throws {
    let gpu = try #require(GlassGPU.shared), field = Scene.holding([CGRect(x: -110, y: 50, width: 220, height: 42), CGRect(x: -150, y: 105, width: 300, height: 60)])
    for look in [GlassLook(), GlassLook(tint: 0.6, dark: false), GlassLook(solid: true, contrast: true)] {
        for (a, b) in [(Scene.resting, field), (field, .spread)] {
            for x in [0, 0.2, 0.5, 1] {
                let form = a.form.toward(b.form, x), (layers, box, _) = form.layers(look: look)
                let new = try #require(await gpu.draw(layers, box, 1, last: x == 1)), old = try #require(form.picture(1, look: look)?.image), w = old.width, h = old.height
                var want = [UInt8](repeating: 0, count: w * h * 4)
                let c = try #require(CGContext(data: &want, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: Paint.space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                c.draw(old, in: CGRect(x: 0, y: 0, width: w, height: h))
                new.surface.lock(options: .readOnly, seed: nil)
                defer { new.surface.unlock(options: .readOnly, seed: nil) }
                let p = new.surface.baseAddress.assumingMemoryBound(to: UInt8.self), row = new.surface.bytesPerRow
                var sum = 0, off = 0
                for y in 0..<h { for i in 0..<w { for (k, m) in [2, 1, 0, 3].enumerated() { let d = abs(Int(p[y * row + i * 4 + m]) - Int(want[(y * w + i) * 4 + k])); sum += d; off += d > 8 ? 1 : 0 } } }
                #expect(Double(sum) / Double(w * h * 4) < 0.1 && Double(off) / Double(w * h * 4) < 0.0005, "\(sum) and \(off) of \(w * h * 4)")
            }
        }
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
/// An empty text field.
private let fieldRect = CGRect(x: -80, y: Scene.top, width: 160, height: 42)
@Test func theWebStaysBelowTheMenuBarAndInsideItsWindow() throws {
    let wide = CGRect(x: -220, y: 50, width: 440, height: 210)
    for s in [Scene.resting, .spread, .holding([fieldRect, wide.offsetBy(dx: 0, dy: 55)]), .holding([wide])] {
        let p = try #require(s.form.picture(1, look: GlassLook()))
        #expect(p.frame.minY >= 0 && p.frame.maxY < Scene.size.height && p.frame.width < Scene.size.width)
    }
}
@Test func everyChangeFlowsWithoutAJump() {
    let pod = CGRect(x: -100, y: 50, width: 200, height: 34), next = CGRect(x: -80, y: 97, width: 300, height: 34)
    let all = [Scene.resting, .spread, .holding([fieldRect]), .holding([pod]), .holding([pod, next])].map(\.form)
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
    #expect(f.makeFirstResponder(f.input) && f.firstResponder === f.input)
}
@MainActor @Test func theFieldGrowsInWidthThenInHeightAndThenScrolls() {
    let f = Field(stage: Stage())
    f.prepare(busy: false)
    let empty = f.rect
    var last = empty, wrapped = false
    func add(_ s: String) { f.input.insertText(s, replacementRange: f.input.selectedRange()) }
    for _ in 0..<60 {
        add("word ")
        let r = f.rect
        #expect(r.width >= last.width && r.height >= last.height && r.minY == empty.minY && abs(r.midX) < 0.01)
        // It never gets higher before it has its full width.
        if r.height > last.height { wrapped = true; #expect(abs(r.width - Typed.widest) < 0.01) }
        last = r
    }
    #expect(wrapped && empty.width < 200 && empty.height == 42 && last.maxY <= Field.room.height)
    // More text than fits: the size stays, and the end of the text is in view.
    let clip = f.input.enclosingScrollView!.contentView
    #expect(f.input.frame.height > clip.bounds.height && abs(clip.bounds.maxY - f.input.frame.height) < 1)
    // Deleting takes it back to where it was, with the first line in view.
    while f.input.string.count > 20 { f.input.deleteBackward(nil) }
    #expect(f.rect.height == 42 && f.rect.width < Typed.widest && clip.bounds.minY == 0)
    f.input.selectAll(nil); f.input.deleteBackward(nil)
    #expect(f.rect == empty)
    // Short lines need no width.
    add("one\ntwo\n")
    #expect(f.rect.width == empty.width && f.rect.height == 42 + 2 * (f.input.layoutManager?.defaultLineHeight(for: Typed.font) ?? 0))
    f.input.selectAll(nil); add(String(repeating: "A long pasted text. ", count: 400))
    #expect(f.rect.size == last.size)
    f.prepare(busy: true)
    #expect(f.input.string.isEmpty && f.rect.width > empty.width && f.rect.height == 42)
}
@MainActor @Test func onlyTheGlassOfTheFieldTakesClicks() {
    let f = Field(stage: Stage())
    f.follow(.init(rect: fieldRect, grown: 1))
    #expect(f.covers(CGPoint(x: Field.room.width / 2, y: 70)) && !f.covers(CGPoint(x: 20, y: 70)) && !f.covers(CGPoint(x: Field.room.width / 2, y: 110)))
    f.follow(nil)
    #expect(!f.covers(CGPoint(x: Field.room.width / 2, y: 70)))
}
@Test func theGlassFollowsFastTypingWithoutAJump() {
    func field(_ w: Double, _ h: Double = 42) -> Scene { .holding([CGRect(x: -w / 2, y: Scene.top, width: w, height: h)]) }
    var m = Motion(), t = 0.0, wide = 160.0
    m.go(field(wide), from: Scene.resting.form, at: 0)
    // Letters come from the first moment on, while the field still opens.
    var last = m.form(0).panes.first?.rect.width ?? 0, speed = 0.0
    for i in 1...240 {
        if i % 8 == 0, wide < 400 { wide += 9; let ok = m.flow(field(wide), at: t); #expect(ok) }
        let before = m.form(t)
        t += 1 / 120
        let f = m.form(t), w = f.panes[0].rect.width
        if t > Form.duration, wide < 400 {
            #expect(w >= last && w - last < 2.5 && abs(w - last - speed) < 0.7) // steady, no steps
            #expect(wide - w < 2 * 27) // the end of the text is on the glass
        }
        if t > Form.duration { #expect(f.panes[0].grown == 1) } // typing doesn't hold the opening up
        speed = w - (before.panes.first?.rect.width ?? 0); last = w
    }
    // A long text at once, then an empty field: quick, in one go and without swinging past.
    for (w, h) in [(440.0, 122.0), (160, 42)] {
        let from = m.form(t).panes[0].rect.size, at = t
        let ok = m.flow(field(w, h), at: t)
        #expect(ok)
        #expect(abs(m.form(t).panes[0].rect.width - from.width) < 0.11)
        while !m.settled(t) {
            t += 1 / 120
            let r = m.form(t).panes[0].rect
            #expect(r.width >= min(w, from.width) - 0.01 && r.width <= max(w, from.width) + 0.01 && r.minY == Scene.top)
        }
        #expect(t - at < 0.6 && m.form(t) == field(w, h).form)
    }
    // With Reduce Motion it is there at once.
    m.go(field(300), from: m.form(t), at: t, still: true)
    #expect(m.settled(t) && m.form(t) == field(300).form)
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
    ask.contentView = Panels.hosting(StagePane(stage: Stage(), place: 0, origin: .zero) { Ask(model: Model(), question: .init(id: "1", text: "Open Notes")) { _ in } })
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
    let working = Pod.plan(s, mood: .acting, top: Scene.top)
    #expect(working.count == 1 && working[0].kind == .step && working[0].detail == "Now the seven" && !working[0].detailAbove)
    s.step = "84"; s.gist = ""; s.request = "“12 times 7”"; s.done = true
    let short = Pod.plan(s, mood: .idle, top: Scene.top)
    #expect(short.count == 1 && short[0].kind == .answer && short[0].detail == "“12 times 7”" && short[0].detailAbove && !short[0].long)
    s.step = String(repeating: "A long answer. ", count: 60)
    #expect(Pod.plan(s, mood: .idle, top: Scene.top)[0].long)
    s.failed = true
    #expect(Pod.plan(s, mood: .error, top: Scene.top)[0].kind == .failure)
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
/// Linux repeats the frames it is told. An old one arrives while the window is still being dragged.
@MainActor @Test func anOldFrameFromLinuxDoesNotPullTheWindowBack() {
    let w = LinuxWindow(id: 1, owner: LinuxWindows(), popup: false, framed: false)
    w.settled = true
    let frames = [300, 260, 220].map { x in w.setFrame(NSRect(x: x, y: 200, width: x + 100, height: 200), display: false); return w.linuxFrame }
    #expect(w.isLate { $0 == frames[1] } && w.isLate { $0.size == frames[1].size })
    #expect(!w.isLate { $0 == frames[2] } && !w.isLate { $0.size == frames[2].size }) // the newest
    #expect(!w.isLate { $0 == frames[1].offsetBy(dx: 2, dy: 0) }) // Linux chose this one itself
    w.follow(["maximized": true])
    let full = w.linuxFrame
    w.follow(["maximized": false])
    #expect(w.linuxFrame == frames[2] && w.isLate { $0 == CGRect(origin: full.origin, size: frames[2].size) }) // the new size in the old place
}
/// Every non-popup Linux window is a standard macOS window with native title bar and traffic lights.
@MainActor @Test func linuxWindowsCanBeResizedAndFillTheScreen() {
    let w = LinuxWindow(id: 1, owner: LinuxWindows(), popup: false, framed: false)
    #expect(w.styleMask.contains([.titled, .closable, .resizable, .miniaturizable]) && !w.styleMask.contains(.fullSizeContentView) && w.collectionBehavior.contains(.fullScreenPrimary))
    #expect(w.standardWindowButton(.zoomButton)?.isHidden == false)
    let start = NSRect(x: 100, y: 100, width: 500, height: 300)
    w.setFrame(start, display: false); w.settled = true
    let content = w.contentRect(forFrameRect: start)
    #expect(w.linuxFrame.size == CGSize(width: content.width * 2, height: content.height * 2))
    for state in ["maximized", "fullscreen"] {
        w.follow([state: true])
        #expect(w.frame.width > 500 && w.frame.height > 300)
        #expect(!w.styleMask.contains(.fullScreen)) // nobody clicked in it, so it must not take the whole screen
        w.follow([state: false])
        #expect(w.frame == start)
    }
}
