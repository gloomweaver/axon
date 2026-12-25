import Accelerate
import Foundation

/// The small network behind a wake phrase: 16 embeddings in, one probability out. It is trained on this Mac.
public struct WakeHead: Codable, Sendable {
    static let inputs = WakeWord.window * 96, sizes = [inputs, 128, 32, 1]
    var mean: [Float], scale: [Float]
    /// Each weight matrix has one row for each input.
    var weights: [[Float]], biases: [[Float]]

    enum CodingKeys: CodingKey { case mean, scale, weights, biases }
    init(mean: [Float], scale: [Float], seed: UInt64) {
        self.mean = mean; self.scale = scale
        var rng = Dice(seed)
        weights = zip(Self.sizes, Self.sizes.dropFirst()).map { i, o in
            let r = (6 / Float(i + o)).squareRoot()
            return (0..<i * o).map { _ in Float.random(in: -r...r, using: &rng) }
        }
        biases = Self.sizes.dropFirst().map { [Float](repeating: 0, count: $0) }
    }
    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        func floats(_ d: Data) -> [Float] { d.withUnsafeBytes { b in (0..<b.count / 4).map { b.loadUnaligned(fromByteOffset: $0 * 4, as: Float.self) } } }
        mean = floats(try c.decode(Data.self, forKey: .mean)); scale = floats(try c.decode(Data.self, forKey: .scale))
        weights = try c.decode([Data].self, forKey: .weights).map(floats); biases = try c.decode([Data].self, forKey: .biases).map(floats)
        let layers = zip(Self.sizes, Self.sizes.dropFirst())
        guard mean.count == Self.inputs, scale.count == Self.inputs, weights.map(\.count) == layers.map({ $0 * $1 }), biases.map(\.count) == Array(Self.sizes.dropFirst()) else {
            throw AxonError("The saved wake phrase is damaged.")
        }
    }
    public func encode(to e: Encoder) throws {
        var c = e.container(keyedBy: CodingKeys.self)
        func data(_ f: [Float]) -> Data { f.withUnsafeBytes { Data($0) } }
        try c.encode(data(mean), forKey: .mean); try c.encode(data(scale), forKey: .scale)
        try c.encode(weights.map(data), forKey: .weights); try c.encode(biases.map(data), forKey: .biases)
    }

    /// Scales rows of inputs in place.
    func center(_ x: inout [Float]) {
        for r in stride(from: 0, to: x.count, by: Self.inputs) {
            x.withUnsafeMutableBufferPointer { p in
                let row = p.baseAddress! + r, n = vDSP_Length(Self.inputs)
                vDSP_vsub(mean, 1, row, 1, row, 1, n)
                vDSP_vdiv(scale, 1, row, 1, row, 1, n)
            }
        }
    }
    /// The output of every layer for centered rows. The last one is before the sigmoid.
    func layers(_ x: [Float], rows: Int) -> [[Float]] {
        var out: [[Float]] = []
        for l in weights.indices {
            let i = Self.sizes[l], o = Self.sizes[l + 1]
            var z = [Float](repeating: 0, count: rows * o)
            vDSP_mmul(out.last ?? x, 1, weights[l], 1, &z, 1, vDSP_Length(rows), vDSP_Length(o), vDSP_Length(i))
            z.withUnsafeMutableBufferPointer { p in
                for r in 0..<rows { vDSP_vadd(p.baseAddress! + r * o, 1, biases[l], 1, p.baseAddress! + r * o, 1, vDSP_Length(o)) }
                var zero: Float = 0
                if l < weights.count - 1 { vDSP_vthres(p.baseAddress!, 1, &zero, p.baseAddress!, 1, vDSP_Length(p.count)) }
            }
            out.append(z)
        }
        return out
    }
    static func sigmoid(_ z: Float) -> Float { 1 / (1 + exp(-z)) }
    /// How sure the network is for each row of 16 embeddings.
    func callAsFunction(_ x: [Float]) -> [Float] {
        var x = x
        center(&x)
        return layers(x, rows: x.count / Self.inputs).last!.map(Self.sigmoid)
    }

    /// Adam on batches that `rows` gathers. `rows` gets sample numbers and returns raw inputs and labels.
    mutating func fit(samples: Int, epochs: Int, batch: Int = 1024, seed: UInt64, rows: (ArraySlice<Int>) -> ([Float], [Float]), progress: (Double) -> Void) throws {
        var rng = Dice(seed), order = Array(0..<samples), step = 0
        let steps = epochs * max(1, samples / batch)
        var m = (weights + biases).map { [Float](repeating: 0, count: $0.count) }, v = m
        for _ in 0..<epochs {
            order.shuffle(using: &rng)
            for at in stride(from: 0, to: max(1, samples - batch + 1), by: batch) {
                try Task.checkCancellation()
                var (x, y) = rows(order[at..<min(samples, at + batch)])
                center(&x)
                step += 1
                let grads = gradients(x, y), rate = 1e-3 * 0.5 * (1 + cos(Float.pi * Float(step) / Float(steps + 1)))
                for k in grads.indices {
                    let l = k % weights.count
                    if k < weights.count { Self.adam(&weights[l], grads[k], &m[k], &v[k], step, rate) } else { Self.adam(&biases[l], grads[k], &m[k], &v[k], step, rate) }
                }
                if step % 20 == 0 { progress(Double(step) / Double(steps)) }
            }
        }
    }
    /// Gradients of the weights, then of the biases.
    private func gradients(_ x: [Float], _ y: [Float]) -> [[Float]] {
        let n = y.count, outs = layers(x, rows: n)
        var delta = zip(outs.last!, y).map { (Self.sigmoid($0) - $1) / Float(n) }, w: [[Float]] = [], b: [[Float]] = []
        for l in weights.indices.reversed() {
            let i = Self.sizes[l], o = Self.sizes[l + 1], input = l == 0 ? x : outs[l - 1]
            var turned = [Float](repeating: 0, count: input.count), g = [Float](repeating: 0, count: i * o), sum = [Float](repeating: 0, count: o)
            vDSP_mtrans(input, 1, &turned, 1, vDSP_Length(i), vDSP_Length(n))
            vDSP_mmul(turned, 1, delta, 1, &g, 1, vDSP_Length(i), vDSP_Length(o), vDSP_Length(n))
            for r in 0..<n { for c in 0..<o { sum[c] += delta[r * o + c] } }
            w.insert(g, at: 0); b.insert(sum, at: 0)
            if l == 0 { break }
            var across = [Float](repeating: 0, count: i * o), back = [Float](repeating: 0, count: n * i)
            vDSP_mtrans(weights[l], 1, &across, 1, vDSP_Length(o), vDSP_Length(i))
            vDSP_mmul(delta, 1, across, 1, &back, 1, vDSP_Length(n), vDSP_Length(i), vDSP_Length(o))
            for k in back.indices where input[k] <= 0 { back[k] = 0 }
            delta = back
        }
        return w + b
    }
    private static func adam(_ p: inout [Float], _ g: [Float], _ m: inout [Float], _ v: inout [Float], _ step: Int, _ rate: Float) {
        let a = 1 - pow(Float(0.9), Float(step)), b = 1 - pow(Float(0.999), Float(step))
        p.withUnsafeMutableBufferPointer { p in
            m.withUnsafeMutableBufferPointer { m in
                v.withUnsafeMutableBufferPointer { v in
                    g.withUnsafeBufferPointer { g in
                        for i in 0..<p.count {
                            m[i] = 0.9 * m[i] + 0.1 * g[i]
                            v[i] = 0.999 * v[i] + 0.001 * g[i] * g[i]
                            p[i] -= rate * (m[i] / a) / ((v[i] / b).squareRoot() + 1e-8)
                        }
                    }
                }
            }
        }
    }
}

/// Random numbers that repeat, so the same recordings always give the same model.
struct Dice: RandomNumberGenerator {
    private var s: UInt64
    init(_ seed: UInt64) { s = seed }
    mutating func next() -> UInt64 {
        s &+= 0x9E37_79B9_7F4A_7C15
        var z = s
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func unit() -> Double { Double.random(in: 0..<1, using: &self) }
}
