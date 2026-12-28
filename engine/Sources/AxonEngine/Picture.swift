import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// A picture of a window as plain pixels, for comparing two of them without a model.
struct Picture {
    let width: Int, height: Int
    private let image: CGImage, px: [UInt8] // red, green, blue, unused

    init?(_ png: Data) {
        guard let s = CGImageSourceCreateWithData(png as CFData, nil), let i = CGImageSourceCreateImageAtIndex(s, 0, nil) else { return nil }
        self.init(i)
    }
    init?(_ i: CGImage) {
        guard i.width > 0, i.height > 0 else { return nil }
        var p = [UInt8](repeating: 0, count: i.width * i.height * 4)
        let drawn = p.withUnsafeMutableBytes { b -> CGImage? in
            guard
                let c = CGContext(
                    data: b.baseAddress, width: i.width, height: i.height, bitsPerComponent: 8, bytesPerRow: i.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            else { return nil }
            c.draw(i, in: CGRect(x: 0, y: 0, width: i.width, height: i.height))
            return c.makeImage()
        }
        guard let drawn else { return nil }
        image = drawn; px = p; width = i.width; height = i.height
    }
    var bounds: CGRect { CGRect(x: 0, y: 0, width: width, height: height) }

    /// A part as PNG, enlarged when it is small, because the finder reads small parts much better that way.
    func png(_ part: CGRect) -> Data? {
        guard part.width >= 1, part.height >= 1, let cut = image.cropping(to: part) else { return nil }
        let k = Self.enlarge(Int(part.width), Int(part.height)), w = Int(part.width * k), h = Int(part.height * k)
        guard let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        c.interpolationQuality = k == k.rounded() ? .none : .high
        c.draw(cut, in: CGRect(x: 0, y: 0, width: w, height: h))
        let data = NSMutableData()
        guard let out = c.makeImage(), let to = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(to, out, nil)
        return CGImageDestinationFinalize(to) ? data as Data : nil
    }
    static func enlarge(_ w: Int, _ h: Int) -> CGFloat {
        let m = max(w, h, 1)
        return m > 400 && m <= 720 ? 1.5 : CGFloat(max(1, min(6, 800 / m)))
    }

    /// The box around everything that differs from an older picture of the same window. Nil when nothing does. Small differences in color are noise.
    func changes(since old: Picture) -> CGRect? {
        guard old.width == width, old.height == height else { return bounds }
        var x0 = width, x1 = -1, y0 = height, y1 = -1
        px.withUnsafeBufferPointer { a in
            old.px.withUnsafeBufferPointer { b in
                for y in 0..<height {
                    let row = y * width * 4
                    // Most rows are equal, and comparing whole rows is quick.
                    if memcmp(a.baseAddress! + row, b.baseAddress! + row, width * 4) == 0 { continue }
                    for x in 0..<width {
                        let i = row + x * 4
                        if abs(Int(a[i]) - Int(b[i])) > 12 || abs(Int(a[i + 1]) - Int(b[i + 1])) > 12 || abs(Int(a[i + 2]) - Int(b[i + 2])) > 12 {
                            x0 = min(x0, x); x1 = max(x1, x); y0 = min(y0, y); y1 = y
                        }
                    }
                }
            }
        }
        return x1 < 0 ? nil : CGRect(x: x0, y: y0, width: x1 - x0 + 1, height: y1 - y0 + 1)
    }

    /// Whether the pixels around a point are the same in both.
    func same(as other: Picture, around p: CGPoint) -> Bool {
        guard other.width == width, other.height == height else { return false }
        let r = CGRect(x: p.x - 32, y: p.y - 14, width: 64, height: 28).integral.intersection(bounds)
        for y in Int(r.minY)..<Int(r.maxY) { for i in (y * width + Int(r.minX)) * 4..<(y * width + Int(r.maxX)) * 4 where abs(Int(px[i]) - Int(other.px[i])) > 12 { return false } }
        return true
    }
    /// Where the pixels around a point of an older picture are now. Nil when they are gone, or when several places look the same.
    func follow(_ p: CGPoint, from old: Picture, size: CGSize = CGSize(width: 64, height: 28)) -> CGPoint? {
        let r = CGRect(x: p.x - size.width / 2, y: p.y - size.height / 2, width: size.width, height: size.height).integral.intersection(old.bounds)
        let w = Int(r.width), h = Int(r.height), rx = Int(r.minX), ry = Int(r.minY)
        guard w >= 16, h >= 12, w <= width, h <= height else { return nil }
        // One color of the three is enough here, and takes a third of the time.
        return old.px.withUnsafeBufferPointer { a -> CGPoint? in
            px.withUnsafeBufferPointer { b -> CGPoint? in
                func at(_ x: Int, _ y: Int, _ limit: Int) -> Int {
                    var s = 0
                    for j in 0..<h {
                        var pa = a.baseAddress! + ((ry + j) * old.width + rx) * 4 + 1, pb = b.baseAddress! + ((y + j) * width + x) * 4 + 1
                        for _ in 0..<w { s += abs(Int(pa.pointee) - Int(pb.pointee)); pa += 4; pb += 4 }
                        if s > limit { break }
                    }
                    return s
                }
                // A few spread pixels rule out almost every place.
                var probes: [(Int, Int, Int)] = [], low = 255, high = 0
                for y in stride(from: 1, to: h, by: max(1, h / 8)) {
                    for x in stride(from: 1, to: w, by: max(1, w / 12)) {
                        let v = Int(a[((ry + y) * old.width + rx + x) * 4 + 1]); probes.append((x, y, v)); low = min(low, v); high = max(high, v)
                    }
                }
                // An empty surface looks the same everywhere.
                guard high - low > 24 else { return nil }
                let n = w * h, cap = 10 * probes.count
                var best = Int.max, second = Int.max, bx = 0, by = 0
                for y in 0...(height - h) {
                    for x in 0...(width - w) {
                        var q = 0
                        for (dx, dy, v) in probes { q += abs(v - Int(b[((y + dy) * width + x + dx) * 4 + 1])); if q > cap { break } }
                        if q > cap { continue }
                        let limit = min(second, 14 * n), s = at(x, y, limit), near = abs(x - bx) + abs(y - by) <= 6
                        if s > limit { continue }
                        if s < best { if !near { second = best }; best = s; bx = x; by = y } else if !near { second = min(second, s) }
                    }
                }
                guard best <= 12 * n, second == .max || Double(second) / Double(n) >= Double(best) / Double(n) + 1.5 else { return nil }
                return CGPoint(x: CGFloat(bx) + p.x - r.minX, y: CGFloat(by) + p.y - r.minY)
            }
        }
    }
}
