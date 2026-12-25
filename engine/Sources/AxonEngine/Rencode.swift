import Foundation

/// The compact encoding of Xpra packets ("rencodeplus"). Dictionary keys always come out as strings.
enum Rencode {
    static func encode(_ v: Any) throws -> Data { var d = Data(); try put(v, &d); return d }
    static func decode(_ d: Data) throws -> Any { var r = Reader(bytes: [UInt8](d)); return try r.value(depth: 0) }

    private static func put(_ v: Any, _ d: inout Data) throws {
        func big<T: FixedWidthInteger>(_ code: UInt8, _ n: T) { d.append(code); withUnsafeBytes(of: n.bigEndian) { d.append(contentsOf: $0) } }
        switch v {
        case let b as Bool: d.append(b ? 0x43 : 0x44)
        case let n as Int:
            if (0...43).contains(n) {
                d.append(UInt8(n))
            } else if (-32 ... -1).contains(n) {
                d.append(UInt8(69 - n))
            } else if let x = Int8(exactly: n) {
                big(0x3E, x)
            } else if let x = Int16(exactly: n) {
                big(0x3F, x)
            } else if let x = Int32(exactly: n) {
                big(0x40, x)
            } else {
                big(0x41, Int64(n))
            }
        case let x as Double: big(0x2C, x.bitPattern)
        case let s as String:
            let u = Data(s.utf8)
            if u.count < 64 { d.append(0x80 + UInt8(u.count)) } else { d.append(contentsOf: "\(u.count):".utf8) }
            d.append(u)
        case let b as Data: d.append(contentsOf: "\(b.count)/".utf8); d.append(b)
        case let a as [Any]:
            if a.count < 64 { d.append(0xC0 + UInt8(a.count)) } else { d.append(0x3B) }
            for x in a { try put(x, &d) }
            if a.count >= 64 { d.append(0x7F) }
        case let m as [String: Any]:
            if m.count < 25 { d.append(0x66 + UInt8(m.count)) } else { d.append(0x3C) }
            for (k, x) in m { try put(k, &d); try put(x, &d) }
            if m.count >= 25 { d.append(0x7F) }
        default: throw AxonError("Cannot encode \(type(of: v)).")
        }
    }

    private struct Reader {
        let bytes: [UInt8]
        var at = 0
        init(bytes: [UInt8]) { self.bytes = bytes }
        mutating func take(_ n: Int) throws -> ArraySlice<UInt8> {
            guard n >= 0, n <= bytes.count - at else { throw AxonError("The packet is cut short.") }
            defer { at += n }
            return bytes[at..<at + n]
        }
        mutating func byte() throws -> UInt8 { try take(1).first! }
        mutating func big<T: FixedWidthInteger>(_: T.Type) throws -> T { try take(T.bitWidth / 8).reduce(T(0)) { $0 << 8 | T(truncatingIfNeeded: $1) } }
        mutating func until(_ stop: UInt8) throws -> String {
            var s = ""
            while true { let b = try byte(); if b == stop { return s }; s.append(Character(UnicodeScalar(b))) }
        }
        mutating func list(_ n: Int?, _ depth: Int) throws -> [Any] {
            var a: [Any] = []
            while n.map({ a.count < $0 }) ?? (at < bytes.count && bytes[at] != 0x7F) { a.append(try value(depth: depth)) }
            if n == nil { _ = try byte() }
            return a
        }
        mutating func map(_ n: Int?, _ depth: Int) throws -> [String: Any] {
            var m: [String: Any] = [:], count = 0
            while n.map({ count < $0 }) ?? (at < bytes.count && bytes[at] != 0x7F) {
                let k = try value(depth: depth)
                m[(k as? Data).map { String(decoding: $0, as: UTF8.self) } ?? "\(k)"] = try value(depth: depth); count += 1
            }
            if n == nil { _ = try byte() }
            return m
        }
        mutating func value(depth: Int) throws -> Any {
            guard depth < 32 else { throw AxonError("The packet is nested too deeply.") }
            let c = try byte()
            switch c {
            case 0...43: return Int(c)
            case 0x2C: return Double(bitPattern: try big(UInt64.self))
            case 0x30...0x39: // "12:text" or "12/bytes"
                var n = Int(c - 0x30)
                while true {
                    let b = try byte()
                    switch b {
                    case 0x30...0x39: n = n * 10 + Int(b - 0x30); if n > bytes.count { throw AxonError("The packet is cut short.") }
                    case 0x3A: return String(decoding: try take(n), as: UTF8.self)
                    case 0x2F: return Data(try take(n))
                    default: throw AxonError("The packet has a bad length.")
                    }
                }
            case 0x3B: return try list(nil, depth + 1)
            case 0x3C: return try map(nil, depth + 1)
            case 0x3D: return Double(try until(0x7F)) ?? 0 // larger than 64 bits
            case 0x3E: return Int(try big(Int8.self))
            case 0x3F: return Int(try big(Int16.self))
            case 0x40: return Int(try big(Int32.self))
            case 0x41: return Int(try big(Int64.self))
            case 0x42: return Double(Float(bitPattern: try big(UInt32.self)))
            case 0x43: return true
            case 0x44: return false
            case 0x45: return NSNull()
            case 0x46...0x65: return 69 - Int(c)
            case 0x66...0x7E: return try map(Int(c - 0x66), depth + 1)
            case 0x80...0xBF: return String(decoding: try take(Int(c - 0x80)), as: UTF8.self)
            case 0xC0...0xFF: return try list(Int(c - 0xC0), depth + 1)
            default: throw AxonError("The packet has an unknown type \(c).")
            }
        }
    }
}
