import AxonEngine
import SwiftUI

public typealias Mood = AxonEngine.Status

struct RGB: Equatable {
    var r, g, b: Double
    init(_ r: Double, _ g: Double, _ b: Double) { self.r = r; self.g = g; self.b = b }
    func mix(_ o: RGB, _ k: Double) -> RGB { let k = min(1, max(0, k)); return RGB(r + (o.r - r) * k, g + (o.g - g) * k, b + (o.b - b) * k) }
    func color(_ a: Double = 1) -> Color { Color(.sRGB, red: r, green: g, blue: b, opacity: a) }
    static let white = RGB(1, 1, 1)
}

/// What the mark looks like at one moment. `u` runs along the mark from 0 (dendrites) to 1 (terminals).
struct Pose: Equatable {
    /// Brightness at the dendrites, cell body, three capsules and terminals, from 0 to 1.
    var levels: [Double] = Array(repeating: 1, count: 6)
    static let stops: [Double] = [0.04, 0.165, 0.36, 0.536, 0.713, 0.95]
    var nucleus = 1.0
    /// Position and strength of the travelling signal.
    var signal = 0.0, spark = 0.0
    /// Age of the rings that leave the cell body (or, for a landed signal, the terminals), and their strength.
    var ring = 0.0, ringAlpha = 0.0
    var burst = 0.0, burstAlpha = 0.0
    /// How far the axon sways, and where in the sway it is.
    var sway = 1.0, phase = 0.0
    var glow = 0.6
    var palette = Pose.blue

    static let blue = [RGB(0.02, 0.93, 1), RGB(0.03, 0.66, 1), RGB(0.1, 0.44, 1), RGB(0.3, 0.3, 1)]
    static let green = [RGB(0.35, 1, 0.72), RGB(0.05, 0.88, 0.66), RGB(0, 0.74, 0.7), RGB(0, 0.6, 0.78)]
    static let amber = [RGB(1, 0.84, 0.25), RGB(1, 0.7, 0.12), RGB(1, 0.52, 0.08), RGB(1, 0.36, 0.16)]
    static let red = [RGB(1, 0.5, 0.42), RGB(1, 0.32, 0.36), RGB(0.95, 0.16, 0.34), RGB(0.8, 0.08, 0.38)]
    static let gray = [RGB(0.72, 0.76, 0.82), RGB(0.62, 0.66, 0.73), RGB(0.53, 0.57, 0.65), RGB(0.46, 0.5, 0.58)]

    /// `t` is seconds since the mood began. `still` is for people who turned motion off.
    static func at(_ mood: Mood, _ t: Double, still: Bool = false) -> Pose {
        func wave(_ period: Double, _ shift: Double = 0) -> Double { still ? 1 : 0.5 - 0.5 * cos(2 * .pi * (t / period + shift)) }
        func cycle(_ period: Double) -> Double { still ? 0 : (t / period).truncatingRemainder(dividingBy: 1) }
        func ease(_ x: Double) -> Double { x * x * (3 - 2 * x) }
        var p = Pose()
        p.phase = still ? 0 : t
        if still { p.sway = 0 }
        switch mood {
        case .idle: // at rest: slow breathing and a gentle sway
            let b = 0.5 + 0.2 * wave(4.5)
            p.levels = Array(repeating: b, count: 6); p.nucleus = b; p.glow = 0.25 + 0.2 * wave(4.5); p.phase *= 0.6
        case .listening: // the receiving end wakes up and rings leave the cell body
            p.levels = [0.75 + 0.25 * wave(0.8), 1, 0.35, 0.25, 0.2, 0.2]
            p.nucleus = 0.6 + 0.4 * wave(0.8, 0.5)
            p.ring = cycle(1.5); p.ringAlpha = still ? 0 : 1; p.glow = 0.7 + 0.3 * wave(0.8)
        case .dictating: // words stream from the cell to the terminals without a pause
            p.palette = green
            p.levels = [0.9, 1, 0.8, 0.8, 0.8, 0.55 + 0.45 * wave(0.7)]
            p.signal = cycle(1.1); p.spark = still ? 0 : 0.8; p.glow = 0.75; p.sway *= 1.4
        case .recording: // red, like a camera: the cell glows slowly and nothing is sent
            p.palette = red
            p.levels = [0.5, 1, 0.35, 0.35, 0.35, 0.35]; p.nucleus = 0.4 + 0.6 * wave(1.6); p.glow = 0.5 + 0.5 * wave(1.6); p.sway *= 0.4
        case .thinking: // light wanders between the capsules and does not reach the end
            let at = still ? 1 : 2 * wave(1.8)
            p.levels = [0.35, 0.85] + (0..<3).map { 0.3 + 0.7 * exp(-pow((at - Double($0)) / 0.55, 2)) } + [0.22]
            p.nucleus = 0.5 + 0.5 * wave(0.9); p.glow = 0.65; p.sway *= 0.7
        case .acting: // a signal fires down the axon and bursts at the terminals
            let c = cycle(1.05), run = min(1, c / 0.62)
            p.levels = [0.6, 0.75, 0.65, 0.65, 0.65, 0.6 + 0.4 * max(0, 1 - abs(c - 0.68) / 0.25)]
            p.signal = ease(run); p.spark = still ? 0 : (run < 1 ? 1 : max(0, 1 - (c - 0.62) / 0.12))
            p.burst = max(0, (c - 0.6) / 0.4); p.burstAlpha = c > 0.6 ? 1 : 0
            p.glow = 0.85; p.sway *= 1.2
            if still { p.levels = [0.6, 0.75, 0.8, 0.9, 1, 1] }
        case .confirming: // amber: the signal waits at the last capsule for an answer
            p.palette = amber
            p.levels = [0.85, 1, 1, 1, 0.45 + 0.55 * wave(1), 0.18]
            p.ring = cycle(2); p.ringAlpha = still ? 0 : 0.6; p.glow = 0.6 + 0.4 * wave(1); p.sway *= 0.4
        case .stopped: // grey and motionless
            p.palette = gray; p.levels = Array(repeating: 0.6, count: 6); p.nucleus = 0; p.glow = 0; p.sway = 0
        case .error: // red, two quick blinks, then steady
            p.palette = red
            let b = still || t > 0.8 ? 0.9 : 0.35 + 0.65 * wave(0.4)
            p.levels = Array(repeating: b, count: 6); p.nucleus = b; p.glow = b; p.sway *= 0.3
        }
        return p
    }

    /// Blends two poses, so one state flows into the next.
    func blend(_ o: Pose, _ k: Double) -> Pose {
        guard k < 1 else { return o }
        func l(_ a: Double, _ b: Double) -> Double { a + (b - a) * k }
        var p = o // positions follow the new state; everything that can fade does
        p.levels = zip(levels, o.levels).map(l); p.nucleus = l(nucleus, o.nucleus); p.sway = l(sway, o.sway); p.glow = l(glow, o.glow)
        p.spark = l(0, o.spark); p.ringAlpha = l(0, o.ringAlpha); p.burstAlpha = l(0, o.burstAlpha)
        p.palette = zip(palette, o.palette).map { $0.mix($1, k) }
        return p
    }

    func level(_ u: Double) -> Double {
        let s = Pose.stops
        if u <= s[0] { return levels[0] }
        for i in 1..<s.count where u <= s[i] { let k = (u - s[i - 1]) / (s[i] - s[i - 1]); return levels[i - 1] + (levels[i] - levels[i - 1]) * k }
        return levels[5]
    }
    /// Light from the travelling signal: a sharp front with a longer tail.
    func heat(_ u: Double) -> Double {
        let d = u - signal
        return spark * exp(-pow(d / (d > 0 ? 0.03 : 0.12), 2))
    }
    func hue(_ u: Double) -> RGB {
        let x = min(0.9999, max(0, u)) * Double(palette.count - 1), i = Int(x)
        return palette[i].mix(palette[i + 1], x - Double(i))
    }
    /// Quiet parts turn deeper rather than transparent, so the mark holds its shape on any wallpaper.
    func ink(_ u: Double) -> Color {
        let h = heat(u), b = min(1, level(u) + h), c = hue(u)
        let quiet = c.mix(RGB(0.16, 0.24, 0.42), 0.55)
        return quiet.mix(c, b).mix(.white, h * 0.75).color(0.72 + 0.28 * b)
    }
}

/// The mark on its original 1024-point grid, as shapes that can sway.
struct Mark {
    static let bounds = CGRect(x: 80, y: 372, width: 866, height: 280)
    let pose: Pose

    static func u(_ x: Double) -> Double { (x - bounds.minX) / bounds.width }
    /// A wave runs down the axon. The cell body stays almost still and the ends move most.
    func lift(_ x: Double) -> Double {
        let u = Mark.u(x), free = abs(u - 0.165) * 1.25
        return pose.sway * 15 * free * sin(u * 5.2 - pose.phase * 2.1)
    }
    func warp(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: x, y: y + lift(x)) }
    var soma: CGPoint { warp(223, 512) }

    func line(_ pts: [(Double, Double)]) -> Path { Path { $0.addLines(pts.map { warp($0.0, $0.1) }) } }

    var dendrites: Path {
        var p = Path()
        // Each arm turns slightly around the cell body, out of step with the others.
        let arms: [[[(Double, Double)]]] = [
            [[(196, 468), (170, 425), (131, 413)], [(170, 425), (178, 385)]],
            [[(170, 512), (122, 512), (92, 484)], [(122, 512), (92, 540)]],
            [[(196, 556), (170, 599), (131, 611)], [(170, 599), (178, 639)]],
        ]
        for (i, arm) in arms.enumerated() {
            let a = pose.sway * 0.075 * sin(pose.phase * 1.7 + Double(i) * 2.1), s = soma
            let turn = CGAffineTransform(translationX: s.x, y: s.y).rotated(by: a).translatedBy(x: -s.x, y: -s.y)
            for l in arm { p.addPath(line(l).applying(turn)) }
        }
        return p
    }
    var axon: Path {
        var p = line(stride(from: 274.0, through: 922, by: 12).map { ($0, 512) })
        for y in [428.0, 596.0] {
            p.addPath(
                line(
                    (0...24).map { i in
                        let t = Double(i) / 24, m = 1 - t
                        return (
                            m * m * m * 776 + 3 * m * m * t * 846 + 3 * m * t * t * 846 + t * t * t * 906,
                            m * m * m * 512 + 3 * m * m * t * 512 + 3 * m * t * t * y + t * t * t * y
                        )
                    }))
        }
        return p
    }
    /// Capsules swell as the signal passes through and tilt with the wave.
    func capsule(_ i: Int) -> (path: Path, frame: CGRect, turn: CGAffineTransform) {
        let x = [393.5, 545.5, 697.5][i], swell = 1 + 0.14 * min(1, pose.heat(Mark.u(x))) + 0.05 * (pose.levels[2 + i] - 0.5)
        let c = warp(x, 512), slope = atan((lift(x + 40) - lift(x - 40)) / 80)
        let r = CGRect(x: -64.5 * swell, y: -30 * swell, width: 129 * swell, height: 60 * swell)
        let turn = CGAffineTransform(translationX: c.x, y: c.y).rotated(by: slope)
        return (Path(roundedRect: r, cornerRadius: r.height / 2, style: .continuous).applying(turn), r, turn)
    }
    var terminals: [CGPoint] { [warp(906, 428), warp(922, 512), warp(906, 596)] }
    static func circle(_ c: CGPoint, _ r: Double) -> Path { Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)) }
}

public struct NeuronView: View {
    let mood: Mood, from: Mood, since: Date, still: Bool
    /// Fixed time for previews and tests.
    let time: Double?

    public init(mood: Mood, from: Mood? = nil, since: Date = .now, still: Bool = false, time: Double? = nil) {
        self.mood = mood; self.from = from ?? mood; self.since = since; self.still = still; self.time = time
    }

    public var body: some View {
        // Nothing moves while still, so nothing redraws either.
        TimelineView(.animation(minimumInterval: mood == .idle ? 1 / 24 : 1 / 60, paused: time != nil || still)) { tl in
            Canvas { ctx, size in
                let t = time ?? max(0, tl.date.timeIntervalSince(since))
                let old = Pose.at(from, t + 1, still: still)
                Self.draw(old.blend(Pose.at(mood, t, still: still), min(1, t / 0.4)), ctx, size)
            }
        }
        .accessibilityElement()
        .accessibilityLabel("Axon: \(mood.rawValue)")
    }

    static func draw(_ p: Pose, _ base: GraphicsContext, _ size: CGSize) {
        var ctx = base
        // The margin leaves room for the glow and the rings.
        let b = Mark.bounds.insetBy(dx: -70, dy: -75), k = min(size.width / b.width, size.height / b.height)
        ctx.translateBy(x: (size.width - b.width * k) / 2, y: (size.height - b.height * k) / 2)
        ctx.scaleBy(x: k, y: k)
        ctx.translateBy(x: -b.minX, y: -b.minY)

        let m = Mark(pose: p), line = max(15, 2.1 / k)
        let round = StrokeStyle(lineWidth: line, lineCap: .round, lineJoin: .round)
        let left = CGPoint(x: Mark.bounds.minX, y: 0), right = CGPoint(x: Mark.bounds.maxX, y: 0)
        func along(_ f: (Double) -> Color) -> GraphicsContext.Shading {
            .linearGradient(Gradient(stops: (0...40).map { .init(color: f(Double($0) / 40), location: Double($0) / 40) }), startPoint: left, endPoint: right)
        }
        let capsules = (0..<3).map(m.capsule)
        let ends = m.terminals.map { Mark.circle($0, 18 + 7 * max(0, p.levels[5] - 0.6)) }
        func shape(_ c: GraphicsContext, _ ink: GraphicsContext.Shading, nucleus: Bool = true) {
            c.stroke(m.dendrites, with: ink, style: round)
            c.stroke(m.axon, with: ink, style: round)
            c.stroke(Mark.circle(m.soma, 52), with: ink, lineWidth: line)
            for x in capsules { c.fill(x.path, with: ink) }
            for x in ends { c.fill(x, with: ink) }
            if nucleus { c.fill(Mark.circle(m.soma, 19), with: ink) }
        }

        // A tight dark edge keeps bright cyan readable on white, and disappears on dark wallpapers.
        ctx.drawLayer { c in
            c.addFilter(.blur(radius: 5))
            c.opacity = 0.5
            c.translateBy(x: 0, y: 3)
            shape(c, .color(Color(.sRGB, red: 0.01, green: 0.05, blue: 0.2)))
        }
        // The glow takes the colour of whatever is lit.
        if p.glow > 0.01 {
            ctx.drawLayer { c in
                c.addFilter(.blur(radius: 24))
                c.opacity = p.glow
                shape(c, along { p.hue($0).mix(.white, 0.15 * p.heat($0)).color(min(1, p.level($0) * p.level($0) + p.heat($0))) })
            }
        }
        // The cell body is a small glass bead.
        ctx.fill(Mark.circle(m.soma, 46), with: .radialGradient(Gradient(colors: [p.hue(0.16).color(0.5 * p.nucleus), RGB(0.02, 0.1, 0.3).color(0.5)]), center: m.soma, startRadius: 0, endRadius: 50))

        shape(ctx, along(p.ink), nucleus: false)

        // Light from above rounds the capsules and terminals.
        for (i, c) in capsules.enumerated() {
            var g = ctx
            g.concatenate(c.turn)
            let r = c.frame.insetBy(dx: 13, dy: 6), top = CGRect(x: r.minX, y: r.minY, width: r.width, height: r.height * 0.46)
            g.fill(
                Path(roundedRect: top, cornerRadius: top.height / 2, style: .continuous),
                with: .linearGradient(
                    Gradient(colors: [.white.opacity(0.2 + 0.4 * p.levels[2 + i]), .white.opacity(0.02)]), startPoint: CGPoint(x: 0, y: top.minY), endPoint: CGPoint(x: 0, y: top.maxY)))
        }
        for t in m.terminals { ctx.fill(Mark.circle(CGPoint(x: t.x - 5, y: t.y - 6), 6), with: .color(.white.opacity(0.15 + 0.4 * p.levels[5]))) }

        // The nucleus burns brighter than the rest.
        let n = p.nucleus
        if n > 0.01 {
            ctx.fill(
                Mark.circle(m.soma, 34 + 6 * n),
                with: .radialGradient(Gradient(colors: [p.hue(0.1).mix(.white, 0.5).color(0.75 * n), p.hue(0.1).color(0)]), center: m.soma, startRadius: 6, endRadius: 40))
        }
        ctx.fill(Mark.circle(m.soma, 16 + 5 * n), with: .color(p.hue(0.12).mix(.white, 0.65 * n).color(0.6 + 0.4 * n)))

        func ring(_ c: CGPoint, _ from: Double, _ grow: Double, _ age: Double, _ a: Double, _ hue: RGB) {
            guard a > 0.01, age > 0, age < 1 else { return }
            ctx.stroke(Mark.circle(c, from + grow * (1 - pow(1 - age, 2))), with: .color(hue.color(a * pow(1 - age, 1.5))), lineWidth: line * (1 - 0.6 * age))
        }
        ring(m.soma, 60, 80, p.ring, p.ringAlpha, p.hue(0.08))
        ring(m.soma, 60, 80, (p.ring + 0.5).truncatingRemainder(dividingBy: 1), p.ringAlpha * 0.8, p.hue(0.08))
        for t in m.terminals { ring(t, 18, 42, p.burst, p.burstAlpha, p.hue(0.85)) }

        // The head of the signal.
        if p.spark > 0.01, p.signal > 0.22, p.signal < 0.8 {
            let x = Mark.bounds.minX + p.signal * Mark.bounds.width, c = m.warp(x, 512)
            ctx.fill(
                Mark.circle(c, 62),
                with: .radialGradient(
                    Gradient(stops: [
                        .init(color: .white.opacity(0.95 * p.spark), location: 0), .init(color: p.hue(p.signal).mix(.white, 0.5).color(0.45 * p.spark), location: 0.35),
                        .init(color: p.hue(p.signal).color(0), location: 1),
                    ]), center: c, startRadius: 0, endRadius: 62))
        }
    }
}

/// The mark at its on-screen size, with nothing behind it.
public struct Badge: View {
    let neuron: NeuronView
    public init(_ n: NeuronView) { neuron = n }
    public var body: some View { neuron.frame(width: 196, height: 84) }
}
