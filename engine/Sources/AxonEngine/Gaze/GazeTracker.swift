import Combine
import Foundation

/// Where the person is looking, in AppKit coordinates. A webcam only gives an area, so `radius` is the typical miss.
public struct Gaze: Equatable, Sendable {
    public let point: CGPoint, radius: CGFloat
}

/// Follows the person's eyes while it is on. It starts switched off each time Axon opens, and only the menu can switch it on:
/// no tool, voice command, setting or control request does.
@MainActor
public final class GazeTracker: ObservableObject {
    /// A dot the person looks at during calibration.
    public struct Target: Equatable { public let display: GazeDisplay, point: CGPoint, number: Int, hint: String }
    private struct Calibration: Codable { let camera: String, displays: [GazeDisplay], model: GazeModel, radius: Double }

    @Published public private(set) var on = false
    /// Nil when it is not clear where the person is looking.
    @Published public private(set) var gaze: Gaze?
    @Published public private(set) var target: Target?
    /// How much of the current target is measured, from 0 to 1.
    @Published public private(set) var progress = 0.0
    /// What is wrong or missing, in words for the person.
    @Published public private(set) var note = ""

    private let source: GazeSource, file: URL, now: () -> Double
    private var displays: [GazeDisplay] = [], camera = "", calibration: Calibration?
    private var run = 0, lastFrame = 0.0, lastEyes = 0.0, watchdog: Task<Void, Never>?
    private var samples: [GazeSample] = [], frames: [[Double]] = [], shown = 0.0, failed = false
    private var jump: (display: UInt32, frames: Int)?

    static let settle = 0.65, framesPerTarget = 13
    private static let dots = [(0.5, 0.5), (0.14, 0.14), (0.86, 0.86), (0.86, 0.14), (0.14, 0.86), (0.5, 0.14), (0.86, 0.5), (0.5, 0.86), (0.14, 0.5)]
    private static let interrupted = "The camera sends no pictures."

    public init(source: GazeSource? = nil, file: URL = Config.state.appendingPathComponent("gaze.json"), now: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime }) {
        self.source = source ?? GazeCamera(); self.file = file; self.now = now
    }

    public func setOn(_ yes: Bool) {
        guard yes != on else { return }
        on = yes; run += 1; note = ""; camera = ""
        guard yes else {
            source.stop(); watchdog?.cancel()
            target = nil; gaze = nil; jump = nil; calibration = nil; samples = []; frames = []
            return
        }
        let mine = run
        Task { [weak self] in
            guard let self else { return }
            do {
                let id = try await source.start { [weak self] r in Task { @MainActor in self?.received(r, mine) } }
                guard run == mine else { source.stop(); return }
                camera = id; lastFrame = now()
                restore()
                if calibration == nil { calibrate() }
                watchdog = Task { [weak self] in
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .seconds(0.5))
                        guard let self else { break }
                        checkCamera()
                    }
                }
            } catch {
                guard run == mine else { return }
                setOn(false)
                note = error.localizedDescription
            }
        }
    }

    /// The person looks at nine dots on each screen.
    public func calibrate() {
        guard on, !camera.isEmpty, !displays.isEmpty else { return }
        gaze = nil; samples = []; note = ""; failed = false
        next()
    }
    public func cancelCalibration() {
        target = nil; samples = []; frames = []
        if calibration == nil { setOn(false) } // nothing to show without one
    }
    /// A calibration belongs to one arrangement of screens.
    public func setDisplays(_ d: [GazeDisplay]) {
        let d = d.sorted { $0.id < $1.id }
        guard d != displays else { return }
        displays = d
        guard on, !camera.isEmpty else { return }
        gaze = nil; target = nil; samples = []; frames = []
        restore()
        if calibration == nil { note = "The screens have changed. Calibrate again." }
    }

    private func restore() {
        calibration = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Calibration.self, from: $0) }.flatMap { $0.camera == camera && $0.displays == displays ? $0 : nil }
    }
    private func next() {
        let all = displays.flatMap { d in Self.dots.map { (d, d.point($0.0, fromTop: $0.1)) } }
        guard samples.count < all.count else { return finish() }
        let (display, point) = all[samples.count]
        frames = []; progress = 0; shown = now()
        let hint = failed ? "That was not clear enough. Once more, with steady light on your face. Escape or a click stops." : "Look at each dot until its ring is full. Escape or a click stops."
        target = Target(display: display, point: point, number: samples.count + 1, hint: samples.isEmpty ? hint : "")
    }
    private func finish() {
        let samples = samples
        self.samples = []
        guard let check = GazeModel.check(samples, displays: displays), check.isGood, let model = GazeModel.fit(samples, in: GazeModel.bounds(displays)) else {
            failed = true
            return next()
        }
        target = nil
        let c = Calibration(camera: camera, displays: displays, model: model, radius: check.radius)
        calibration = c
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(c).write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        } catch { note = "The calibration could not be saved: \(error.localizedDescription)" }
    }

    func checkCamera() {
        guard on, now() - lastFrame > 1.8 else { return }
        gaze = nil; frames = []; progress = 0; note = Self.interrupted
    }

    private func received(_ result: Result<[Double], GazeProblem>, _ from: Int) {
        guard on, from == run else { return }
        lastFrame = now()
        let features: [Double]
        switch result {
        case .failure(let problem):
            // A blink is no reason to hide the circle.
            guard now() - lastEyes > 0.55 else { return }
            gaze = nil; note = problem.rawValue
            if now() - lastEyes > 2 { frames = []; progress = 0 }
            return
        case .success(let f): features = f
        }
        lastEyes = now()
        if let target { return collect(features, target) }
        guard let calibration else { return }
        note = ""
        guard let p = calibration.model.predict(features, in: GazeModel.bounds(displays)), let display = displays.first(where: { $0.frame.contains(p) }) else {
            gaze = nil; note = "Looking away from the screens."
            return
        }
        if let old = gaze, !display.frame.contains(old.point) {
            // One odd frame must not throw the circle onto another screen.
            jump = (display.id, jump?.display == display.id ? jump!.frames + 1 : 1)
            if jump!.frames >= 3 { gaze = Gaze(point: p, radius: calibration.radius); jump = nil }
            return
        }
        jump = nil
        let old = gaze?.point ?? p
        gaze = Gaze(point: CGPoint(x: old.x * 0.62 + p.x * 0.38, y: old.y * 0.62 + p.y * 0.38), radius: calibration.radius)
    }
    private func collect(_ features: [Double], _ target: Target) {
        note = ""
        guard now() - shown >= Self.settle else { return }
        frames.append(features)
        progress = min(1, Double(frames.count) / Double(Self.framesPerTarget))
        guard frames.count >= Self.framesPerTarget else { return }
        let middle = features.indices.map { c in frames.map { $0[c] }.sorted()[frames.count / 2] }
        samples.append(GazeSample(features: middle, point: target.point, display: target.display))
        next()
    }
}
