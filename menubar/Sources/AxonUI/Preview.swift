import AppKit
import AxonEngine
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

/// Draws the overlay and the icons to files, so the design can be checked without running the app.
@MainActor
public enum Preview {
    public nonisolated static func menuBar(_ mood: Mood) -> NSImage { Icons.menuBar(mood) }

    /// The app icon in all its sizes, as an .icns file.
    public nonisolated static func icon(to file: URL, sizes: [Int] = [16, 32, 128, 256, 512, 1024]) -> Bool {
        guard let d = CGImageDestinationCreateWithURL(file as CFURL, UTType.icns.identifier as CFString, sizes.count, nil), let largest = sizes.max(), let big = icon(largest) else { return false }
        for n in sizes {
            guard let c = context(n, n, 1) else { return false }
            c.interpolationQuality = .high; c.draw(big, in: CGRect(x: 0, y: 0, width: n, height: n))
            guard let i = c.makeImage() else { return false }
            CGImageDestinationAddImage(d, i, nil)
        }
        return CGImageDestinationFinalize(d)
    }
    nonisolated static func icon(_ n: Int) -> CGImage? {
        guard let c = context(n, n, 1) else { return nil }
        c.translateBy(x: 0, y: CGFloat(n)); c.scaleBy(x: CGFloat(n) / 1024, y: -CGFloat(n) / 1024)
        Icons.app(in: c)
        return c.makeImage()
    }
    private nonisolated static func context(_ w: Int, _ h: Int, _ scale: CGFloat) -> CGContext? {
        let c = CGContext(
            data: nil, width: Int(CGFloat(w) * scale), height: Int(CGFloat(h) * scale), bitsPerComponent: 8, bytesPerRow: 0, space: Paint.space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
        c?.scaleBy(x: scale, y: scale)
        return c
    }

    /// What is on screen at one moment. Liquid Glass only exists on a real screen, so the panes are painted here.
    struct Moment {
        var form: Form, texts: [[(Fill, Double)]] = []
        var lights: [([Particle], Double)] = [], nuclei: [(Scene, Mood, Double)] = [], t = 1.1
        /// The caret does not blink while somebody types.
        var typing = false
        enum Fill: Equatable { case pod(Pod), field(String), question(String) }
        init(form: Form) { self.form = form }
        @MainActor init(_ s: Snapshot, _ mood: Mood, typing: Bool) {
            let (scene, fills) = Preview.plan(s, mood, typing: typing ? "" : nil)
            form = scene.form; texts = fills.map { [($0, 1)] }
            if scene != .resting { lights = [(scene.lights(mood, form.glass.body.threads), 1)] }
            nuclei = [(scene, mood, 1)]
        }
    }
    private static let hint = "Ask Axon…"
    static func plan(_ s: Snapshot, _ mood: Mood, typing: String?) -> (Scene, [Moment.Fill]) {
        let field = typing.map { Typed.rect(Typed($0).size(hint: hint)) }
        let pods = Pod.plan(s, mood: mood, top: field.map { $0.maxY + 10 } ?? Scene.top)
        var rects = pods.map(\.rect), fills = pods.map { Moment.Fill.pod($0) }
        if let field { rects.insert(field, at: 0); fills.insert(.field(typing ?? ""), at: 0) }
        if let q = s.question { rects.append(CGRect(x: -170, y: Scene.top, width: 340, height: 116)); fills.append(.question(q.text)) }
        return (!rects.isEmpty ? .holding(rects) : mood == .listening || mood == .dictating ? .spread : .resting, fills)
    }
    static func draw(_ m: Moment, paper: CGImage?, dark: Bool, notch: Bool = true, size: CGSize = CGSize(width: 760, height: 200), scale: CGFloat) -> CGImage? {
        let w = size.width, h = size.height, bar = 32.0, ink: CGFloat = dark ? 1 : 0.08
        guard let c = context(Int(w), Int(h), scale) else { return nil }
        if let paper {
            let k = max(w / Double(paper.width), h / Double(paper.height)), pw = k * Double(paper.width), ph = k * Double(paper.height)
            c.draw(paper, in: CGRect(x: (w - pw) / 2, y: h - ph, width: pw, height: ph))
        } else {
            c.setFillColor((dark ? RGB(0.13, 0.17, 0.27) : RGB(0.84, 0.92, 1)).cg()); c.fill(CGRect(x: 0, y: 0, width: w, height: h))
        }
        c.setFillColor(CGColor(gray: dark ? 0 : 1, alpha: 0.25)); c.fill(CGRect(x: 0, y: h - bar, width: w, height: bar))
        if notch { c.setFillColor(.black); c.addPath(CGPath(roundedRect: CGRect(x: w / 2 - 92, y: h - bar, width: 184, height: 60), cornerWidth: 9, cornerHeight: 9, transform: nil)); c.fillPath() }
        c.translateBy(x: w / 2, y: h - bar); c.scaleBy(x: 1, y: -1)
        c.clip(to: CGRect(x: -w / 2, y: 0, width: w, height: h))
        @discardableResult func write(_ s: String, _ font: NSFont, _ a: Double, _ r: CGRect, left: CGFloat? = nil) -> CGFloat {
            let l = CTLineCreateWithAttributedString(NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: NSColor(white: ink, alpha: a)])),
                wide = CTLineGetTypographicBounds(l, nil, nil, nil)
            c.textMatrix = CGAffineTransform(scaleX: 1, y: -1); c.textPosition = CGPoint(x: left ?? r.midX - wide / 2, y: r.midY + font.pointSize * 0.36); CTLineDraw(l, c)
            return (left ?? 0) + wide
        }
        func path(_ r: CGRect) -> CGPath { let k = min(Scene.radius(r), r.width / 2); return CGPath(roundedRect: r, cornerWidth: k, cornerHeight: k, transform: nil) }
        for p in m.form.panes { c.addPath(path(p.rect)); c.setFillColor(CGColor(gray: dark ? 0.62 : 1, alpha: (dark ? 0.24 : 0.5) * p.alpha)); c.fillPath() }
        for p in m.form.panes {
            let view = ImageRenderer(content: Shade(size: p.rect.size, dark: dark).frame(width: p.rect.width, height: p.rect.height))
            view.scale = scale
            if let i = view.cgImage { c.saveGState(); c.addPath(path(p.rect)); c.clip(); c.setAlpha(p.alpha); c.draw(i, in: p.rect); c.restoreGState() }
        }
        guard let p = m.form.picture(scale, look: GlassLook(dark: dark)) else { return nil }
        c.saveGState(); c.translateBy(x: p.frame.minX, y: p.frame.maxY); c.scaleBy(x: 1, y: -1); c.draw(p.image, in: CGRect(origin: .zero, size: p.frame.size)); c.restoreGState()
        for (s, mood, a) in m.nuclei where a > 0 {
            guard let n = s.nucleus(mood) else { continue }
            c.saveGState(); c.setAlpha(a * (0.86 + 0.14 * cos(m.t * 3.5)))
            Paint.nucleus(n.at, n.radius, reach: n.reach, n.hue, in: c); c.restoreGState()
        }
        for (all, a) in m.lights where a > 0 {
            for l in all {
                for k in 0..<Particle.tail {
                    let u = (m.t / l.period + l.shift).truncatingRemainder(dividingBy: 1) - Double(k) * l.gap
                    if u > 0 { Paint.spark(l.position(u), l.size * (1 - 0.05 * Double(k)), l.hue, a * Particle.shine(u) * (k == 0 ? 1 : 0.35 * (1 - Double(k) / Double(Particle.tail))), c) }
                }
            }
        }
        for (i, fills) in m.texts.enumerated() where i < m.form.panes.count {
            let pane = m.form.panes[i], r = pane.rect
            for (f, a) in fills where a * pane.shows > 0 {
                c.saveGState(); c.addPath(path(r)); c.clip()
                let a = a * pane.shows * pane.alpha
                switch f {
                case .pod(let x):
                    // The app's own view, so that the text here is the text on screen.
                    let view = ImageRenderer(content: PodText(pod: x, close: {}).frame(width: x.rect.width, height: x.rect.height).environment(\.ink, Ink(dark: dark)))
                    view.scale = scale
                    if let i = view.cgImage {
                        c.saveGState(); c.setAlpha(a); c.translateBy(x: r.midX - x.rect.width / 2, y: r.minY + x.rect.height); c.scaleBy(x: 1, y: -1);
                        c.draw(i, in: CGRect(origin: .zero, size: x.rect.size)); c.restoreGState()
                    }
                case .field(let text):
                    c.saveGState(); c.setAlpha(a)
                    Paint.nucleus(CGPoint(x: r.minX + 24, y: r.minY + Typed.line / 2), 4.5, reach: 12, .cyan, in: c)
                    c.restoreGState()
                    // Laid out as in the app, with the caret at the end.
                    let t = Typed(text.isEmpty ? hint : text), all = NSRange(location: 0, length: t.storage.length), left = r.minX + Typed.left, top = r.minY + t.pad
                    t.storage.addAttribute(.foregroundColor, value: NSColor(white: ink, alpha: text.isEmpty ? a * 0.75 : a), range: all)
                    let glyphs = t.manager.glyphRange(for: t.container), up = t.height - t.visible
                    var end = CGRect(x: 0, y: 0, width: 0, height: t.row)
                    if !text.isEmpty {
                        let extra = t.manager.extraLineFragmentRect
                        end = extra.height > 0 ? extra : t.manager.boundingRect(forGlyphRange: NSRange(location: glyphs.length - 1, length: 1), in: t.container)
                    }
                    c.clip(to: CGRect(x: left - 2, y: top, width: r.maxX - left, height: t.visible))
                    NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: true)
                    t.manager.drawGlyphs(forGlyphRange: glyphs, at: CGPoint(x: left, y: top - up))
                    NSGraphicsContext.restoreGraphicsState()
                    if (m.t * 1.2).truncatingRemainder(dividingBy: 1) < 0.6 || m.typing {
                        c.setFillColor(CGColor(gray: ink, alpha: a)); c.fill(CGRect(x: left + (text.isEmpty ? 0 : end.maxX) + 0.5, y: top - up + end.minY + 1, width: 1.5, height: t.row - 2))
                    }
                case .question(let text):
                    let left = r.minX + 18
                    write("Axon wants to:", .systemFont(ofSize: 13.5), a * 0.88, CGRect(x: r.minX, y: r.minY + 18, width: r.width, height: 14), left: left)
                    write(text, .systemFont(ofSize: 13.5, weight: .medium), a, CGRect(x: r.minX, y: r.minY + 40, width: r.width, height: 16), left: left)
                    for (label, x, wide) in [("Don't allow", r.maxX - 196, 88.0), ("Allow once", r.maxX - 100, 84)] {
                        let b = CGRect(x: x, y: r.minY + 74, width: wide, height: 24)
                        c.addPath(CGPath(roundedRect: b, cornerWidth: 12, cornerHeight: 12, transform: nil)); c.setFillColor(CGColor(gray: ink, alpha: a * 0.14)); c.fillPath()
                        write(label, .systemFont(ofSize: 12.5), a, b)
                    }
                }
                c.restoreGState()
            }
        }
        return c.makeImage()
    }

    /// Plays the cues with the timing of the app and writes one PNG a frame.
    static func film(_ cues: [Demo.Cue], to dir: URL, fps: Double, paper: CGImage?, dark: Bool, size: CGSize) {
        struct Change { var at: Double, scene: Scene, mood: Mood, fills: [Moment.Fill], threads: [Thread], reshaped: Bool, typing: Bool }
        var changes: [Change] = [], t = 0.0, typed: String?
        var motion = Motion(), ways: [(Double, Motion)] = []
        for q in cues {
            let (scene, fills) = plan(q.s, q.mood, typing: q.typing)
            let new = changes.last.map { $0.scene != scene } ?? true, grows = typed != nil && q.typing != nil
            if new, !(grows && motion.flow(scene, at: t)) { motion.go(scene, from: ways.isEmpty ? scene.form : motion.form(t), at: t) }
            ways.append((t, motion)); typed = q.typing
            changes.append(Change(at: t, scene: scene, mood: q.mood, fills: fills, threads: scene.form.glass.body.threads, reshaped: new && !grows, typing: q.typing != nil && q.lasts < 0.3))
            t += q.lasts
        }
        let all = changes, end = t, way = ways
        func fade(_ x: Double) -> Double { min(1, max(0, x)) }
        func moment(_ t: Double) -> Moment {
            let i = all.lastIndex { $0.at <= t } ?? 0, field = { (c: Change) in if case .field? = c.fills.first { true } else { false } }
            var m = Moment(form: way[i].1.form(t))
            m.t = t; m.typing = all[i].typing
            // While the field grows, the lights stay inside its tendrils.
            let now = field(all[i]) ? m.form.glass.body.threads : [], opened = all[...i].last { $0.reshaped }?.at ?? 0
            for (j, c) in all.enumerated() where c.at <= t && j >= i - 3 {
                let next = j + 1 < all.count ? all[j + 1] : nil, gone = next.map { fade(1 - (t - $0.at) / 0.1) } ?? 1
                let same = next.map { ($0.scene == c.scene || field($0) && field(c)) && $0.mood == c.mood } ?? false
                let old = j > 0 && (all[j - 1].scene == c.scene || field(all[j - 1]) && field(c)) && all[j - 1].mood == c.mood
                if !(same && j < i) {
                    let begin = c.at + (c.reshaped ? Form.duration : 0)
                    if c.scene != .resting { m.lights.append((c.scene.lights(c.mood, field(c) && !now.isEmpty ? now : c.threads), (field(c) ? fade((t - opened - Form.duration) / 0.35) : old ? 1 : fade((t - begin) / 0.35)) * gone)) }
                    m.nuclei.append((c.scene, c.mood, (old || j == 0 ? 1 : fade((t - c.at) / 0.3)) * (next.map { fade(1 - (t - $0.at) / 0.3) } ?? 1)))
                }
                for (k, f) in c.fills.enumerated() {
                    while m.texts.count <= k { m.texts.append([]) }
                    if j < i, let n = next, n.fills.indices.contains(k), n.fills[k] == f || { if case .field = f, case .field = n.fills[k] { true } else { false } }() { continue }
                    let stays = j > 0 && all[j - 1].fills.indices.contains(k) && { if case .field = f, case .field = all[j - 1].fills[k] { true } else { all[j - 1].fills[k] == f } }()
                    // A text whose pane goes away goes with it.
                    let leaves = next.map { $0.fills.indices.contains(k) ? fade(1 - (t - $0.at) / 0.12) : 1 } ?? 1
                    if j == i || leaves > 0, j >= i - 1 { m.texts[k].append((f, (stays || j == 0 ? 1 : fade((t - c.at - 0.08) / 0.16)) * leaves)) }
                }
            }
            return m
        }
        for n in 0..<Int(end * fps) { autoreleasepool { save(draw(moment(Double(n) / fps), paper: paper, dark: dark, size: size, scale: 2), String(format: "%04d.png", n), dir) } }
    }

    static func save(_ i: CGImage?, _ name: String, _ dir: URL) {
        guard let i, let d = CGImageDestinationCreateWithURL(dir.appendingPathComponent(name) as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(d, i, nil); CGImageDestinationFinalize(d)
    }
    private static func read(_ f: String) -> CGImage? { NSImage(contentsOfFile: f)?.cgImage(forProposedRect: nil, context: nil, hints: nil) }

    /// The text field with everything that changes its size.
    public static func typingFilm(to dir: URL, paper: String?, dark: Bool) {
        film(Demo.typing, to: dir, fps: 50, paper: paper.flatMap(read), dark: dark, size: CGSize(width: 640, height: 230))
    }
    /// A whole request, from rest to rest, as numbered frames.
    public static func film(to dir: URL, paper: String?, dark: Bool, typed: Bool) {
        film(Demo.request(typed: typed), to: dir, fps: 25, paper: paper.flatMap(read), dark: dark, size: CGSize(width: 640, height: 220))
    }

    /// The settings window with its frame, on every page.
    static func settings(dark: Bool) -> [(name: String, image: CGImage)] {
        let model = Model(), place = SettingsWindow.Place(), w = SettingsWindow.make(model, place)
        model.memories.sample = [
            Memory(own: true, text: "When I say calendar, I mean the work calendar"), Memory(own: true, place: .init(app: "Notes"), text: "Put new notes into the folder Ideas"),
            Memory(own: false, place: .init(site: "example.com"), text: "In example.com: type into SearchField \"Search\", then press return."),
        ]
        w.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        return (SettingsPage.allCases.map(\.rawValue) + ["Memory", "Request"]).compactMap { name in
            if let p = SettingsPage(rawValue: name) {
                place.page = p
            } else if name == "Memory" {
                place.page = .memories; model.memories.edit(model.memories.list[1])
            } else {
                place.page = .debug; model.memories.draft = nil
                model.traces.show(model.traces.list.first?.id)
            }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 1.5)) // the page looks for models and programs
            guard let v = w.contentView?.superview, let b = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return nil }
            v.cacheDisplay(in: v.bounds, to: b)
            return b.cgImage.map { (name, $0) }
        }
    }

    /// `papers` are wallpaper files, light first and then dark.
    public static func write(to dir: URL, papers: [String]) {
        let states: [(Snapshot, Mood, Bool)] = [
            (Demo.shot(.idle), .idle, false), (Demo.shot(.listening, step: Engine.listening), .listening, false), (Demo.shot(.idle), .idle, true),
            (Demo.shot(.thinking, step: "Thinking…", gist: "12 times 7 needs Calculator"), .thinking, false), (Demo.shot(.acting, step: "2/5 · Pressing 7 in Calculator"), .acting, false),
            (Demo.shot(.idle, step: "12 × 7 = 84", request: "“What is 12 times 7?”", done: true), .idle, false),
        ]
        for (i, dark) in [false, true].enumerated() {
            guard let c = context(1532, 624, 2) else { return }
            for (n, s) in states.enumerated() {
                guard let p = draw(Moment(s.0, s.1, typing: s.2), paper: i < papers.count ? read(papers[i]) : nil, dark: dark, scale: 2) else { continue }
                c.draw(p, in: CGRect(x: Double(n % 2) * 772, y: Double(2 - n / 2) * 212, width: 760, height: 200))
            }
            save(c.makeImage(), dark ? "states-dark.png" : "states-light.png", dir)
        }
        save(icon(1024), "icon.png", dir)
        // The text alone, on every wallpaper given and in both appearances.
        let words: [(Snapshot, Mood)] = [
            (Demo.shot(.error, step: Demo.missing, request: "“Open calculator and calculate 5 + 5”", done: true, failed: true), .error),
            (Demo.shot(.idle, step: "The design review starts at 9:30, lunch with Sam is at 13:00, and planning begins at 16:00.", request: "“What's on tomorrow?”", done: true), .idle),
            (Demo.shot(.acting, step: "2/3 · Typing “On my way”", gist: "Anna is in Messages, so I open that first"), .acting),
        ]
        for (n, file) in papers.enumerated() {
            for dark in [true, false] {
                guard let c = context(1532, 476, 2) else { return }
                for (i, w) in words.enumerated() {
                    guard let p = draw(Moment(w.0, w.1, typing: false), paper: read(file), dark: dark, notch: false, size: CGSize(width: 760, height: 232), scale: 2) else { continue }
                    c.draw(p, in: CGRect(x: Double(i % 2) * 772, y: Double(1 - i / 2) * 244, width: 760, height: 232))
                }
                save(c.makeImage(), "text-\(n)-\(dark ? "dark" : "light").png", dir)
            }
        }
        for dark in [false, true] { for (name, i) in settings(dark: dark) { save(i, "settings-\(name.lowercased())\(dark ? "-dark" : "").png", dir) } }
    }
}
