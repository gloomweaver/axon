import CoreGraphics
import Foundation

struct RGB: Equatable, Hashable {
    var r, g, b: Double
    init(_ r: Double, _ g: Double, _ b: Double) { self.r = r; self.g = g; self.b = b }
    func mix(_ o: RGB, _ k: Double) -> RGB { RGB(r + (o.r - r) * k, g + (o.g - g) * k, b + (o.b - b) * k) }
    func cg(_ a: Double = 1) -> CGColor { CGColor(srgbRed: r, green: g, blue: b, alpha: a) }
    var simd: SIMD3<Float> { SIMD3(Float(r), Float(g), Float(b)) }
    static let white = RGB(1, 1, 1), night = RGB(0.02, 0.04, 0.14)
    static let cyan = RGB(0.16, 0.9, 1), green = RGB(0.24, 1, 0.5), violet = RGB(0.62, 0.36, 1), indigo = RGB(0.33, 0.36, 1)
    static let amber = RGB(1, 0.72, 0.16), red = RGB(1, 0.3, 0.34), gray = RGB(0.62, 0.67, 0.75), glass = RGB(0.74, 0.84, 1)
}

/// The same numbers on every start, so the web always grows the same way.
struct Dice: RandomNumberGenerator {
    var s: UInt64
    init(_ seed: Int) { s = UInt64(bitPattern: Int64(seed)) &* 0x9E37_79B9_7F4A_7C15 | 1 }
    mutating func next() -> UInt64 { s ^= s << 13; s ^= s >> 7; s ^= s << 17; return s &* 0x2545_F491_4F6C_DD1D }
    mutating func roll(_ a: Double, _ b: Double) -> Double { Double.random(in: a...b, using: &self) }
}

/// One tapering glass thread. Coordinates have y pointing down and start at the middle of the edge the cell hangs from.
struct Thread {
    var points: [CGPoint], radii: [Double]
    /// Branches lead away from a main thread, and start to grow when its tip comes past their root.
    var main = true, start = 0.0
    /// How much of the whole time it takes. What is left after the main thread is for the branches.
    var span: Double { (1 - start) * 0.62 }
    func passes(_ part: Double) -> Double { start + part * span }

    /// The part that is there while it grows from 0 to 1, with a thin tip.
    func grown(_ g: Double) -> Thread? {
        let g = min(1, max(0, (g - start) / span))
        if g >= 1 { return self }
        let end = g * Double(points.count - 1), n = Int(end)
        guard n >= 1 else { return nil }
        var t = self
        t.points = Array(points[0...n]); t.radii = (0...n).map { i in 0.3 + (radii[i] - 0.3) * min(1, (end - Double(i)) / 9) * (0.55 + 0.45 * g) }
        let k = end - Double(n), a = points[n], b = points[n + 1] // the tip moves smoothly from point to point
        t.points.append(CGPoint(x: a.x + (b.x - a.x) * k, y: a.y + (b.y - a.y) * k)); t.radii.append(0.3)
        return t
    }

    var length: Double { zip(points, points.dropFirst()).reduce(0) { $0 + hypot($1.1.x - $1.0.x, $1.1.y - $1.0.y) } }
    var line: CGPath { let p = CGMutablePath(); p.addLines(between: points); return p }
    var bounds: CGRect { line.boundingBoxOfPath.insetBy(dx: -(radii.max() ?? 0), dy: -(radii.max() ?? 0)) }
}

enum Grow {
    /// A tendril that reaches out from a point in long, soft curves and splits into thinner ones.
    static func reach(_ seed: Int, from p: CGPoint, angle: Double, length: Double, radius: Double, depth: Int = 2) -> [Thread] {
        var dice = Dice(seed), out: [Thread] = []
        branch(p, angle * .pi / 180, length, radius, depth, true, 0, &dice, &out)
        return out
    }
    private static func branch(_ start: CGPoint, _ aim: Double, _ length: Double, _ radius: Double, _ depth: Int, _ main: Bool, _ begin: Double, _ dice: inout Dice, _ out: inout [Thread]) {
        let step = 3.0, n = max(6, Int(length / step)), phase = dice.roll(0, 6.28), swing = dice.roll(0.3, 0.5), waves = dice.roll(0.9, 1.5) * max(1, length / 110), tip = 0.5
        var pts = [start], p = start, aims: [Double] = []
        for i in 0..<n {
            let k = Double(i) / Double(n)
            var a = aim + swing * (sin(phase + k * waves * 2 * .pi) - sin(phase) * (1 - k))
            // It turns away softly before it would reach the menu bar.
            let up = -sin(a), room = p.y - 5
            if up > 0, room < 26 { a = atan2(-up * max(-0.25, room / 26), cos(a)) }
            p = CGPoint(x: p.x + cos(a) * step, y: p.y + sin(a) * step)
            pts.append(p); aims.append(a)
        }
        let radii = pts.indices.map { i in tip + (radius - tip) * pow(1 - Double(i) / Double(n), 1.25) }
        out.append(Thread(points: pts, radii: radii, main: main, start: begin))
        guard depth > 0 else { return }
        let me = out.count - 1
        let count = depth == 2 ? 3 : 2
        var turn = dice.roll(0, 1) < 0.5 ? 1.0 : -1
        for k in 0..<count {
            let i = min(n - 1, Int(Double(n) * (0.24 + 0.56 * (Double(k) + dice.roll(0.2, 0.8)) / Double(count)))), left = 1 - Double(i) / Double(n)
            branch(pts[i], aims[i] + turn * dice.roll(0.5, 0.85), length * (0.24 + 0.4 * left), radii[i] * 0.72, depth - 1, false, out[me].passes(Double(i) / Double(n)), &dice, &out)
            turn = -turn
        }
    }
    /// A tendril that leads from the edge of the screen into a piece of glass. It widens at both ends, so that it runs out of
    /// the one and melts into the other.
    /// `c1` and `c2` pull it, as in any Bézier curve.
    static func bridge(_ seed: Int, _ a: CGPoint, _ c1: CGPoint, _ c2: CGPoint, _ b: CGPoint, radius: Double, twigs: Int = 2, wiggle: Double = 3) -> [Thread] {
        var dice = Dice(seed), out: [Thread] = []
        let d = (hypot(b.x - a.x, b.y - a.y) + hypot(c1.x - a.x, c1.y - a.y) + hypot(c2.x - c1.x, c2.y - c1.y) + hypot(b.x - c2.x, b.y - c2.y)) / 2, n = max(10, Int(d / 2.5)),
            phase = dice.roll(0, 6.28)
        let calm = min(1, d / 70) // a short one has no room to wave
        let pts = (0...n).map { i -> CGPoint in
            let t = Double(i) / Double(n), m = 1 - t, w = wiggle * calm * sin(t * .pi) * sin(phase + t * 7)
            return CGPoint(
                x: m * m * m * a.x + 3 * m * m * t * c1.x + 3 * m * t * t * c2.x + t * t * t * b.x + w * 0.4, y: m * m * m * a.y + 3 * m * m * t * c1.y + 3 * m * t * t * c2.y + t * t * t * b.y + w)
        }
        let radii = (0...n).map { i in
            let s = Double(i) / Double(n) * d
            let flareA = wiggle == 0 ? 3.2 * exp(-s / 5.5) : 4 * exp(-s / 5)
            let flareB = wiggle == 0 ? 3.8 * exp(-(d - s) / 5.5) : 4.6 * exp(-(d - s) / 5.5)
            return radius * (0.62 + 0.38 * cos(Double(i) / Double(n) * 2 * .pi)) + 0.35 + flareA + flareB
        }
        out.append(Thread(points: pts, radii: radii))
        var turn = dice.roll(0, 1) < 0.5 ? 1.0 : -1
        for k in 0..<twigs {
            let u = (0.25 + 0.5 * (Double(k) + dice.roll(0.1, 0.9)) / Double(twigs)) * Double(n), i = min(n - 1, Int(u)), next = pts[i + 1], f = u - Double(i)
            branch(
                CGPoint(x: pts[i].x + (next.x - pts[i].x) * f, y: pts[i].y + (next.y - pts[i].y) * f), atan2(next.y - pts[i].y, next.x - pts[i].x) + turn * dice.roll(0.6, 0.9), dice.roll(34, 62),
                radii[i] * 0.75, 1, false, out[0].passes(u / Double(n)), &dice, &out)
            turn = -turn
        }
        return out
    }
    /// A thread that lies on the glass and winds around one end of it, over the rim and back.
    static func coil(_ seed: Int, _ r: CGRect, corner h: Double, atLeft: Bool) -> Thread {
        var dice = Dice(seed)
        let wall = r.height - 2 * h, bend = .pi / 2 * h, top = min(r.width * dice.roll(0.2, 0.34), 110), bottom = min(r.width * dice.roll(0.2, 0.34), 110), all = top + 2 * bend + wall + bottom
        let n = Int(all / 3), phase = dice.roll(0, 6.28), wide = dice.roll(4, 6)
        let pts = (0...n).map { i -> CGPoint in
            let k = Double(i) / Double(n), o = h - 1 + wide * sin(phase + k * 10)
            var d = k * all, p: CGPoint
            if d < top {
                p = CGPoint(x: h + top - d, y: r.minY + h - o)
            } else {
                d -= top
                if d < bend {
                    p = CGPoint(x: h - sin(d / h) * o, y: r.minY + h - cos(d / h) * o)
                } else if d < bend + wall {
                    p = CGPoint(x: h - o, y: r.minY + h + d - bend)
                } else {
                    d -= bend + wall
                    p = d < bend ? CGPoint(x: h - cos(d / h) * o, y: r.maxY - h + sin(d / h) * o) : CGPoint(x: h + d - bend, y: r.maxY - h + o)
                }
            }
            return CGPoint(x: atLeft ? r.minX + p.x : r.maxX - p.x, y: p.y)
        }
        return Thread(points: pts, radii: (0...n).map { 0.35 + 1.15 * sin(Double($0) / Double(n) * .pi) }, main: false)
    }
}
