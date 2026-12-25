import AppKit

/// The same cell as in the overlay, drawn as the app icon and, much simpler, as the menu bar icon.
enum Icons {
    // MARK: Menu bar

    static let barSize = CGSize(width: 22, height: 18)
    /// Seven arms. The outline runs from tip to tip in one curve past the cell body, so every arm tapers softly out of it.
    private static let arms: [(angle: Double, length: Double, bend: Double)] = (0..<7).map { i in
        let a = -1.5 + Double(i) * 2 * .pi / 7, bend = [0.3, 0.26, 0.3, 0.3, 0.3, 0.28, 0.26][i]
        return (a, min(9.8, 8.1 / abs(sin(a + bend))), bend)
    }
    private static func on(_ i: Int, _ k: Double) -> CGPoint {
        let a = arms[i % 7], t = a.angle + a.bend * k * k
        return CGPoint(x: cos(t) * a.length * k, y: sin(t) * a.length * k)
    }
    private static let bar: CGPath = {
        let p = CGMutablePath()
        p.move(to: on(0, 1))
        for i in 0..<7 {
            let a = arms[i], b = arms[(i + 1) % 7], near = 1.5
            // Both handles point at the body, which makes the web between two arms round.
            p.addCurve(
                to: on(i + 1, 1), control1: CGPoint(x: cos(a.angle + 0.3) * near, y: sin(a.angle + 0.3) * near), control2: CGPoint(x: cos(b.angle - 0.3) * near, y: sin(b.angle - 0.3) * near))
        }
        p.closeSubpath()
        // A few soft forks make it a nerve cell and not a star.
        let forks = CGMutablePath()
        for i in [1, 3, 5, 6] {
            let s = on(i, 0.62), a = arms[i].angle, side = -1.0, l = 2.9
            forks.move(to: on(i, 0.4))
            forks.addQuadCurve(to: CGPoint(x: s.x + cos(a + side * 0.72) * l, y: s.y + sin(a + side * 0.72) * l), control: s)
        }
        return p.union(p.copy(strokingWithWidth: 1, lineCap: .round, lineJoin: .round, miterLimit: 1), using: .winding)
            .union(forks.copy(strokingWithWidth: 0.95, lineCap: .round, lineJoin: .round, miterLimit: 1), using: .winding)
    }()

    /// Idle and muted are template images, so macOS colors them like the other icons. Every state also has its own shape.
    static func menuBar(_ mood: Mood) -> NSImage {
        let image = NSImage(size: barSize, flipped: true) { _ in
            guard let c = NSGraphicsContext.current?.cgContext else { return false }
            draw(mood, light: NSAppearance.currentDrawing().bestMatch(from: [.aqua, .darkAqua]) == .aqua, in: c)
            return true
        }
        image.isTemplate = mood == .idle || mood == .stopped
        image.accessibilityDescription = "Axon: \(mood.rawValue)"
        return image
    }
    static func hue(_ m: Mood) -> RGB {
        switch m {
        case .idle: .glass
        case .listening, .dictating: .cyan
        case .thinking: .violet
        case .acting: .green
        case .confirming: .amber
        case .error, .recording: .red
        case .stopped: .gray
        }
    }
    static func draw(_ mood: Mood, light: Bool, in c: CGContext) {
        let template = mood == .idle || mood == .stopped
        // Bright colors disappear on a light menu bar, so there they turn deeper.
        let hue = template ? RGB(0, 0, 0) : light ? hue(mood).mix(.night, mood == .thinking ? 0.12 : 0.38) : hue(mood).mix(.white, mood == .thinking ? 0.24 : 0.05)
        let core = light ? RGB.white : hue.mix(.white, 0.88)
        c.saveGState(); c.translateBy(x: barSize.width / 2, y: barSize.height / 2)
        c.beginTransparencyLayer(auxiliaryInfo: nil)
        c.saveGState(); c.addPath(bar); c.clip()
        // Lit from the nucleus.
        c.drawRadialGradient(
            Paint.gradient([(hue.mix(.white, template || light ? 0 : 0.35).cg(), 0), (hue.cg(), 1)]), startCenter: .zero, startRadius: 1, endCenter: .zero, endRadius: 6,
            options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        c.restoreGState()
        func dot(_ p: CGPoint, _ r: Double, _ color: RGB) { c.setFillColor(color.cg()); c.fillEllipse(in: CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r)) }
        func hole(_ p: CGPoint, _ r: Double) { c.setBlendMode(.clear); dot(p, r, .white); c.setBlendMode(.normal) }
        switch mood {
        case .idle: hole(.zero, 1.45)
        case .stopped: // struck through
            for (w, m) in [(3.6, CGBlendMode.clear), (1.4, .normal)] {
                c.setLineCap(.round); c.setBlendMode(m); c.setStrokeColor(hue.cg()); c.setLineWidth(w)
                c.move(to: CGPoint(x: -7.2, y: -7.2)); c.addLine(to: CGPoint(x: 7.2, y: 7.2)); c.strokePath()
            }
        case .listening: hole(.zero, 2.9); dot(.zero, 2, light ? hue : core) // a wide open nucleus
        case .thinking: for i in [0, 2, 4, 5] { dot(on(i, 0.64), 1.55, hue); dot(on(i, 0.64), 0.85, core) }; dot(.zero, 1.35, core) // lights on the way
        case .acting: for i in [1, 2, 4, 6] { dot(on(i, min(0.93, 7.1 / max(0.1, abs(on(i, 1).y)))), 1.7, hue) }; dot(.zero, 1.35, core) // lights that have arrived
        case .recording: dot(.zero, 3.2, hue)
        case .dictating, .confirming, .error: badge(mood == .dictating ? "I" : mood == .confirming ? "?" : "!", hue, c)
        }
        c.endTransparencyLayer(); c.restoreGState()
    }
    private static func badge(_ s: String, _ hue: RGB, _ c: CGContext) {
        c.setFillColor(hue.cg()); c.fillEllipse(in: CGRect(x: -5.2, y: -5.2, width: 10.4, height: 10.4))
        let font = s == "I" ? NSFont(name: "Menlo-Bold", size: 8.5) ?? .boldSystemFont(ofSize: 8.5) : NSFont.systemFont(ofSize: 9, weight: .heavy)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: NSColor.black])),
            b = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        c.setBlendMode(.clear)
        c.textMatrix = CGAffineTransform(scaleX: 1, y: -1); c.textPosition = CGPoint(x: -b.midX, y: b.midY); CTLineDraw(line, c)
        c.setBlendMode(.normal)
    }

    // MARK: App icon

    /// Draws on a 1024-point square whose y points down.
    static func app(in c: CGContext) {
        let tile = CGRect(x: 100, y: 100, width: 824, height: 824), mid = CGPoint(x: 512, y: 512), k = abs(c.userSpaceToDeviceSpaceTransform.a)
        let all: CGGradientDrawingOptions = [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        func edge(_ inset: CGFloat) -> CGPath { NSBezierPath(roundedRect: tile.insetBy(dx: inset, dy: inset), xRadius: 186 - inset, yRadius: 186 - inset).cgPath }
        c.saveGState()
        c.setShadow(offset: CGSize(width: 0, height: -10 * k), blur: 24 * k, color: CGColor(gray: 0, alpha: 0.4))
        c.addPath(edge(0)); c.setFillColor(RGB(0.06, 0.08, 0.12).cg()); c.fillPath()
        c.restoreGState()
        c.saveGState(); c.addPath(edge(0)); c.clip()
        c.drawLinearGradient(
            Paint.gradient([(RGB(0.27, 0.31, 0.37).cg(), 0), (RGB(0.11, 0.13, 0.19).cg(), 0.4), (RGB(0.04, 0.05, 0.09).cg(), 1)]), start: CGPoint(x: 330, y: 100), end: CGPoint(x: 640, y: 924),
            options: all)
        c.drawRadialGradient(
            Paint.gradient([(RGB.cyan.mix(.indigo, 0.5).cg(0.5), 0), (RGB.indigo.cg(0.17), 0.5), (RGB.indigo.cg(0), 1)]), startCenter: mid, startRadius: 0, endCenter: mid, endRadius: 400, options: [])

        // Ten points of the picture are one point of the overlay, so the glass looks the same in both.
        let box = CGRect(x: -41.2, y: -41.2, width: 82.4, height: 82.4)
        func lay(_ g: Glass, _ alpha: CGFloat) {
            guard let i = g.image(box, max(1, 10 * k * 1.5)) else { return }
            c.saveGState(); c.setAlpha(alpha); c.interpolationQuality = .high
            c.translateBy(x: mid.x, y: mid.y); c.scaleBy(x: 1, y: -1); c.draw(i, in: CGRect(x: -412, y: -412, width: 824, height: 824))
            c.restoreGState()
        }
        lay(behind, 0.4)
        let (glass, nodes) = neuron
        lay(glass, 1)
        c.saveGState(); c.translateBy(x: mid.x, y: mid.y); c.setBlendMode(.plusLighter)
        for n in nodes { Paint.spark(CGPoint(x: n.at.x * 10, y: n.at.y * 10), 8.5, n.hue, 1, c) }
        c.restoreGState()
        core(mid, c)

        // The pane in front: bright where its edge bends, with a reflection from above.
        func ring(_ inset: CGFloat, _ width: CGFloat, _ top: Double, _ low: Double) {
            c.saveGState(); c.addPath(edge(inset)); c.setLineWidth(width); c.replacePathWithStrokedPath(); c.clip()
            c.drawLinearGradient(
                Paint.gradient([(RGB.white.cg(top), 0), (RGB.white.cg(low), 0.5), (RGB.white.cg(top * 0.75), 1)]), start: CGPoint(x: 260, y: 100), end: CGPoint(x: 760, y: 924), options: all)
            c.restoreGState()
        }
        for i in 0..<9 { ring(4 + CGFloat(i) * 3.6, 4, 0.24 * pow(1 - Double(i) / 9, 1.6), 0.07 * (1 - Double(i) / 9)) }
        ring(2.5, 5, 0.85, 0.25); ring(37, 2.5, 0.32, 0.06)
        c.addPath(edge(38)); c.clip()
        c.drawLinearGradient(
            Paint.gradient([(RGB.white.cg(0.26), 0), (RGB.white.cg(0.07), 0.3), (RGB.white.cg(0), 1)]), start: CGPoint(x: 400, y: 138), end: CGPoint(x: 440, y: 330),
            options: [.drawsBeforeStartLocation])
        c.restoreGState()
    }
    /// A tendril in long curves that splits twice.
    private static func arm(_ a: Double, from: Double, length: Double, radius: Double, curl: Double, seed: Int, depth: Int = 2) -> [Thread] {
        var dice = Dice(seed), out: [Thread] = []
        func grow(_ p: CGPoint, _ a: Double, _ length: Double, _ curl: Double, _ r0: Double, _ r1: Double, _ depth: Int, _ main: Bool) {
            let n = 26
            var pts = [p], at = p, aims = [a]
            for i in 1...n {
                let k = Double(i) / Double(n), aim = a + curl * sin(k * 4.2) * (0.4 + k)
                at = CGPoint(x: at.x + cos(aim) * length / Double(n), y: at.y + sin(aim) * length / Double(n)); pts.append(at); aims.append(aim)
            }
            // The tip swells a little, like the feet of a real nerve ending.
            let radii = (0...n).map { i in
                let k = Double(i) / Double(n); return r1 + (r0 - r1) * pow(1 - k, 1.7) + (depth > 0 ? 0.3 : 0.22) * exp(-pow((1 - k) * length / 1.6, 2))
            }
            out.append(Thread(points: pts, radii: radii, main: main))
            guard depth > 0 else { return }
            for (j, i) in (depth == 2 ? [11, 17] : [12]).enumerated() {
                let side = (j == 0 ? 1.0 : -1) * (curl > 0 ? -1 : 1), left = 1 - Double(i) / Double(n)
                grow(pts[i], aims[i] + side * dice.roll(0.55, 0.75), length * left * dice.roll(0.85, 1.05), side * -0.3, radii[i] * 0.8, 0.42, depth - 1, false)
            }
        }
        grow(CGPoint(x: cos(a) * from, y: sin(a) * from), a, length, curl, radius, 0.6, depth, true)
        return out
    }
    private static let angles = [-108.0, -58, -12, 33, 77, 122, 168, 213]
    private static let neuron: (Glass, [(at: CGPoint, hue: RGB)]) = {
        var g = Glass(edge: false, smooth: 0.28), nodes: [(at: CGPoint, hue: RGB)] = []
        g.cell = CGSize(width: 19, height: 9.5); g.web = 10
        for (i, a) in angles.enumerated() {
            let corner = abs(sin(2 * a * .pi / 180)) // there is more room toward the corners
            let t = arm(a * .pi / 180, from: 6, length: 29 + 7.5 * corner, radius: 3.5, curl: (i % 2 == 0 ? 1 : -1) * 0.24, seed: 400 + i * 3)
            g.threads += t
            // Lights sit where the glass forks or ends.
            if i % 2 == 1 { nodes.append((t[0].points[17], i % 4 == 1 ? .violet : .cyan)) } else { nodes.append((t[1].points.last!, i % 4 == 0 ? .cyan : .violet)) }
        }
        g.lamps = [(.zero, RGB.cyan.mix(.indigo, 0.3), 8, 0.95), (CGPoint(x: 5, y: 5), .violet, 7, 0.7), (CGPoint(x: -5, y: -4), .cyan, 7, 0.5)] + nodes.map { ($0.at, $0.hue, 2.6, 0.9) }
        return (g, nodes)
    }()
    /// Thinner tendrils and bubbles farther back give the tile its depth.
    private static let behind: Glass = {
        var g = Glass(edge: false, smooth: 0.28)
        for i in 0..<8 { g.threads += arm((angles[i] + 23) * .pi / 180, from: 15.5, length: 20 + Double(i * 5 % 8), radius: 1.1, curl: i % 2 == 0 ? -0.3 : 0.3, seed: 700 + i, depth: 1) }
        var dice = Dice(91)
        for _ in 0..<13 {
            let a = dice.roll(0, 6.28), d = dice.roll(17, 34), p = CGPoint(x: cos(a) * d, y: sin(a) * d), r = dice.roll(0.5, 1.6)
            g.threads.append(Thread(points: [p, CGPoint(x: p.x + 0.01, y: p.y)], radii: [r, r]))
        }
        return g
    }()
    /// The nucleus is a bead with its own light.
    private static func core(_ m: CGPoint, _ c: CGContext) {
        let r = 62.0, bead = CGRect(x: m.x - r, y: m.y - r, width: 2 * r, height: 2 * r)
        c.saveGState(); c.setBlendMode(.plusLighter)
        c.drawRadialGradient(
            Paint.gradient([(RGB.cyan.cg(0.55), 0), (RGB.cyan.mix(.indigo, 0.5).cg(0.2), 0.45), (RGB.indigo.cg(0), 1)]), startCenter: m, startRadius: 24, endCenter: m, endRadius: 190, options: [])
        c.restoreGState()
        func at(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: m.x + x * r, y: m.y + y * r) }
        c.saveGState(); c.addEllipse(in: bead); c.clip()
        c.drawLinearGradient(
            Paint.gradient([(RGB.cyan.mix(.white, 0.5).cg(), 0), (RGB.cyan.mix(.indigo, 0.25).cg(), 0.5), (RGB.violet.mix(.white, 0.15).cg(), 1)]), start: at(-0.7, -0.8), end: at(0.6, 0.9),
            options: [])
        c.drawRadialGradient(Paint.gradient([(RGB.night.cg(0), 0), (RGB.night.cg(0), 0.72), (RGB.indigo.cg(0.45), 1)]), startCenter: m, startRadius: 0, endCenter: m, endRadius: r, options: [])
        for (x, y, s, a) in [(0.0, 0.0, 0.95, 0.95), (-0.34, -0.42, 0.42, 0.95), (0.42, 0.56, 0.3, 0.55)] {
            c.drawRadialGradient(
                Paint.gradient([(RGB.white.cg(a), 0), (RGB.white.cg(a * 0.3), 0.4), (RGB.white.cg(0), 1)]), startCenter: at(x, y), startRadius: 0, endCenter: at(x, y), endRadius: r * s, options: [])
        }
        c.restoreGState()
        c.addEllipse(in: bead.insetBy(dx: 1.5, dy: 1.5)); c.setLineWidth(3); c.setStrokeColor(RGB.white.cg(0.55)); c.strokePath()
    }
}
