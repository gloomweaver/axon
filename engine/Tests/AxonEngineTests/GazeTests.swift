import Foundation
import Testing

@testable import AxonEngine

/// Stands in for the camera, and for an eye that looks exactly where it is told to.
private final class FakeEyes: GazeSource, @unchecked Sendable {
    var id = "camera", error: Error?, starts = 0, stops = 0
    var permission: CheckedContinuation<Void, Never>?, asks = false
    private var onFrame: (@Sendable (Result<[Double], GazeProblem>) -> Void)?
    func start(_ f: @escaping @Sendable (Result<[Double], GazeProblem>) -> Void) async throws -> String {
        starts += 1
        if asks { await withCheckedContinuation { permission = $0 } }
        if let error { throw error }
        onFrame = f
        return id
    }
    func stop() { stops += 1 } // frames that were already on their way still arrive
    func send(_ r: Result<[Double], GazeProblem>) { onFrame?(r) }
    static func features(_ p: CGPoint) -> [Double] {
        let x = p.x / 3200, y = p.y / 1400
        return [x * 0.35, y * 0.25, x, y, x * 0.15, y * 0.10, 0.20]
    }
}

@MainActor
private final class Rig {
    static let left = GazeDisplay(id: 1, frame: CGRect(x: -1920, y: 280, width: 1920, height: 1080)), right = GazeDisplay(id: 2, frame: CGRect(x: 0, y: 0, width: 1280, height: 800))
    var time = 100.0
    let eyes = FakeEyes(), file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString)/gaze.json")
    lazy var tracker = make()
    func make() -> GazeTracker {
        let t = GazeTracker(source: eyes, file: file) { [unowned self] in time }
        t.setDisplays([Self.left, Self.right])
        return t
    }
    deinit { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }

    /// Lets the tracker's own tasks run.
    func settle(_ until: () -> Bool = { false }) async {
        for _ in 0..<200 where !until() { await Task.yield() }
    }
    func frame(_ r: Result<[Double], GazeProblem>, after: Double = 0.07) async { time += after; eyes.send(r); await settle() }
    func look(at p: CGPoint, frames: Int = 1) async { for _ in 0..<frames { await frame(.success(FakeEyes.features(p))) } }
    func calibrate() async {
        await settle { tracker.target != nil }
        for _ in 0..<600 { guard let t = tracker.target else { return }; await look(at: t.point) }
    }
    func start() async { tracker.setOn(true); await calibrate() }
}

@Test func gazeModelFindsPointsBetweenItsTargets() throws {
    let displays = [Rig.left, Rig.right], steps = [0.14, 0.5, 0.86]
    let samples = displays.flatMap { d in steps.flatMap { x in steps.map { y in GazeSample(features: FakeEyes.features(d.point(x, fromTop: y)), point: d.point(x, fromTop: y), display: d) } } }
    let check = try #require(GazeModel.check(samples, displays: displays))
    #expect(check.isGood && check.miss < 0.06)
    let model = try #require(GazeModel.fit(samples, in: GazeModel.bounds(displays)))
    let p = Rig.right.point(0.69, fromTop: 0.26), found = try #require(model.predict(FakeEyes.features(p), in: GazeModel.bounds(displays)))
    #expect(hypot(found.x - p.x, found.y - p.y) < 60)
    #expect(model.predict(Array(repeating: 10, count: 7), in: GazeModel.bounds(displays)) == nil) // nothing like the calibration
    // Eyes that do not move give no calibration.
    let still = samples.map { GazeSample(features: Array(repeating: 0.2, count: 7), point: $0.point, display: $0.display) }
    #expect(GazeModel.check(still, displays: displays)?.isGood == false)
}

@MainActor @Test func gazeIsOffUntilSwitchedOn() async {
    let r = Rig()
    await r.settle()
    #expect(!r.tracker.on && r.eyes.starts == 0 && r.tracker.gaze == nil)
    await r.start()
    await r.look(at: CGPoint(x: 640, y: 400), frames: 5)
    #expect(r.tracker.on && r.tracker.gaze.map { hypot($0.point.x - 640, $0.point.y - 400) < 80 } == true)
    r.tracker.setOn(false)
    #expect(r.eyes.stops == 1 && r.tracker.gaze == nil)
    await r.look(at: CGPoint(x: 640, y: 400))
    #expect(r.tracker.gaze == nil) // a late frame changes nothing
}

@MainActor @Test func gazeCalibrationIsKeptForTheSameCameraAndScreens() async throws {
    let r = Rig()
    await r.start()
    let mode = try FileManager.default.attributesOfItem(atPath: r.file.path)[.posixPermissions] as? Int
    #expect(mode == 0o600)
    r.tracker = r.make()
    r.tracker.setOn(true)
    await r.settle()
    #expect(r.tracker.target == nil) // no need to do it again
    r.tracker.setDisplays([Rig.right])
    #expect(!r.tracker.note.isEmpty)
    r.eyes.id = "another camera"
    r.tracker = r.make()
    r.tracker.setOn(true)
    await r.settle { r.tracker.target != nil }
    #expect(r.tracker.target?.number == 1)
}

@MainActor @Test func gazeIsUnknownWithoutEyesOrPictures() async {
    let r = Rig(), p = CGPoint(x: 640, y: 400)
    await r.start()
    await r.look(at: p, frames: 3)
    await r.frame(.failure(.eyes))
    #expect(r.tracker.gaze != nil) // a blink
    await r.frame(.failure(.face), after: 1)
    #expect(r.tracker.gaze == nil && r.tracker.note == GazeProblem.face.rawValue)
    await r.look(at: p)
    #expect(r.tracker.gaze != nil && r.tracker.note.isEmpty)
    r.time += 2
    r.tracker.checkCamera()
    #expect(r.tracker.gaze == nil)
}

@MainActor @Test func gazeNeedsThreeFramesToChangeScreens() async {
    let r = Rig(), there = CGPoint(x: -960, y: 820)
    await r.start()
    await r.look(at: CGPoint(x: 640, y: 400), frames: 3)
    await r.look(at: there, frames: 2)
    #expect(r.tracker.gaze!.point.x > 0)
    await r.look(at: there)
    #expect(r.tracker.gaze!.point.x < 0)
}

@MainActor @Test func gazeStaysOffWithoutPermission() async {
    let r = Rig()
    r.eyes.error = AxonError("Not allowed")
    r.tracker.setOn(true)
    await r.settle { !r.tracker.on }
    #expect(!r.tracker.on && r.tracker.note == "Not allowed")
    // Switched off while macOS still asks.
    r.eyes.error = nil; r.eyes.asks = true
    r.tracker.setOn(true)
    await r.settle { r.eyes.permission != nil }
    r.tracker.setOn(false)
    r.eyes.permission?.resume()
    await r.settle()
    #expect(!r.tracker.on && r.tracker.target == nil)
}

@MainActor @Test func gazeStartsOverWhenEyesDoNotMove() async {
    let r = Rig()
    r.tracker.setOn(true)
    await r.settle { r.tracker.target != nil }
    let hint = r.tracker.target?.hint
    for _ in 0..<600 where r.tracker.target?.number != 18 { await r.look(at: .zero) }
    for _ in 0..<60 where r.tracker.target?.number != 1 { await r.look(at: .zero) }
    #expect(r.tracker.target?.number == 1 && r.tracker.target?.hint != hint && !FileManager.default.fileExists(atPath: r.file.path))
}

@MainActor @Test func escapeEndsAFirstCalibration() async {
    let r = Rig()
    r.tracker.setOn(true)
    await r.settle { r.tracker.target != nil }
    r.tracker.cancelCalibration()
    #expect(!r.tracker.on)
}

/// From camera pictures to points on the screen. A drawing says nothing about how exact it is with a person.
@Test func gazeFollowsTheEyesOfADrawnFace() throws {
    let screen = GazeDisplay(id: 1, frame: CGRect(x: 0, y: 0, width: 1512, height: 982)), eyes = EyeReader(revision: 2, useNeural: false)
    /// The middle of several frames, as in a calibration.
    func features(_ x: Double, _ y: Double) throws -> [Double] {
        let all = try [-3.0, -1.5, 0, 1.5, 3].map { try eyes.read(DrawnFace.frame(look: CGPoint(x: x * 2 - 1, y: 1 - y * 2), shift: $0)).get() }
        return all[0].indices.map { c in all.map { $0[c] }.sorted()[2] }
    }
    let samples = try [0.14, 0.5, 0.86].flatMap { x in try [0.14, 0.5, 0.86].map { y in GazeSample(features: try features(x, y), point: screen.point(x, fromTop: y), display: screen) } }
    let check = try #require(GazeModel.check(samples, displays: [screen])), model = try #require(GazeModel.fit(samples, in: screen.frame))
    #expect(check.isGood, "\(check)")
    for (x, y) in [(0.3, 0.3), (0.7, 0.3), (0.3, 0.7), (0.7, 0.7)] {
        let p = try #require(model.predict(try features(x, y), in: screen.frame, checkRange: false)), at = screen.point(x, fromTop: y), middle = screen.point(0.5, fromTop: 0.5)
        #expect((p.x < middle.x) == (at.x < middle.x) && (p.y < middle.y) == (at.y < middle.y), "looked at \(at), found \(p)")
    }
}

@Test func gazeNetDecodesBinsAndRunsONNX() throws {
    // Bin 45 of 90 (width 4 deg, offset -180) maps to 0 degrees (0 radians).
    var center = [Float](repeating: -20, count: 90)
    center[45] = 20
    #expect(abs(GazeNet.decode(center)) < 1e-4)

    // Bin 60 maps to +60 degrees (+pi/3 radians).
    var right = [Float](repeating: -20, count: 90)
    right[60] = 20
    #expect(abs(GazeNet.decode(right) - (.pi / 3)) < 1e-4)

    let file = Config.modelFile(ModelSpec.gazeModel)
    guard FileManager.default.fileExists(atPath: file.path) else { return }
    let net = try GazeNet(file: file)
    let frame = DrawnFace.frame(look: CGPoint(x: 0.5, y: 0), shift: 0)
    let est = try #require(net.estimate(frame, faceBox: CGRect(x: 0.2, y: 0.2, width: 0.6, height: 0.6)))
    #expect(est.yaw.isFinite && est.pitch.isFinite && abs(est.yaw) <= .pi && abs(est.pitch) <= .pi)
}
