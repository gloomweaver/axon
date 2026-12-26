import Foundation

/// The way from one scene to the next.
///
/// A new scene starts the change over. A pane that only gets another size flows there instead: a spring takes it from where it
/// is, at the speed it already has. So a field that grows with every letter moves in one go, and the tendrils that are
/// still growing are not held up.
struct Motion: Sendable {
    private(set) var goal = Scene.resting
    private var start = Form(), began = -1e9, bends: [Bend] = []

    /// How far a pane still is from its goal, and how fast it closes in: middle, top, width and height.
    struct Bend: Sendable {
        var off = SIMD4<Double>.zero, speed = SIMD4<Double>.zero, since = 0.0
        /// How quickly it follows. It never swings past the goal, so the text inside doesn't wobble.
        static let pull = 21.0
        func at(_ t: Double) -> (off: SIMD4<Double>, speed: SIMD4<Double>) {
            let t = max(0, t - since), k = speed + Self.pull * off, e = exp(-Self.pull * t), now = off + k * t
            return (now * e, (k - Self.pull * now) * e)
        }
        func rests(_ t: Double) -> Bool { let n = at(t); return (n.off * n.off).max() < 0.01 && (n.speed * n.speed).max() < 4 }
    }
    private static func list(_ r: CGRect) -> SIMD4<Double> { SIMD4(r.midX, r.minY, r.width, r.height) }

    mutating func go(_ s: Scene, from f: Form, at t: Double, still: Bool = false) {
        goal = s; start = f; began = still ? -1e9 : t; bends = []
    }
    /// Returns false when more than the size of the panes changes.
    mutating func flow(_ s: Scene, at t: Double) -> Bool {
        guard case .holding(let old) = goal, case .holding(let new) = s, old.count == new.count else { return false }
        bends = old.indices.map { i in
            let now = i < bends.count ? bends[i].at(t) : (off: .zero, speed: .zero)
            return Bend(off: now.off + Self.list(old[i]) - Self.list(new[i]), speed: now.speed, since: t)
        }
        goal = s
        return true
    }
    func opened(_ t: Double) -> Bool { t - began >= Form.duration }
    func settled(_ t: Double) -> Bool { opened(t) && bends.allSatisfy { $0.rests(t) } }
    func form(_ t: Double) -> Form {
        var to = goal.form
        if settled(t) { return to }
        for (i, b) in bends.enumerated() {
            let r = Self.list(to.panes[i].rect) + b.at(t).off
            to.panes[i].rect = CGRect(x: r[0] - r[2] / 2, y: r[1], width: r[2], height: r[3])
        }
        return start.toward(to, (t - began) / Form.duration)
    }
}
