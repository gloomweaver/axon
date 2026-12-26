import Foundation

/// Packs pixels of 4 bytes, because a screen has large plain areas. Each part starts with a UInt32: n for one pixel that repeats n times, or n plus the top bit for n different pixels.
public enum Runs {
    public static func pack(_ rgba: Data) -> Data {
        let n = rgba.count / 4
        var out = [UInt32](); out.reserveCapacity(n / 4)
        rgba.withUnsafeBytes { (b: UnsafeRawBufferPointer) in
            func at(_ i: Int) -> UInt32 { b.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self) }
            var i = 0, plain = 0 // pixels from plain to i do not repeat
            func close() {
                guard i > plain else { return }
                out.append(UInt32(i - plain) | 1 << 31)
                for k in plain..<i { out.append(at(k)) }
            }
            while i < n {
                let p = at(i)
                var end = i + 1
                while end < n, at(end) == p { end += 1 }
                if end - i > 2 {
                    close(); out.append(UInt32(end - i)); out.append(p); plain = end
                }
                i = end
            }
            close()
        }
        return out.withUnsafeBytes { Data($0) }
    }
}
