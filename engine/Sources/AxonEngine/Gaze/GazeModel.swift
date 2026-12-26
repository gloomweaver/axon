import Foundation

// Adapted from GazeMirror (https://github.com/jscholler/GazeMirror), © 2026 Jerome Scholler, MIT. See THIRD_PARTY_NOTICES.md.

/// One screen, in AppKit coordinates: the origin is the lower left corner of the main screen.
public struct GazeDisplay: Codable, Equatable, Sendable {
    public let id: UInt32, frame: CGRect
    public init(id: UInt32, frame: CGRect) { self.id = id; self.frame = frame }
    func point(_ x: Double, fromTop y: Double) -> CGPoint { CGPoint(x: frame.minX + x * frame.width, y: frame.maxY - y * frame.height) }
}

/// What the camera saw while the person looked at a known point.
struct GazeSample {
    let features: [Double], point: CGPoint, display: GazeDisplay
}

/// Turns eye and head measurements into a point on the screens. A ridge regression, fitted to the calibration.
struct GazeModel: Codable {
    private let mean: [Double], scale: [Double], rows: [[Double]], xWeights: [Double], yWeights: [Double]

    static func bounds(_ displays: [GazeDisplay]) -> CGRect { displays.reduce(.null) { $0.union($1.frame) } }

    static func fit(_ samples: [GazeSample], in bounds: CGRect) -> GazeModel? {
        guard let count = samples.first?.features.count, count > 0, samples.count >= count, bounds.width > 0, bounds.height > 0 else { return nil }
        let n = Double(samples.count), columns = 0..<count
        let mean = columns.map { c in samples.reduce(0) { $0 + $1.features[c] } / n }
        let scale = columns.map { c in max((samples.reduce(0) { $0 + pow($1.features[c] - mean[c], 2) } / n).squareRoot(), 0.012) }
        let rows = samples.map { standardized($0.features, mean, scale) }
        let terms = count + 1
        var system = Array(repeating: Array(repeating: 0.0, count: terms + 2), count: terms)
        for (row, sample) in zip(rows, samples) {
            let x = (sample.point.x - bounds.minX) / bounds.width, y = (sample.point.y - bounds.minY) / bounds.height
            for i in 0..<terms {
                for j in 0..<terms { system[i][j] += row[i] * row[j] }
                system[i][terms] += row[i] * x
                system[i][terms + 1] += row[i] * y
            }
        }
        for i in 1..<terms { system[i][i] += 0.30 }
        for pivot in 0..<terms {
            let divisor = system[pivot][pivot]
            guard divisor.isFinite, divisor > 1e-9 else { return nil }
            for j in pivot..<(terms + 2) { system[pivot][j] /= divisor }
            for i in 0..<terms where i != pivot {
                let factor = system[i][pivot]
                for j in pivot..<(terms + 2) { system[i][j] -= factor * system[pivot][j] }
            }
        }
        return GazeModel(mean: mean, scale: scale, rows: rows, xWeights: system.map { $0[terms] }, yWeights: system.map { $0[terms + 1] })
    }

    /// Nil when the eyes or the head are far from anything seen during calibration.
    func predict(_ features: [Double], in bounds: CGRect, checkRange: Bool = true) -> CGPoint? {
        guard features.count == mean.count, features.allSatisfy(\.isFinite) else { return nil }
        let row = Self.standardized(features, mean, scale)
        if checkRange, !rows.contains(where: { zip($0, row).reduce(0) { $0 + pow($1.0 - $1.1, 2) } <= 16 }) { return nil }
        let x = zip(row, xWeights).reduce(0) { $0 + $1.0 * $1.1 }, y = zip(row, yWeights).reduce(0) { $0 + $1.0 * $1.1 }
        guard x.isFinite, y.isFinite else { return nil }
        return CGPoint(x: bounds.minX + x * bounds.width, y: bounds.minY + y * bounds.height)
    }

    /// How well the calibration predicts each target from all the others.
    struct Check {
        /// The share of targets placed on the right screen, and the typical miss, as a share of the screen and in points.
        let sameDisplay: Double, miss: Double, radius: Double
        var isGood: Bool { sameDisplay >= 0.65 && miss <= 0.28 }
    }
    static func check(_ samples: [GazeSample], displays: [GazeDisplay]) -> Check? {
        guard !samples.isEmpty else { return nil }
        let bounds = bounds(displays)
        var same = 0, shares: [Double] = [], points: [Double] = []
        for (i, s) in samples.enumerated() {
            var others = samples
            others.remove(at: i)
            guard let p = fit(others, in: bounds)?.predict(s.features, in: bounds, checkRange: false) else { return nil }
            if displays.first(where: { $0.frame.contains(p) })?.id == s.display.id { same += 1 }
            let dx = p.x - s.point.x, dy = p.y - s.point.y
            shares.append(hypot(dx / s.display.frame.width, dy / s.display.frame.height))
            points.append(hypot(dx, dy))
        }
        return Check(sameDisplay: Double(same) / Double(samples.count), miss: shares.sorted()[shares.count / 2], radius: points.sorted()[points.count / 2])
    }

    private static func standardized(_ v: [Double], _ mean: [Double], _ scale: [Double]) -> [Double] { [1] + v.indices.map { (v[$0] - mean[$0]) / scale[$0] } }
}
