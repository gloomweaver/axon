import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// A picture of a window, one pixel for each point.
struct WindowPicture {
    let raw: Data, width: Int, height: Int, image: CGImage

    /// Takes the result of the tool `pixels`.
    init?(_ o: ToolOutput) {
        guard let data = o.images.first.flatMap({ Data(base64Encoded: $0) }), let w = o.structured?["width"] as? Int, let h = o.structured?["height"] as? Int, w > 0, h > 0, data.count == w * h * 4,
            let provider = CGDataProvider(data: data as CFData),
            let image = CGImage(
                width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: Self.sRGB, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { return nil }
        raw = data; width = w; height = h; self.image = image
    }

    /// Small differences in color are noise.
    func same(as o: WindowPicture) -> Bool {
        guard raw.count == o.raw.count else { return false }
        return raw == o.raw || zip(raw, o.raw).allSatisfy { a, b in (a > b ? a - b : b - a) <= 12 }
    }

    /// Whether more than a tenth of the pixels near a point changed.
    func differs(from o: WindowPicture, around p: CGPoint, _ r: Double = 12) -> Bool {
        let area = CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r).integral.intersection(CGRect(x: 0, y: 0, width: width, height: height))
        guard raw.count == o.raw.count, !area.isEmpty else { return false }
        var n = 0
        for y in Int(area.minY)..<Int(area.maxY) { for x in Int(area.minX)..<Int(area.maxX) {
            let i = (y * width + x) * 4
            if (i..<i + 3).contains(where: { abs(Int(raw[$0]) - Int(o.raw[$0])) > 24 }) { n += 1 }
        } }
        return Double(n) > area.width * area.height / 10
    }

    func png() -> String { Self.png(image) ?? "" }
    /// A part of the window, enlarged when it is small.
    func png(_ rect: CGRect) -> String? {
        let part = rect.integral.intersection(CGRect(x: 0, y: 0, width: width, height: height))
        guard part.width >= 2, part.height >= 2, let cut = image.cropping(to: part) else { return nil }
        let k = max(1, min(6, (800 / max(part.width, part.height)).rounded(.down)))
        guard let c = Self.canvas(part.width * k, part.height * k) else { return nil }
        c.interpolationQuality = .none
        c.draw(cut, in: CGRect(x: 0, y: 0, width: part.width * k, height: part.height * k))
        return c.makeImage().flatMap(Self.png)
    }

    static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
    static func canvas(_ w: Double, _ h: Double) -> CGContext? {
        CGContext(data: nil, width: Int(w), height: Int(h), bitsPerComponent: 8, bytesPerRow: 0, space: sRGB, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    }
    static func png(_ image: CGImage) -> String? {
        let out = NSMutableData()
        guard let d = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(d, image, nil)
        return CGImageDestinationFinalize(d) ? (out as Data).base64EncodedString() : nil
    }
}

extension WindowPicture {
    /// The lines of ui().text without their numbers, which change by themselves.
    static func lines(_ text: String) -> [String] { text.components(separatedBy: "\n").map { $0.replacing(#"^\s*(?:(?:\[\d+\]|#\d+)\s*)?"#, with: "").trimmed }.filter { !$0.isEmpty } }

    /// What a run left behind, in numbers. A model reads success into a picture, but not into these.
    static func effect(_ places: [[CGPoint]], _ before: WindowPicture, _ after: WindowPicture, _ old: [String], _ new: [String]) -> String {
        var all: [String] = []
        if !places.isEmpty {
            let kept = places.filter { $0.contains { before.differs(from: after, around: $0) } }.count
            all.append("Of its \(places.count) clicks and drags, \(kept) left the window different at a place they touched.")
        }
        // Results are plain texts, and must not be lost among the controls that came into view.
        func changed(_ a: [String], _ b: [String]) -> [String] { let d = a.filter { !b.contains($0) }; return d.filter { $0.hasPrefix("Text") } + d.filter { !$0.hasPrefix("Text") } }
        let gone = changed(old, new), come = changed(new, old)
        if gone.isEmpty, come.isEmpty { all.append("No text in the window changed, so no counter or score did either.") } else {
            all.append("Texts that were there before: \(gone.isEmpty ? "none" : gone.prefix(6).map { String($0.prefix(80)) }.joined(separator: "; ")). Instead there are now: \(come.isEmpty ? "none" : come.prefix(6).map { String($0.prefix(80)) }.joined(separator: "; ")). All other texts are the same as before, also a counter or score that is not named here.")
        }
        return all.joined(separator: "\n")
    }
}

/// What the window looked like when a program acted. The model otherwise sees only how it ended.
@MainActor
final class Film {
    /// The last look at the window, by the program itself or for the film.
    var newest: Task<ToolOutput?, Never>? { didSet { taken = Date(); used = false } }
    private var taken = Date.distantPast, used = false
    private var frames: [(look: Task<ToolOutput?, Never>, title: String, points: [CGPoint])] = []

    /// Uses the program's own look, or takes one at the same time as the action, so that the film never delays it. Many quick actions share one.
    func act(_ title: String, _ points: [[Double]], look: @escaping @MainActor () async -> ToolOutput?) {
        if newest == nil || used && -taken.timeIntervalSinceNow > 0.3 { newest = Task { await look() } }
        used = true
        frames.append((newest!, title, points.filter { $0.count == 2 }.map { CGPoint(x: $0[0], y: $0[1]) }))
        if frames.count > 4 { frames.remove(at: 1) } // the first and the last three
    }

    /// Up to four frames in one picture of about the size of the window.
    func strip() async -> String? {
        var all: [(WindowPicture, String, [CGPoint])] = []
        for f in frames { if let p = await f.look.value.flatMap(WindowPicture.init) { all.append((p, f.title, f.points)) } }
        guard let w = all.map({ Double($0.0.width) }).max(), let h = all.map({ Double($0.0.height) }).max() else { return nil }
        let k = 0.5, bar = 18.0, rows = Double((all.count + 1) / 2)
        guard let c = WindowPicture.canvas(all.count > 1 ? w : w * k, rows * (h * k + bar)) else { return nil }
        c.setFillColor(.white); c.fill(CGRect(x: 0, y: 0, width: Double(c.width), height: Double(c.height)))
        let red = CGColor(red: 1, green: 0, blue: 0, alpha: 1)
        for (i, (p, title, points)) in all.enumerated() {
            let left = Double(i % 2) * w * k, top = Double(c.height) - Double(i / 2) * (h * k + bar)
            c.interpolationQuality = .high
            c.draw(p.image, in: CGRect(x: left, y: top - bar - Double(p.height) * k, width: Double(p.width) * k, height: Double(p.height) * k))
            let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 13, nil)
            c.textPosition = CGPoint(x: left + 4, y: top - 14)
            CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: String(title.prefix(70)), attributes: [.init(kCTFontAttributeName as String): font, .init(kCTForegroundColorAttributeName as String): CGColor.black])), c)
            c.setStrokeColor(red); c.setLineWidth(3)
            for q in points {
                let x = left + q.x * k, y = top - bar - q.y * k
                c.strokeLineSegments(between: [CGPoint(x: x - 7, y: y - 7), CGPoint(x: x + 7, y: y + 7), CGPoint(x: x - 7, y: y + 7), CGPoint(x: x + 7, y: y - 7)])
            }
        }
        return c.makeImage().flatMap(WindowPicture.png)
    }
}

/// How closely a program followed the window. The model needs this to choose a better rate or area.
struct Pace {
    private var fps = 0, area = "", from = Date(), frames = 0, skipped = 0, ages: [Double] = [], delays: [Double] = [], shown: Double?
    private(set) var size = CGSize.zero

    mutating func watch(_ o: JSON?) {
        guard let o, let a = o["area"] as? [Double], a.count == 4 else { return }
        self = Pace(); fps = o["fps"] as? Int ?? 0; area = "\(Int(a[2])) x \(Int(a[3]))"; size = CGSize(width: a[2], height: a[3])
    }
    mutating func frame(_ o: JSON) {
        frames += 1; skipped += o["skipped"] as? Int ?? 0
        if let a = o["age_ms"] as? Double { ages.append(a) }
        shown = o["time"] as? Double
    }
    mutating func act(at time: Double?) {
        if let time, let shown, time > shown { delays.append((time - shown) * 1000) }
        shown = nil
    }
    var report: String? {
        guard frames > 0 else { return nil }
        func middle(_ a: [Double]) -> Int { a.isEmpty ? 0 : Int(a.sorted()[a.count / 2].rounded()) }
        let late = delays.isEmpty ? "" : " From a change on the screen to the program's action: \(middle(delays)) ms in the middle, \(Int(delays.max()!.rounded())) ms at most."
        return "watch(): \(area) pixels, \(fps) frames a second asked for, \(frames) changed pictures received, \(skipped) skipped because the program was busy, each \(middle(ages)) ms old on arrival.\(late)"
    }
}
