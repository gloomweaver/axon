import AppKit

/// The Liquid Tether mark — drawn as the app icon and, distilled to a crisp silhouette, as the menu bar icon.
enum Icons {
    // MARK: Menu bar

    static let barSize = CGSize(width: 22, height: 18)

    /// Symmetric tethered liquid droplet hanging from the top edge, centered at (0, 0) inside a 22x18 canvas.
    private static let bar: CGPath = {
        let p = CGMutablePath()
        // Smooth hourglass neck flowing from top edge (y = -8) into a rounded drop centered around (0, 1.8)
        p.move(to: CGPoint(x: -7.2, y: -8.0))
        p.addCurve(to: CGPoint(x: -3.2, y: -2.2), control1: CGPoint(x: -4.2, y: -8.0), control2: CGPoint(x: -2.6, y: -4.6))
        p.addCurve(to: CGPoint(x: -5.5, y: 2.2), control1: CGPoint(x: -4.8, y: -1.1), control2: CGPoint(x: -5.7, y: 0.4))
        p.addCurve(to: CGPoint(x: 0.0, y: 7.4), control1: CGPoint(x: -5.2, y: 5.4), control2: CGPoint(x: -2.9, y: 7.4))
        p.addCurve(to: CGPoint(x: 5.5, y: 2.2), control1: CGPoint(x: 2.9, y: 7.4), control2: CGPoint(x: 5.2, y: 5.4))
        p.addCurve(to: CGPoint(x: 3.2, y: -2.2), control1: CGPoint(x: 5.7, y: 0.4), control2: CGPoint(x: 4.8, y: -1.1))
        p.addCurve(to: CGPoint(x: 7.2, y: -8.0), control1: CGPoint(x: 2.6, y: -4.6), control2: CGPoint(x: 4.2, y: -8.0))
        p.closeSubpath()
        return p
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
        let center = CGPoint(x: 0, y: 1.8)
        c.saveGState(); c.translateBy(x: barSize.width / 2, y: barSize.height / 2)
        c.beginTransparencyLayer(auxiliaryInfo: nil)
        c.saveGState(); c.addPath(bar); c.clip()
        // Lit from the drop core.
        c.drawRadialGradient(
            Paint.gradient([(hue.mix(.white, template || light ? 0 : 0.32).cg(), 0), (hue.cg(), 1)]),
            startCenter: center, startRadius: 1, endCenter: center, endRadius: 8,
            options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        c.restoreGState()

        func dot(_ p: CGPoint, _ r: Double, _ color: RGB) { c.setFillColor(color.cg()); c.fillEllipse(in: CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r)) }
        func hole(_ p: CGPoint, _ r: Double) { c.setBlendMode(.clear); dot(p, r, .white); c.setBlendMode(.normal) }

        switch mood {
        case .idle:
            hole(center, 2.2)
        case .stopped:
            hole(center, 2.2)
            for (w, m) in [(3.4, CGBlendMode.clear), (1.4, .normal)] {
                c.setLineCap(.round); c.setBlendMode(m); c.setStrokeColor(hue.cg()); c.setLineWidth(w)
                c.move(to: CGPoint(x: -7.2, y: -6.8)); c.addLine(to: CGPoint(x: 7.2, y: 7.2)); c.strokePath()
            }
        case .listening:
            hole(center, 3.5); dot(center, 1.9, light ? hue : core)
        case .thinking:
            hole(center, 1.5)
            dot(CGPoint(x: -8.2, y: 1.8), 1.5, hue); dot(CGPoint(x: 8.2, y: 1.8), 1.5, hue)
        case .acting:
            hole(center, 1.5)
            for p in [CGPoint(x: -7.4, y: 5.8), CGPoint(x: 7.4, y: 5.8), CGPoint(x: -8.6, y: -2.0), CGPoint(x: 8.6, y: -2.0)] {
                dot(p, 1.35, hue)
            }
        case .recording:
            dot(center, 3.2, hue)
        case .dictating, .confirming, .error:
            badge(mood == .dictating ? "I" : mood == .confirming ? "?" : "!", at: center, hue, c)
        }
        c.endTransparencyLayer(); c.restoreGState()
    }
    private static func badge(_ s: String, at center: CGPoint, _ hue: RGB, _ c: CGContext) {
        c.setFillColor(hue.cg()); c.fillEllipse(in: CGRect(x: center.x - 5.0, y: center.y - 5.0, width: 10.0, height: 10.0))
        let font = s == "I" ? NSFont(name: "Menlo-Bold", size: 8.0) ?? .boldSystemFont(ofSize: 8.0) : NSFont.systemFont(ofSize: 8.5, weight: .heavy)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: NSColor.black])),
            b = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        c.setBlendMode(.clear)
        c.textMatrix = CGAffineTransform(scaleX: 1, y: -1); c.textPosition = CGPoint(x: center.x - b.midX, y: center.y + b.midY); CTLineDraw(line, c)
        c.setBlendMode(.normal)
    }

    // MARK: App icon

    /// Draws the minimalist "Liquid Tether" icon on a 1024-point square whose y points down.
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
            startCenter: CGPoint(x: 512, y: 500), startRadius: 0, endCenter: CGPoint(x: 512, y: 500), endRadius: 460, options: [])
        c.saveGState()
        c.setFillColor(RGB.white.cg(0.06))
        c.fillEllipse(in: CGRect(x: 116, y: 12, width: 792, height: 260))
        c.restoreGState()

        // Soft cyan-violet aura behind the tethered drop
        let orbCenter = CGPoint(x: 512, y: 576)
        c.saveGState(); c.setBlendMode(.plusLighter)
        c.drawRadialGradient(
            Paint.gradient([(RGB(0.22, 0.74, 0.97).cg(0.60), 0), (RGB(0.55, 0.36, 0.96).cg(0.24), 0.5), (RGB(0.55, 0.36, 0.96).cg(0), 1)]),
            startCenter: orbCenter, startRadius: 0, endCenter: orbCenter, endRadius: 310, options: [])
        c.restoreGState()

        // Symmetric liquid-glass tether flowing from the top edge into the central drop
        let drop = CGMutablePath()
        drop.move(to: CGPoint(x: 268, y: 100))
        drop.addCurve(to: CGPoint(x: 414, y: 422), control1: CGPoint(x: 400, y: 100), control2: CGPoint(x: 452, y: 282))
        drop.addCurve(to: CGPoint(x: 340, y: 612), control1: CGPoint(x: 356, y: 466), control2: CGPoint(x: 326, y: 530))
        drop.addCurve(to: CGPoint(x: 512, y: 768), control1: CGPoint(x: 362, y: 716), control2: CGPoint(x: 438, y: 768))
        drop.addCurve(to: CGPoint(x: 684, y: 612), control1: CGPoint(x: 586, y: 768), control2: CGPoint(x: 662, y: 716))
        drop.addCurve(to: CGPoint(x: 610, y: 422), control1: CGPoint(x: 698, y: 530), control2: CGPoint(x: 668, y: 466))
        drop.addCurve(to: CGPoint(x: 756, y: 100), control1: CGPoint(x: 572, y: 282), control2: CGPoint(x: 624, y: 100))
        drop.closeSubpath()

        c.saveGState()
        c.addPath(drop)
        c.setFillColor(RGB.white.cg(0.08))
        c.fillPath()
        c.restoreGState()

        c.saveGState()
        c.addPath(drop)
        c.setLineWidth(14); c.setLineJoin(.round)
        c.replacePathWithStrokedPath(); c.clip()
        c.drawLinearGradient(
            Paint.gradient([(RGB.white.cg(0.90), 0), (RGB(0.49, 0.83, 0.99).cg(0.72), 0.5), (RGB(0.65, 0.55, 0.98).cg(0.78), 1)]),
            start: CGPoint(x: 280, y: 100), end: CGPoint(x: 744, y: 780), options: all)
        c.restoreGState()

        // Fine curved side filaments
        for s in [-1.0, 1.0] {
            let f = CGMutablePath()
            f.move(to: CGPoint(x: 512 + s * 302, y: 100))
            f.addCurve(to: CGPoint(x: 512 + s * 154, y: 416), control1: CGPoint(x: 512 + s * 236, y: 168), control2: CGPoint(x: 512 + s * 206, y: 292))
            c.saveGState()
            c.addPath(f)
            c.setLineWidth(7); c.setLineCap(.round); c.setStrokeColor(RGB.white.cg(0.22))
            c.strokePath()
            c.restoreGState()
        }

        // Glowing core orb inside the liquid drop
        let r = 104.0, orb = CGRect(x: orbCenter.x - r, y: orbCenter.y - r, width: 2 * r, height: 2 * r)
        c.saveGState(); c.addEllipse(in: orb); c.clip()
        c.drawLinearGradient(
            Paint.gradient([(RGB(0.88, 0.95, 1.0).cg(), 0), (RGB(0.22, 0.74, 0.97).cg(), 0.38), (RGB(0.55, 0.36, 0.96).cg(), 1)]),
            start: CGPoint(x: orbCenter.x - r * 0.6, y: orbCenter.y - r * 0.7), end: CGPoint(x: orbCenter.x + r * 0.6, y: orbCenter.y + r * 0.7), options: all)
        let hl = CGPoint(x: orbCenter.x - r * 0.32, y: orbCenter.y - r * 0.34)
        c.drawRadialGradient(
            Paint.gradient([(RGB.white.cg(0.82), 0), (RGB.white.cg(0.22), 0.5), (RGB.white.cg(0), 1)]),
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
