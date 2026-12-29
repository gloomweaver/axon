import AppKit
import QuartzCore

/// What hangs from the top of the screen, in points below the middle of the edge. The glass is the same in every state:
/// only the lights inside it change with the mood.
enum Scene: Hashable, Sendable {
    /// Only the cell with short, pulled-in tendrils; tendrils spread to both sides; or panes held by tendrils.
    case resting, spread
    case holding([CGRect])
    /// Where the first pane starts, leaving a clean liquid-tethered neck below the notch.
    static let top = 29.0

    static let size = CGSize(width: 880, height: 460)
    static func radius(_ r: CGRect) -> CGFloat { min(r.height / 2, 16) }
    func nucleus(_ mood: Mood) -> (at: CGPoint, radius: Double, reach: Double, hue: RGB)? {
        if mood == .stopped || self == .resting && mood == .idle { return nil }
        let hue = Icons.hue(mood == .idle ? .thinking : mood)
        return self == .resting ? (CGPoint(x: 0, y: 5.5), 3.6, 20, hue) : (CGPoint(x: 0, y: 9.0), 5.4, 32, hue)
    }

    /// What it looks like once everything has grown.
    var form: Form {
        switch self {
        case .resting: Form(rest: 1, cell: CGSize(width: 56, height: 14))
        case .spread: Form(sides: 1, spread: 1, cell: CGSize(width: 96, height: 24))
        case .holding(let r): Form(cell: CGSize(width: 66, height: 18), panes: r.map { .init(rect: $0, grown: 1) })
        }
    }

    /// The lights for a mood. Listening draws them in toward the cell, and acting sends them out.
    func lights(_ mood: Mood, _ threads: [Thread]) -> [Particle] {
        let spread = self == .spread, panes = form.panes.map { $0.rect.insetBy(dx: 5, dy: 5) }
        let (hue, period, share): (RGB, Double, Int)
        switch mood {
        case .idle: (hue, period, share) = (.violet, 4.2, 1)
        case .listening: (hue, period, share) = (.cyan, 2.4, 2)
        case .dictating: (hue, period, share) = (.cyan, 1.7, 2)
        case .recording: (hue, period, share) = (.red, 3.2, 1)
        case .thinking: (hue, period, share) = (.violet, 2.9, 2)
        case .acting: (hue, period, share) = (.green, 1.9, 2)
        case .confirming: (hue, period, share) = (.amber, 4.4, 1)
        case .stopped, .error: return []
        }
        var out: [Particle] = []
        for (i, t) in threads.enumerated() where t.main || i % 4 == 0 {
            // None behind the text.
            if t.points.count(where: { p in panes.contains { $0.contains(p) } }) * 6 > t.points.count { continue }
            let n = t.main && spread ? share : 1
            for j in 0..<n {
                let inward = mood == .listening && spread || mood == .thinking && (i + j) % 2 == 0
                out.append(Particle(thread: t, hue: hue, period: period * (1 + 0.12 * Double(i % 4)), shift: Double((i * 37 + j * 100 / n) % 100) / 100, size: t.main ? 1.25 : 0.8, inward: inward))
            }
        }
        return out
    }

}

/// The overlay at one moment, also halfway between two scenes. Everything in it can be blended, so the glass really grows,
/// stretches and flows instead of fading from one picture to the next.
struct Form: Equatable, Sendable {
    struct Pane: Equatable, Sendable {
        var rect: CGRect, grown: Double
        /// A pane that goes away dissolves where it is, while its tendrils thin and draw back.
        var alpha = 1.0
        /// How much of the text is visible.
        var shows: Double { min(1, max(0, (grown - 0.35) / 0.35)) }
        /// A pane starts as a drop in the cell, sinks down and then widens.
        static func drop(_ r: CGRect) -> CGRect { CGRect(x: r.midX * 0.3 - 15, y: 14, width: 30, height: 14) }
    }
    /// How far they have grown: the short tendrils at rest, the long ones to both sides, and those that hang down when nothing
    /// else does.
    var rest = 0.0, sides = 0.0, spread = 0.0
    var cell = CGSize.zero, panes: [Pane] = []

    /// How long a change takes. Text can be read long before that.
    static let duration = 0.62
    /// Fast at first, with a soft swing at the end.
    static func swing(_ x: Double) -> Double { x >= 1 ? 1 : 1 - exp(-6.6 * x) * cos(5.6 * x) * (1 - x * x) }
    static func ease(_ x: Double) -> Double { let x = min(1, max(0, x)); return 1 - pow(1 - x, 2.6) }

    /// The way from one form to another, from 0 to 1.
    func toward(_ to: Form, _ x: Double) -> Form {
        if x >= 1 { return to }
        let s = Self.swing(x), away = Self.ease(x / 0.6), grow = Self.ease((x - 0.06) / 0.94)
        func l(_ a: Double, _ b: Double, _ k: Double) -> Double { a + (b - a) * k }
        func g(_ a: Double, _ b: Double) -> Double { l(a, b, b < a ? away : grow) }
        var f = Form(rest: g(rest, to.rest), sides: g(sides, to.sides), spread: g(spread, to.spread), cell: CGSize(width: l(cell.width, to.cell.width, s), height: l(cell.height, to.cell.height, s)))
        for i in 0..<max(panes.count, to.panes.count) {
            if i >= to.panes.count {
                var p = panes[i]
                p.grown *= 1 - away; p.alpha *= pow(max(0, 1 - x / 0.55), 1.4)
                if p.grown > 0.001 { f.panes.append(p) }
                continue
            }
            let b = to.panes[i], a = i < panes.count ? panes[i] : Pane(rect: Pane.drop(b.rect), grown: 0)
            // It sinks first and widens after that.
            let wide = a.grown < b.grown ? Self.swing(max(0, x - 0.1) / 0.9) : s, down = s
            let w = max(24, l(a.rect.width, b.rect.width, wide)), h = max(8, l(a.rect.height, b.rect.height, down)), m = l(a.rect.midX, b.rect.midX, s)
            f.panes.append(Pane(rect: CGRect(x: m - w / 2, y: l(a.rect.minY, b.rect.minY, down), width: w, height: h), grown: g(a.grown, b.grown), alpha: l(a.alpha, 1, grow)))
        }
        return f
    }

    /// The glass, and the threads that lie on top of the panes.
    var glass: (body: Glass, over: Glass) {
        var g = Glass(), over = Glass(edge: false)
        func add(_ t: [Thread], _ k: Double) { g.threads += k >= 1 ? t : t.compactMap { $0.grown(k) } }
        /// A tendril that lets go of its pane is thin all along: the wide end was part of the pane.
        func hold(_ t: [Thread], _ p: Pane) {
            add(
                p.alpha >= 1
                    ? t
                    : t.map {
                        var t = $0; for i in t.radii.indices where i > t.radii.count / 3 { t.radii[i] = min(t.radii[i], 1.6) }; return t
                    }, p.grown)
        }
        // Sleek symmetric liquid collar tendrils when listening/dictating (.spread) — no spider branches.
        if sides > 0 || spread > 0 {
            let k = max(sides, spread)
            for (side, s) in [-1.0, 1].enumerated() {
                add(
                    Grow.bridge(
                        11 + side,
                        CGPoint(x: s * 34, y: 15),
                        CGPoint(x: s * 54, y: 16),
                        CGPoint(x: s * 74, y: 8),
                        CGPoint(x: s * 96, y: 0),
                        radius: 1.5, twigs: 0, wiggle: 0),
                    k)
                if spread > 0 {
                    add(
                        Grow.bridge(
                            13 + side,
                            CGPoint(x: s * 22, y: 19),
                            CGPoint(x: s * 42, y: 20),
                            CGPoint(x: s * 58, y: 10),
                            CGPoint(x: s * 72, y: 0),
                            radius: 0.95, twigs: 0, wiggle: 0),
                        spread)
                }
            }
        }
        for (i, p) in panes.enumerated() {
            let r = p.rect, h = Scene.radius(r)
            if i == 0 {
                // Single solid hourglass liquid-glass neck flowing seamlessly from the notch into the card top.
                let cx = r.midX * 0.5
                hold(
                    Grow.bridge(
                        61, CGPoint(x: cx, y: 6), CGPoint(x: cx, y: r.minY * 0.45), CGPoint(x: cx, y: r.minY * 0.65), CGPoint(x: cx, y: r.minY + 4),
                        radius: 13.0, twigs: 0, wiggle: 0),
                    p)
                // Two subtle, curved shoulder tendrils hugging the hourglass waist.
                let inner = min(r.width * 0.23, 58), outer = min(r.width * 0.34, 86)
                for (side, s) in [-1.0, 1].enumerated() {
                    hold(
                        Grow.bridge(
                            62 + side * 5,
                            CGPoint(x: s * outer + cx, y: 0),
                            CGPoint(x: s * (outer - 4) + cx, y: 12),
                            CGPoint(x: s * (inner + 8) + cx, y: r.minY - 6),
                            CGPoint(x: s * inner + cx, y: r.minY + 2),
                            radius: 0.95, twigs: 0, wiggle: 0),
                        p)
                }
            } else if p.alpha >= 1 {
                // Single clean centered liquid tether if two separate panels (e.g. typing + confirmation) are open.
                let above = panes[i - 1].rect, cx = (max(r.minX, above.minX) + min(r.maxX, above.maxX)) / 2
                hold(
                    Grow.bridge(
                        61 + i * 10, CGPoint(x: cx, y: above.maxY - 3), CGPoint(x: cx, y: above.maxY + 2), CGPoint(x: cx, y: r.minY - 2), CGPoint(x: cx, y: r.minY + 3),
                        radius: 6.0, twigs: 0, wiggle: 0),
                    p)
            }
            if p.alpha >= 1 { g.panes.append((r, h)) }
        }
        if cell.width > 0 { g.cell = cell }
        return (g, over)
    }

    /// Everything to draw, from the bottom up, and the room it needs.
    func layers(look: GlassLook) -> (layers: [(glass: Glass, alpha: Double)], box: CGRect, threads: [Thread]) {
        var (body, over) = glass
        body.look = look; over.look = look
        var box = CGRect.null
        for r in (body.threads + over.threads).map(\.bounds) + panes.map(\.rect) + [CGRect(x: -cell.width / 2, y: 0, width: cell.width, height: cell.height)] { box = box.union(r) }
        box = box.insetBy(dx: -14, dy: -14).intersection(CGRect(x: -Scene.size.width / 2, y: 0, width: Scene.size.width, height: Scene.size.height)).integral
        var all = [(body, 1.0)]
        if !over.threads.isEmpty { all.append((over, 1)) }
        for p in panes where p.alpha > 0 && p.alpha < 1 {
            var g = Glass(panes: [(p.rect, Scene.radius(p.rect))], edge: false)
            g.look = look
            all.append((g, p.alpha))
        }
        return (all, box, body.threads)
    }

    /// A finished picture, drawn without the GPU.
    struct Picture: @unchecked Sendable { var image: CGImage, frame: CGRect, threads: [Thread] }
    func picture(_ scale: CGFloat, look: GlassLook) -> Picture? {
        let (all, box, threads) = layers(look: look)
        guard let under = all[0].glass.image(box, scale) else { return nil }
        let room = CGRect(x: 0, y: 0, width: under.width, height: under.height)
        guard all.count > 1,
            let c = CGContext(
                data: nil, width: under.width, height: under.height, bitsPerComponent: 8, bytesPerRow: 0, space: Paint.space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return Picture(image: under, frame: box, threads: threads) }
        c.draw(under, in: room)
        for l in all.dropFirst() { if let i = l.glass.image(box, scale) { c.setAlpha(l.alpha); c.draw(i, in: room) } }
        return c.makeImage().map { Picture(image: $0, frame: box, threads: threads) }
    }

    /// One frame for the screen. It is made off the main thread, by the GPU if there is one.
    struct Frame: @unchecked Sendable { var contents: Any, part = CGRect(x: 0, y: 0, width: 1, height: 1), frame: CGRect, threads: [Thread] }
    func frame(_ scale: CGFloat, look: GlassLook, last: Bool) async -> Frame? {
        let (all, box, threads) = layers(look: look)
        if let f = await GlassGPU.shared?.draw(all, box, scale, last: last) { return Frame(contents: f.surface, part: f.part, frame: box, threads: threads) }
        return picture(scale, look: look).map { Frame(contents: $0.image, frame: $0.frame, threads: $0.threads) }
    }
}

/// Shows the crisp vector liquid-tethered neck, outer shoulder filaments, resting notch pill, and mood lights.
@MainActor
final class WebView: NSView {
    private let neck = CALayer()
    private var lights = CALayer()
    private var form = Form(), motion = Motion(), goal: Scene?, mood = Mood.idle
    private var lit = false
    private var link: CADisplayLink?, scale: CGFloat = 2, look = GlassLook(), still = false
    /// Tells the panes where they are in this frame, so that card and tether move as one.
    var moved: (Form, _ settled: Bool) -> Void = { _, _ in }
    var settled: Bool { link == nil }
    override var isFlipped: Bool { true }
    init() {
        super.init(frame: CGRect(origin: .zero, size: Scene.size))
        wantsLayer = true
        layer!.masksToBounds = true
        let holder = CALayer()
        holder.position = CGPoint(x: Scene.size.width / 2, y: 0) // the origin is the middle of the top edge
        holder.addSublayer(neck); layer!.addSublayer(holder)
        lights.position = holder.position; layer!.addSublayer(lights)
    }
    required init?(coder _: NSCoder) { nil }
    override func hitTest(_: NSPoint) -> NSView? { nil }

    func show(_ s: Scene, _ m: Mood, scale: CGFloat, look: GlassLook, still: Bool, flow: Bool = false) {
        let redraw = scale != self.scale || look != self.look || goal == nil || m != mood
        self.scale = scale; self.look = look; self.still = still
        if s != goal || redraw {
            let kept = if case .holding(let a)? = goal, case .holding(let b) = s { a.count == b.count } else { false }
            goal = s; mood = m
            if still || !flow || !motion.flow(s, at: CACurrentMediaTime()) { motion.go(s, from: form, at: CACurrentMediaTime(), still: still) }
            if !kept { lit = false; swap(&lights, for: CALayer(), fade: still ? 0 : 0.1) }
            if link == nil {
                link = displayLink(target: self, selector: #selector(tick))
                link!.add(to: .main, forMode: .common)
            }
            tick()
        }
    }
    @objc private func tick() {
        guard let goal else { return }
        let now = CACurrentMediaTime(), f = motion.form(now), done = motion.settled(now)
        form = f
        CATransaction.begin(); CATransaction.setDisableActions(true)
        if let drawn = Self.renderTether(f, mood: mood, scale: scale) {
            neck.contents = drawn.image; neck.contentsScale = scale; neck.frame = drawn.frame
        } else {
            neck.contents = nil
        }
        moved(f, done && goal == self.goal)
        if lit { lights.sublayers = [shine(goal, form: f)] }
        CATransaction.commit()
        if !lit, motion.opened(now), goal == self.goal {
            lit = true
            swap(&lights, for: shine(goal, form: f), fade: still ? 0 : 0.28)
        }
        if done, goal == self.goal, form == goal.form { link?.invalidate(); link = nil }
    }

    private func shine(_ s: Scene, form f: Form) -> CALayer {
        let l = CALayer()
        guard s != .resting, mood != .stopped, mood != .error, let first = f.panes.first, first.alpha > 0.5 else { return l }
        let hue = Icons.hue(mood == .idle ? .thinking : mood)
        let cx = first.rect.midX, topY = first.rect.minY + 2
        for (idx, sign) in [-1.0, 1.0].enumerated() {
            let pts = Self.curvePoints(
                CGPoint(x: cx + sign * 62, y: 0),
                CGPoint(x: cx + sign * 42, y: 0),
                CGPoint(x: cx + sign * 34, y: topY * 0.78),
                CGPoint(x: cx + sign * 52, y: topY),
                steps: 20)
            let t = Thread(points: pts, radii: Array(repeating: 1.4, count: pts.count))
            let p = Particle(thread: t, hue: hue, period: 2.1 + Double(idx) * 0.45, shift: Double(idx) * 0.45, size: 1.15, inward: mood == .listening || mood == .dictating)
            l.addSublayer(Self.particle(p, still: still))
        }
        return l
    }

    private static func curvePoints(_ a: CGPoint, _ c1: CGPoint, _ c2: CGPoint, _ b: CGPoint, steps: Int) -> [CGPoint] {
        (0...steps).map { i in
            let t = Double(i) / Double(steps), m = 1 - t
            return CGPoint(
                x: m * m * m * a.x + 3 * m * m * t * c1.x + 3 * m * t * t * c2.x + t * t * t * b.x,
                y: m * m * m * a.y + 3 * m * m * t * c1.y + 3 * m * t * t * c2.y + t * t * t * b.y)
        }
    }

    /// Renders either the sleek resting notch pill or the dark liquid-glass concave hourglass neck + delicate shoulder filaments.
    private static func renderTether(_ f: Form, mood: Mood, scale: CGFloat) -> (image: CGImage, frame: CGRect)? {
        let hue = Icons.hue(mood == .idle ? .thinking : mood)
        let active = mood != .idle && mood != .stopped
        let first = f.panes.first

        // Resting state: sleek notch-docked dark glass pill with glowing mood dot + "Axon"
        if first == nil || (first?.alpha ?? 0) < 0.05 {
            let w: CGFloat = 116, h: CGFloat = 26, pad: CGFloat = 14
            let box = CGRect(x: -w / 2 - pad, y: 0, width: w + 2 * pad, height: h + pad)
            let pw = Int(box.width * scale), ph = Int(box.height * scale)
            guard pw > 0, ph > 0, let c = CGContext(data: nil, width: pw, height: ph, bitsPerComponent: 8, bytesPerRow: 0, space: Paint.space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            c.translateBy(x: 0, y: CGFloat(ph)); c.scaleBy(x: scale, y: -scale)
            c.translateBy(x: -box.minX, y: -box.minY)

            let pill = CGRect(x: -w / 2, y: -12, width: w, height: h + 12)
            let path = CGPath(roundedRect: pill, cornerWidth: 13, cornerHeight: 13, transform: nil)
            c.saveGState()
            c.setShadow(offset: CGSize(width: 0, height: -4), blur: 10, color: CGColor(gray: 0, alpha: 0.45))
            c.addPath(path); c.setFillColor(RGB(0.055, 0.068, 0.105).cg(0.94)); c.fillPath()
            c.restoreGState()

            c.saveGState(); c.addPath(path); c.clip()
            c.drawLinearGradient(
                Paint.gradient([(RGB(0.095, 0.115, 0.165).cg(0.94), 0), (RGB(0.043, 0.052, 0.082).cg(0.96), 1)]),
                start: CGPoint(x: 0, y: 0), end: CGPoint(x: 0, y: h), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
            c.restoreGState()

            c.addPath(path); c.setLineWidth(1); c.setStrokeColor(RGB.white.cg(0.15)); c.strokePath()

            // Subtle mood dot + "Axon"
            let dotC = CGPoint(x: -18, y: h / 2), dotHue = mood == .idle ? RGB(0.58, 0.64, 0.72) : hue
            if active {
                c.drawRadialGradient(Paint.gradient([(dotHue.cg(0.55), 0), (dotHue.cg(0), 1)]), startCenter: dotC, startRadius: 0, endCenter: dotC, endRadius: 9, options: [])
            }
            c.setFillColor(dotHue.cg(0.95)); c.fillEllipse(in: CGRect(x: dotC.x - 3, y: dotC.y - 3, width: 6, height: 6))

            let label = CTLineCreateWithAttributedString(NSAttributedString(string: "Axon", attributes: [.font: NSFont.systemFont(ofSize: 11, weight: .medium), .foregroundColor: NSColor(white: 1, alpha: 0.72)]))
            c.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
            c.textPosition = CGPoint(x: -7, y: h / 2 + 3.8)
            CTLineDraw(label, c)
            return c.makeImage().map { ($0, box) }
        }

        // Active state: dark concave hourglass neck + two delicate outer curved filaments directly above the card
        guard let p0 = first else { return nil }
        let topY = max(4, p0.rect.minY + 3), cx = p0.rect.midX, alpha = min(1, p0.alpha * max(0.15, p0.grown))
        let outerSpan = min(max(p0.rect.width * 0.38, 96), 124)
        let box = CGRect(x: cx - outerSpan - 16, y: 0, width: (outerSpan + 16) * 2, height: topY + 10)
        let pw = Int(box.width * scale), ph = Int(box.height * scale)
        guard pw > 0, ph > 0, let c = CGContext(data: nil, width: pw, height: ph, bitsPerComponent: 8, bytesPerRow: 0, space: Paint.space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        c.translateBy(x: 0, y: CGFloat(ph)); c.scaleBy(x: scale, y: -scale)
        c.translateBy(x: -box.minX, y: -box.minY)
        c.setAlpha(alpha)

        let neckHalfTop: CGFloat = 62, neckHalfMid: CGFloat = 34, neckHalfBot: CGFloat = 52
        let neckPath = CGMutablePath()
        neckPath.move(to: CGPoint(x: cx - neckHalfTop, y: 0))
        neckPath.addCurve(to: CGPoint(x: cx - neckHalfBot, y: topY), control1: CGPoint(x: cx - 42, y: 0), control2: CGPoint(x: cx - neckHalfMid, y: topY * 0.78))
        neckPath.addLine(to: CGPoint(x: cx + neckHalfBot, y: topY))
        neckPath.addCurve(to: CGPoint(x: cx + neckHalfTop, y: 0), control1: CGPoint(x: cx + neckHalfMid, y: topY * 0.78), control2: CGPoint(x: cx + 42, y: 0))
        neckPath.closeSubpath()

        c.saveGState(); c.addPath(neckPath); c.clip()
        c.drawLinearGradient(
            Paint.gradient([(RGB(0.043, 0.055, 0.086).cg(0.96), 0), (RGB(0.067, 0.082, 0.125).cg(0.90), 1)]),
            start: CGPoint(x: cx, y: 0), end: CGPoint(x: cx, y: topY), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        c.restoreGState()

        // Specular & mood-tinted edge highlights along the concave neck
        for s in [-1.0, 1.0] {
            let rim = CGMutablePath()
            rim.move(to: CGPoint(x: cx + s * neckHalfTop, y: 0))
            rim.addCurve(to: CGPoint(x: cx + s * neckHalfBot, y: topY), control1: CGPoint(x: cx + s * 42, y: 0), control2: CGPoint(x: cx + s * neckHalfMid, y: topY * 0.78))
            c.saveGState()
            c.addPath(rim); c.setLineWidth(1.3); c.setLineCap(.round); c.replacePathWithStrokedPath(); c.clip()
            c.drawLinearGradient(
                Paint.gradient([(RGB.white.cg(0.28), 0), ((active ? hue : RGB.white).cg(active ? 0.65 : 0.24), 0.55), (RGB.white.cg(0.18), 1)]),
                start: CGPoint(x: cx, y: 0), end: CGPoint(x: cx, y: topY), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
            c.restoreGState()

            // Delicate outer side filament matching prototype Variant 1
            let fil = CGMutablePath()
            fil.move(to: CGPoint(x: cx + s * outerSpan, y: 0))
            fil.addCurve(
                to: CGPoint(x: cx + s * (outerSpan - 40), y: topY - 2),
                control1: CGPoint(x: cx + s * (outerSpan - 18), y: 2),
                control2: CGPoint(x: cx + s * (outerSpan - 24), y: topY * 0.65))
            c.saveGState()
            c.addPath(fil); c.setLineWidth(1.15); c.setLineCap(.round); c.setStrokeColor(RGB.white.cg(0.22)); c.strokePath()
            c.restoreGState()
        }

        return c.makeImage().map { ($0, box) }
    }

    private func swap(_ holder: inout CALayer, for new: CALayer, fade: Double) {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        let old = holder, next = CALayer()
        next.position = old.position; next.addSublayer(new)
        layer!.insertSublayer(next, above: old)
        holder = next
        if fade == 0 {
            old.removeFromSuperlayer()
        } else {
            for (l, from, to) in [(next, 0.0, 1.0), (old, Double(old.presentation()?.opacity ?? 1), 0)] {
                let a = CABasicAnimation(keyPath: "opacity")
                a.fromValue = from; a.toValue = to; a.duration = fade
                l.opacity = Float(to); l.add(a, forKey: "fade")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + fade + 0.05) { old.removeFromSuperlayer() }
        }
        CATransaction.commit()
    }

    private static var sprites: [String: CGImage] = [:]
    private static func sprite(_ name: String, _ side: Double, _ draw: (CGContext) -> Void) -> CGImage? {
        if let i = sprites[name] { return i }
        let c = CGContext(data: nil, width: Int(side * 3), height: Int(side * 3), bitsPerComponent: 8, bytesPerRow: 0, space: Paint.space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        if let c { c.translateBy(x: 0, y: side * 3); c.scaleBy(x: 3, y: -3); draw(c) }
        sprites[name] = c?.makeImage()
        return sprites[name]
    }
    private static func core(_ s: Scene, _ mood: Mood, still: Bool) -> CALayer? {
        guard let n = s.nucleus(mood) else { return nil }
        let l = CALayer(), side = n.reach * 2
        l.contents = sprite("nucleus \(n.hue) \(n.radius)", side) { Paint.nucleus(CGPoint(x: side / 2, y: side / 2), n.radius, reach: n.reach, n.hue, in: $0) }
        l.bounds = CGRect(x: 0, y: 0, width: side, height: side); l.position = n.at
        if !still, mood != .error { // it breathes
            let a = CABasicAnimation(keyPath: "opacity")
            a.fromValue = 1; a.toValue = 0.72; a.duration = mood == .confirming ? 1.4 : 0.9; a.autoreverses = true; a.repeatCount = .infinity
            a.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut); a.preferredFrameRateRange = CAFrameRateRange(minimum: 10, maximum: 30, preferred: 15)
            l.add(a, forKey: "breathe")
        }
        return l
    }
    private static func particle(_ p: Particle, still: Bool) -> CALayer {
        let dot = CALayer(), size = 16 * p.size / 1.25
        dot.contents = sprite("particle \(p.hue)", 18) { Paint.spark(CGPoint(x: 9, y: 9), 1.25, p.hue, 1, $0) }
        dot.bounds = CGRect(x: 0, y: 0, width: size, height: size)
        if still { dot.position = p.position(0.2 + 0.6 * p.shift); return dot }
        dot.opacity = 0
        let steps = 24, us = (0...steps).map { Double($0) / Double(steps) }
        let go = CAKeyframeAnimation(keyPath: "position"), shine = CAKeyframeAnimation(keyPath: "opacity")
        go.values = us.map { NSValue(point: p.position($0)) }; go.calculationMode = .linear
        shine.values = us.map { Particle.shine($0) }
        let both = CAAnimationGroup()
        both.animations = [go, shine]; both.duration = p.period; both.repeatCount = .infinity; both.timeOffset = p.period * p.shift
        both.beginTime = 0.001 // all count from the same moment, so a light that is put on a new path goes on from where it was
        // 30 frames a second are enough for slow lights, and cost half as much.
        both.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 30)
        dot.add(both, forKey: "run")
        let tail = CAReplicatorLayer()
        tail.instanceCount = Particle.tail; tail.instanceDelay = p.period * p.gap; tail.instanceAlphaOffset = -0.8 / Float(Particle.tail)
        tail.addSublayer(dot)
        return tail
    }
}
