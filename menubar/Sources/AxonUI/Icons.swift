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

    /// Draws the minimalist "Liquid A" monogram on a 1024-point square whose y points down.
    static func app(in c: CGContext) {
        let tile = CGRect(x: 100, y: 100, width: 824, height: 824), k = abs(c.userSpaceToDeviceSpaceTransform.a)
        let all: CGGradientDrawingOptions = [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        func edge(_ inset: CGFloat) -> CGPath { NSBezierPath(roundedRect: tile.insetBy(dx: inset, dy: inset), xRadius: 186 - inset, yRadius: 186 - inset).cgPath }

        // Drop shadow
        c.saveGState()
        c.setShadow(offset: CGSize(width: 0, height: -10 * k), blur: 24 * k, color: CGColor(gray: 0, alpha: 0.42))
        c.addPath(edge(0)); c.setFillColor(RGB(0.05, 0.07, 0.12).cg()); c.fillPath()
        c.restoreGState()

        // Deep obsidian-indigo squircle with ambient cyan/violet glow and subtle top sheen
        c.saveGState(); c.addPath(edge(0)); c.clip()
        c.drawLinearGradient(
            Paint.gradient([(RGB(0.114, 0.141, 0.212).cg(), 0), (RGB(0.059, 0.075, 0.125).cg(), 0.48), (RGB(0.031, 0.039, 0.071).cg(), 1)]),
            start: CGPoint(x: 264, y: 100), end: CGPoint(x: 760, y: 924), options: all)
        c.drawRadialGradient(
            Paint.gradient([(RGB(0.22, 0.74, 0.97).cg(0.24), 0), (RGB(0.55, 0.36, 0.96).cg(0.11), 0.55), (RGB(0.03, 0.04, 0.07).cg(0), 1)]),
            startCenter: CGPoint(x: 512, y: 480), startRadius: 0, endCenter: CGPoint(x: 512, y: 480), endRadius: 460, options: [])
        c.saveGState()
        c.setFillColor(RGB.white.cg(0.06))
        c.fillEllipse(in: CGRect(x: 116, y: 12, width: 792, height: 260))
        c.restoreGState()

        // Soft aura glow behind the Liquid A core
        let orbCenter = CGPoint(x: 512, y: 604)
        c.saveGState(); c.setBlendMode(.plusLighter)
        c.drawRadialGradient(
            Paint.gradient([(RGB(0.22, 0.74, 0.97).cg(0.58), 0), (RGB(0.55, 0.36, 0.96).cg(0.24), 0.5), (RGB(0.55, 0.36, 0.96).cg(0), 1)]),
            startCenter: orbCenter, startRadius: 0, endCenter: orbCenter, endRadius: 290, options: [])
        c.restoreGState()

        // Continuous curved glass arch forming "A"
        let arch = CGMutablePath()
        arch.move(to: CGPoint(x: 318, y: 746))
        arch.addCurve(to: CGPoint(x: 512, y: 266), control1: CGPoint(x: 378, y: 514), control2: CGPoint(x: 438, y: 304))
        arch.addCurve(to: CGPoint(x: 706, y: 746), control1: CGPoint(x: 586, y: 304), control2: CGPoint(x: 646, y: 514))

        c.saveGState()
        c.addPath(arch)
        c.setLineWidth(68); c.setLineCap(.round); c.setLineJoin(.round)
        c.replacePathWithStrokedPath(); c.clip()
        c.drawLinearGradient(
            Paint.gradient([(RGB.white.cg(0.94), 0), (RGB(0.49, 0.83, 0.99).cg(0.76), 0.5), (RGB(0.65, 0.55, 0.98).cg(0.82), 1)]),
            start: CGPoint(x: 300, y: 240), end: CGPoint(x: 724, y: 770), options: all)
        c.restoreGState()

        // Inner specular glass highlight along the arch
        let sheen = CGMutablePath()
        sheen.move(to: CGPoint(x: 332, y: 724))
        sheen.addCurve(to: CGPoint(x: 512, y: 284), control1: CGPoint(x: 388, y: 514), control2: CGPoint(x: 444, y: 320))
        sheen.addCurve(to: CGPoint(x: 692, y: 724), control1: CGPoint(x: 580, y: 320), control2: CGPoint(x: 636, y: 514))
        c.saveGState()
        c.addPath(sheen)
        c.setLineWidth(11); c.setLineCap(.round); c.setStrokeColor(RGB.white.cg(0.42))
        c.strokePath()
        c.restoreGState()

        // Floating luminous core orb (the A's crossbar)
        let r = 78.0, orb = CGRect(x: orbCenter.x - r, y: orbCenter.y - r, width: 2 * r, height: 2 * r)
        c.saveGState(); c.addEllipse(in: orb); c.clip()
        c.drawLinearGradient(
            Paint.gradient([(RGB(0.88, 0.95, 1.0).cg(), 0), (RGB(0.22, 0.74, 0.97).cg(), 0.38), (RGB(0.55, 0.36, 0.96).cg(), 1)]),
            start: CGPoint(x: orbCenter.x - r * 0.6, y: orbCenter.y - r * 0.7), end: CGPoint(x: orbCenter.x + r * 0.6, y: orbCenter.y + r * 0.7), options: all)
        let hl = CGPoint(x: orbCenter.x - r * 0.32, y: orbCenter.y - r * 0.34)
        c.drawRadialGradient(
            Paint.gradient([(RGB.white.cg(0.85), 0), (RGB.white.cg(0.22), 0.5), (RGB.white.cg(0), 1)]),
            startCenter: hl, startRadius: 0, endCenter: hl, endRadius: r * 0.44, options: [])
        c.restoreGState()

        // Crisp subtle glass border rim around the squircle
        c.saveGState(); c.addPath(edge(4)); c.setLineWidth(7); c.replacePathWithStrokedPath(); c.clip()
        c.drawLinearGradient(
            Paint.gradient([(RGB.white.cg(0.42), 0), (RGB.white.cg(0.08), 0.45), (RGB.white.cg(0.22), 1)]),
            start: CGPoint(x: 260, y: 100), end: CGPoint(x: 760, y: 924), options: all)
        c.restoreGState()

        c.restoreGState()
    }
}
