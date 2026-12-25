import AppKit

/// What the person chose in System Settings. Real Liquid Glass follows that by itself, and the drawn glass has to match it.
struct GlassLook: Hashable, Sendable {
    /// Reduce Transparency and Increase Contrast.
    var solid = false, contrast = false
    /// The Liquid Glass slider, from 0 for clear to 1 for tinted. macOS has no official way to read it. The value comes from
    /// the shared preferences, and if it ever goes away the glass is simply clear.
    var tint = 0.0
    var dark = true
    static let tintKey = "NSGlassTintAmount"
    @MainActor static var system: GlassLook {
        let w = NSWorkspace.shared
        return GlassLook(
            solid: w.accessibilityDisplayShouldReduceTransparency, contrast: w.accessibilityDisplayShouldIncreaseContrast, tint: tint(UserDefaults.standard.object(forKey: tintKey)),
            dark: NSApplication.shared.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua)
    }
    static func tint(_ value: Any?) -> Double { min(1, max(0, (value as? NSNumber)?.doubleValue ?? 0)) }
}

/// Draws tendrils, the cell and the rims of the glass shapes as one piece of clear glass.
///
/// For every pixel it works out the distance to the surface. Shapes that come close to each other flow together, as drops
/// do, so there is no seam where a tendril enters the capsule. The distance also gives the slope of the surface, and with
/// that the highlights. It takes some milliseconds, so it runs off the main thread and only once for each picture.
struct Glass {
    var threads: [Thread] = []
    /// Shapes made of real Liquid Glass. Only their rims are drawn here.
    var panes: [(rect: CGRect, corner: Double)] = []
    /// The cell hangs from the edge: how wide and how far down.
    var cell: CGSize?
    /// Whether the shapes hang from a surface above, as they do in the overlay.
    var edge = true
    var look = GlassLook()
    /// Colored lights inside the glass and how far they reach. Without any, the glass is clear.
    var lamps: [(at: CGPoint, hue: RGB, reach: Double, strength: Double)] = []
    /// Rounds off tiny steps in the surface, in points. Only large pictures show them.
    var smooth = 0.0
    /// How far the cell and its arms reach for each other.
    var web = 9.0

    private struct Pixel {
        var d: Float = 1e3, r: Float = 1
        /// How far it is to the nearest pane.
        var pane: Float = 1e3
    }

    func image(_ box: CGRect, _ scale: CGFloat) -> CGImage? {
        let w = Int(box.width * scale), h = Int(box.height * scale), s = Float(scale), x0 = Float(box.minX), y0 = Float(box.minY)
        guard w > 0, h > 0 else { return nil }
        var field = [Pixel](repeating: Pixel(), count: w * h)
        field.withUnsafeMutableBufferPointer { f in
            /// Joins one more shape to what is there. `k` is how far the two reach for each other.
            func join(_ i: Int, _ d: Float, _ r: Float, _ k: Float) {
                let p = f[i]
                if d - p.d >= k { return }
                if p.d - d >= k { f[i].d = d; f[i].r = r; return }
                let e = max(k - abs(p.d - d), 0) / k, t = min(1, max(0, 0.5 + 0.5 * (p.d - d) / k))
                f[i].d = min(p.d, d) - e * e * k * 0.25; f[i].r = p.r + (r - p.r) * t
            }
            func each(_ b: CGRect, _ reach: Double, _ body: (Int, SIMD2<Float>) -> Void) {
                let b = b.insetBy(dx: -reach, dy: -reach).intersection(box)
                guard !b.isNull else { return }
                for y in max(0, Int((b.minY - box.minY) * scale))..<min(h, Int((b.maxY - box.minY) * scale) + 1) {
                    for x in max(0, Int((b.minX - box.minX) * scale))..<min(w, Int((b.maxX - box.minX) * scale) + 1) { body(y * w + x, SIMD2(x0 + (Float(x) + 0.5) / s, y0 + (Float(y) + 0.5) / s)) }
                }
            }
            var best = [Float](repeating: .infinity, count: w * h), thick = [Float](repeating: 0, count: w * h)
            for t in threads {
                // First the thread by itself, so that its own pieces do not swell where they overlap.
                var touched: [Int] = []
                let n = t.points.count
                for i in 0..<n - 1 {
                    let a = SIMD2(Float(t.points[i].x), Float(t.points[i].y)), b = SIMD2(Float(t.points[i + 1].x), Float(t.points[i + 1].y)), ab = b - a, len = max(1e-6, (ab * ab).sum())
                    let ra = Float(t.radii[i]), rb = Float(t.radii[i + 1])
                    let seg = CGRect(x: min(t.points[i].x, t.points[i + 1].x), y: min(t.points[i].y, t.points[i + 1].y), width: abs(CGFloat(ab.x)), height: abs(CGFloat(ab.y)))
                    each(seg, Double(max(ra, rb)) + 9) { j, p in
                        let u = min(1, max(0, ((p - a) * ab).sum() / len)), q = p - a - ab * u, r = ra + (rb - ra) * u, d = (q * q).sum().squareRoot() - r
                        if d < best[j] { if best[j] == .infinity { touched.append(j) }; best[j] = d; thick[j] = r }
                    }
                }
                for j in touched {
                    let r = thick[j]
                    join(j, best[j], max(0.8, min(r, 7)), min(7, 1.2 + 1.6 * r))
                    best[j] = .infinity
                }
            }
            if let cell {
                let a = Float(cell.width) / 2, b = Float(cell.height)
                each(CGRect(x: -Double(a), y: -Double(b), width: Double(a) * 2, height: Double(b) * 2), 14) { j, p in
                    // An ellipse whose middle lies on the edge.
                    let q = SIMD2(p.x / a, p.y / b), l = (q * q).sum().squareRoot(), g = SIMD2(p.x / (a * a), p.y / (b * b))
                    let d = l < 0.01 ? -min(a, b) : l * (l - 1) / max(1e-4, (g * g).sum().squareRoot())
                    join(j, d, min(b * 0.75, edge ? 8 : 15), Float(web))
                }
            }
            for p in panes {
                let c = SIMD2(Float(p.rect.midX), Float(p.rect.midY)), e = SIMD2(Float(p.rect.width / 2 - p.corner), Float(p.rect.height / 2 - p.corner)), r = Float(p.corner)
                each(p.rect, 30) { j, q in
                    let o = SIMD2(abs(q.x - c.x), abs(q.y - c.y)) - e, m = SIMD2(max(o.x, 0), max(o.y, 0))
                    let d = (m * m).sum().squareRoot() + min(max(o.x, o.y), 0) - r
                    f[j].pane = min(f[j].pane, d)
                    join(j, d, 6, 9)
                }
            }
            if edge { each(CGRect(x: box.minX, y: 0, width: box.width, height: 1), 12) { j, p in if f[j].d < 12 { join(j, p.y + 1.5, max(1, f[j].r), 7) } } }
        }
        let reach = Int(smooth * scale)
        for _ in 0..<(reach > 0 ? 2 : 0) { soften(&field, w, h, 1, w, reach); soften(&field, h, w, w, 1, reach) }
        return shade(field, w, h, s, x0, y0)
    }

    /// Averages the surface along each line. `step` is the way to the next pixel and `next` the way to the next line.
    private func soften(_ field: inout [Pixel], _ n: Int, _ lines: Int, _ step: Int, _ next: Int, _ r: Int) {
        var d = [Float](repeating: 0, count: n), t = d
        for l in 0..<lines {
            for i in 0..<n { d[i] = min(30, field[l * next + i * step].d); t[i] = min(30, field[l * next + i * step].r) }
            var sum: Float = 0, thick: Float = 0
            for i in -r...r { sum += d[min(n - 1, max(0, i))]; thick += t[min(n - 1, max(0, i))] }
            for i in 0..<n {
                field[l * next + i * step].d = sum / Float(2 * r + 1); field[l * next + i * step].r = thick / Float(2 * r + 1)
                let a = min(n - 1, i + r + 1), b = max(0, i - r)
                sum += d[a] - d[b]; thick += t[a] - t[b]
            }
        }
    }
    private func shade(_ field: [Pixel], _ w: Int, _ h: Int, _ s: Float, _ x0: Float, _ y0: Float) -> CGImage? {
        typealias V = SIMD3<Float>
        let lamps = lamps.map { (SIMD2(Float($0.at.x), Float($0.at.y)), $0.hue.simd, Float($0.reach), Float($0.strength)) }, clear = RGB.glass.simd
        let night = RGB.night.simd, white = V(1, 1, 1), sun = V(-0.42, -0.72, 0.55), low = V(0.35, 0.86, 0.38), solid = look.solid, contrast: Float = look.contrast ? 1 : 0
        // Tinted glass is frosted in the color of the appearance, and without transparency nothing else is left.
        let frost = look.dark ? V(0.15, 0.16, 0.2) : V(0.95, 0.96, 0.98), tint = Float(look.tint)
        var out = [UInt8](repeating: 0, count: w * h * 4)
        out.withUnsafeMutableBufferPointer { o in
            nonisolated(unsafe) let o = o
            DispatchQueue.concurrentPerform(iterations: h) { y in
                for x in 0..<w {
                    let i = y * w + x, p = field[i]
                    var c = V(repeating: 0), a: Float = 0 // premultiplied
                    func over(_ q: V, _ k: Float) { let k = min(1, max(0, k)); c = c * (1 - k) + q * k; a = a * (1 - k) + k }
                    func add(_ q: V, _ k: Float) { c += q * k; a = min(1, a + k * 0.55); c = V(min(c.x, 1), min(c.y, 1), min(c.z, 1)); a = max(a, c.max()) }
                    if p.d < 12 {
                        var hue = clear, light: Float = 0
                        for l in lamps {
                            let q = SIMD2(x0 + (Float(x) + 0.5) / s, y0 + (Float(y) + 0.5) / s) - l.0, k = l.3 * exp(-(q * q).sum().squareRoot() / l.2)
                            light += k; hue += (l.1 - hue) * min(1, k * 1.6 / max(1, light))
                        }
                        light = min(1, light)
                        // Around it: a soft shadow for bright wallpapers, and its own light.
                        if p.d > -1 {
                            let q = max(0, p.d)
                            over(night, 0.34 * exp(-q / 1.5) * min(1, 0.35 + p.r * 0.4))
                            if light > 0 { add(hue, light * (0.3 * exp(-q / 2.2) + 0.13 * exp(-q / 5)) * min(1, 0.4 + p.r * 0.35)) }
                        }
                        let cover = min(1, max(0, 0.5 - p.d * s))
                        if cover > 0 {
                            func at(_ dx: Int, _ dy: Int) -> Float { field[min(h - 1, max(0, y + dy)) * w + min(w - 1, max(0, x + dx))].d }
                            var g = SIMD2(at(1, 0) - at(-1, 0), at(0, 1) - at(0, -1))
                            g /= max(1e-4, (g * g).sum().squareRoot())
                            // How close to the rim: 0 where the glass is flat, 1 at its edge.
                            let t = min(1, max(0, 1 + p.d / p.r)), z = (1 - t * t).squareRoot(), n = V(g.x * t, g.y * t, z)
                            let was = c, wasA = a
                            c = V(repeating: 0); a = 0
                            // Clear glass bends dark parts of the surroundings into a band inside its edge.
                            if solid {
                                over(frost * 0.85 + hue * 0.15, 0.96 * min(1, max(0, 1 + (p.pane + 2) / 5))) // the text lies under it
                            } else {
                                over(frost, tint * 0.7 * min(1, max(0, 1 + (p.pane + 2) / 5)))
                                over(hue * 0.7 + night * 0.3, (0.07 + 0.28 * light) * min(1, max(0, 1 + (p.pane + 2) / 5))) // the middle of a pane stays free
                                let band = max(0, 1 - abs(t - 0.72) / 0.3)
                                over(night, 0.26 * min(1, 5 / p.r) * band * (0.55 + 0.45 * max(0, n.y)))
                            }
                            // The milky tone of a pane fades out into the tendrils that hold it.
                            if p.pane > 0, p.pane < 30 { over(white * 0.8, 0.2 * exp(-p.pane / 7)) }
                            // Its light sits in the core and gathers again at the far side.
                            add(hue, light * 0.42 * (1 - t * t))
                            add(hue * 0.6 + white * 0.4, (0.24 + 0.3 * light) * pow(max(0, (n * low).sum()), 5))
                            let rim = pow(t, 5)
                            over(hue * 0.35 + white * 0.65, rim * (0.3 + 0.38 * max(0, -n.y) + 0.24 * max(0, n.y)))
                            // A clear outline for people who asked for more contrast.
                            if contrast > 0 { over(look.dark ? white : night, min(1, max(0, 1.6 + p.d))) }
                            // The sun: a narrow streak on the upper side with a softer one around it.
                            let l = max(0, (n * sun).sum())
                            add(white, 0.85 * pow(l, 38) + 0.16 * pow(l, 7))
                            // A thread of one or two pixels has no room for all that. It is an even, bright line.
                            let thin = min(1, max(0, (1.7 - p.r) / 0.8))
                            if thin > 0, !solid {
                                let k: Float = 0.42 + 0.2 * light, q = (clear * 0.45 + white * 0.55) * (1 - 0.5 * light) + hue * 0.5 * light
                                c = c * (1 - thin) + q * k * thin; a = a * (1 - thin) + k * thin
                            }
                            c = c * cover + was * (1 - cover); a = a * cover + wasA * (1 - cover)
                        }
                    }
                    let m = i * 4, v = V(min(c.x, a), min(c.y, a), min(c.z, a)) * 255 + 0.5
                    o[m] = UInt8(v.x); o[m + 1] = UInt8(v.y); o[m + 2] = UInt8(v.z); o[m + 3] = UInt8(min(255, a * 255 + 0.5))
                }
            }
        }
        guard let data = CGDataProvider(data: Data(out) as CFData) else { return nil }
        return CGImage(
            width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: Paint.space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: data, decode: nil,
            shouldInterpolate: true, intent: .defaultIntent)
    }
}

/// A light that runs through the glass. The same numbers move it in the app and in the previews.
struct Particle {
    var thread: Thread, hue: RGB, period: Double, shift: Double, size: Double
    /// Toward the cell instead of away from it.
    var inward = false
    /// A head and a tail that gets smaller. Each part follows this many points behind.
    static let tail = 12, lag = 1.35

    /// Runs smoothly, and fades in and out at the ends.
    static func ease(_ u: Double) -> Double { u * u * (3 - 2 * u) * 0.6 + u * 0.4 }
    static func shine(_ u: Double) -> Double { max(0, min(1, u / 0.12, (1 - u) / 0.2)) }
    /// The share of the way that one part of the tail lies behind the next.
    var gap: Double { Self.lag / max(20, thread.length) }
    func position(_ u: Double) -> CGPoint {
        let e = Self.ease(min(1, max(0, u))), x = min(0.9999, inward ? 1 - e : e) * Double(thread.points.count - 1), i = Int(x), k = x - Double(i), a = thread.points[i], b = thread.points[i + 1]
        return CGPoint(x: a.x + (b.x - a.x) * k, y: a.y + (b.y - a.y) * k)
    }
}

enum Paint {
    /// One light, for a picture of 24 points: a white-hot middle, its color, and a soft halo that lights the glass around it.
    static func spark(_ m: CGPoint, _ r: Double, _ hue: RGB, _ a: Double, _ c: CGContext) {
        c.drawRadialGradient(
            gradient([(hue.cg(0.7 * a), 0), (hue.cg(0.28 * a), 0.3), (hue.cg(0.07 * a), 0.65), (hue.cg(0), 1)]), startCenter: m, startRadius: 0, endCenter: m, endRadius: r * 7, options: [])
        c.drawRadialGradient(gradient([(RGB.white.cg(a), 0), (hue.mix(.white, 0.55).cg(a), 0.45), (hue.cg(0), 1)]), startCenter: m, startRadius: 0, endCenter: m, endRadius: r * 1.5, options: [])
    }
    static let space = CGColorSpace(name: CGColorSpace.sRGB)!
    static func gradient(_ c: [(CGColor, CGFloat)]) -> CGGradient { CGGradient(colorsSpace: space, colors: c.map(\.0) as CFArray, locations: c.map(\.1))! }
    /// The nucleus: a hot core without an edge that glows inside the glass and lights the cell around it. `reach` is how
    /// far its light goes.
    static func nucleus(_ m: CGPoint, _ r: Double, reach: Double, _ hue: RGB, in c: CGContext) {
        let deep = hue.mix(.indigo, 0.5), warm = hue.mix(.white, 0.35)
        c.drawRadialGradient(
            gradient([(hue.cg(0.5), 0), (hue.cg(0.3), 0.25), (deep.cg(0.15), 0.55), (deep.cg(0.05), 0.8), (deep.cg(0), 1)]), startCenter: m, startRadius: 0, endCenter: m, endRadius: reach, options: []
        )
        // The cell is flat, so the core is a little wider than high, and light gathers below it as in a lens.
        c.saveGState(); c.translateBy(x: m.x, y: m.y); c.scaleBy(x: 1.18, y: 0.92)
        c.drawRadialGradient(
            gradient([(RGB.white.cg(1), 0), (RGB.white.cg(0.96), 0.16), (warm.cg(0.85), 0.34), (hue.cg(0.5), 0.56), (hue.cg(0.16), 0.8), (hue.cg(0), 1)]), startCenter: .zero, startRadius: 0,
            endCenter: .zero, endRadius: r * 1.9, options: [])
        c.restoreGState()
    }
}
