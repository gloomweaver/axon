import CoreVideo
import Vision

// Adapted from GazeMirror (https://github.com/jscholler/GazeMirror), © 2026 Jerome Scholler, MIT, whose pupil finder adapts
// GazeTracking (https://github.com/antoinelame/GazeTracking), © 2019 Antoine Lamé, MIT. See THIRD_PARTY_NOTICES.md.

/// Why a camera frame gave no eye position. Shown to the person.
public enum GazeProblem: String, Error, Sendable {
    case face = "No face in view. Face the camera."
    case several = "More than one face in view."
    case eyes = "Eyes unclear. Move closer or add light."
}

/// Measures the eyes and the head in a camera frame. The frame itself is not kept.
final class EyeReader {
    /// Finds the face first, because on its own the landmarks request gives no pitch, and the yaw only in coarse steps.
    private let find = VNDetectFaceRectanglesRequest(), request = VNDetectFaceLandmarksRequest()
    private let useNeural: Bool
    private var net: GazeNet?, netTried = false
    /// Revision 3 measures the angles. Tests use revision 2, which also takes a drawing for a face.
    init(revision: Int = VNDetectFaceRectanglesRequestRevision3, useNeural: Bool = true) {
        find.revision = revision
        self.useNeural = useNeural
    }

    var isNeural: Bool { loadNet() != nil }

    private func loadNet() -> GazeNet? {
        guard useNeural else { return nil }
        if let net { return net }
        guard !netTried else { return nil }
        let file = Config.modelFile(ModelSpec.gazeModel)
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        netTried = true
        net = try? GazeNet(file: file)
        return net
    }

    /// Gaze angles (from MobileGaze when available, otherwise roll-normalized pupil offset), head yaw and pitch, and face position/size.
    func read(_ frame: CVPixelBuffer) -> Result<[Double], GazeProblem> {
        let handler = VNImageRequestHandler(cvPixelBuffer: frame, orientation: .up)
        try? handler.perform([find])
        let faces = find.results?.filter { $0.confidence >= 0.5 && $0.boundingBox.width >= 0.08 } ?? []
        guard let face = faces.first else { return .failure(.face) }
        guard faces.count == 1 else { return .failure(.several) }
        request.inputFaceObservations = [face]
        try? handler.perform([request])
        guard let marks = request.results?.first?.landmarks else { return .failure(.eyes) }
        let box = face.boundingBox
        let yaw = face.yaw?.doubleValue ?? 0, pitch = face.pitch?.doubleValue ?? 0

        if let net = loadNet() {
            // Still check eye openness so blinks do not corrupt calibration or tracking.
            guard hasOpenEye(marks, box, frame), let g = net.estimate(frame, faceBox: box) else { return .failure(.eyes) }
            return .success([g.yaw, g.pitch, yaw, pitch, box.midX, box.midY, box.width])
        }

        guard CVPixelBufferLockBaseAddress(frame, .readOnly) == kCVReturnSuccess else { return .failure(.eyes) }
        defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
        guard let image = Brightness(frame) else { return .failure(.eyes) }
        let roll = face.roll?.doubleValue ?? 0
        let eyes = [(marks.leftEye, marks.leftPupil), (marks.rightEye, marks.rightPupil)].compactMap { eye($0, pupil: $1, box, roll, image) }
        guard !eyes.isEmpty else { return .failure(.eyes) }
        let n = Double(eyes.count)
        return .success([
            eyes.reduce(0) { $0 + $1.x } / n, eyes.reduce(0) { $0 + $1.y } / n, yaw, pitch, box.midX, box.midY, box.width,
        ])
    }

    private func hasOpenEye(_ marks: VNFaceLandmarks2D, _ face: CGRect, _ frame: CVPixelBuffer) -> Bool {
        let w = Double(CVPixelBufferGetWidth(frame)), h = Double(CVPixelBufferGetHeight(frame))
        func open(_ outline: VNFaceLandmarkRegion2D?) -> Bool {
            let pts = outline?.normalizedPoints.map { CGPoint(x: (face.minX + $0.x * face.width) * w, y: (1 - face.minY - $0.y * face.height) * h) } ?? []
            guard let left = pts.min(by: { $0.x < $1.x }), let right = pts.max(by: { $0.x < $1.x }),
                  let low = pts.map(\.y).min(), let high = pts.map(\.y).max() else { return false }
            let width = hypot(right.x - left.x, right.y - left.y)
            return width >= 10 && (high - low) / width > 0.14
        }
        return open(marks.leftEye) || open(marks.rightEye)
    }

    /// Where the pupil is, measured from the middle of the eye in eye widths and un-rotated by head roll. Nil for a closed eye.
    private func eye(_ outline: VNFaceLandmarkRegion2D?, pupil: VNFaceLandmarkRegion2D?, _ face: CGRect, _ roll: Double, _ image: Brightness) -> CGPoint? {
        func pixel(_ p: CGPoint) -> CGPoint { CGPoint(x: (face.minX + p.x * face.width) * Double(image.width), y: (1 - face.minY - p.y * face.height) * Double(image.height)) }
        let points = outline?.normalizedPoints.map(pixel) ?? []
        guard let left = points.min(by: { $0.x < $1.x }), let right = points.max(by: { $0.x < $1.x }), let low = points.map(\.y).min(), let high = points.map(\.y).max() else { return nil }
        let width = hypot(right.x - left.x, right.y - left.y)
        guard width >= 10, (high - low) / width > 0.14 else { return nil }
        let found = pupil?.normalizedPoints.first.map(pixel), seed = found ?? CGPoint(x: (left.x + right.x) / 2, y: (low + high) / 2)
        let dark = image.pupil(near: seed, outline: points, eyeWidth: width)
        guard found != nil || dark != nil else { return nil }
        let at = dark.map { CGPoint(x: seed.x * 0.55 + $0.x * 0.45, y: seed.y * 0.55 + $0.y * 0.45) } ?? seed
        let dx = (at.x - (left.x + right.x) / 2) / width, dy = (at.y - (low + high) / 2) / width
        let c = cos(-roll), s = sin(-roll)
        return CGPoint(x: dx * c - dy * s, y: dx * s + dy * c)
    }
}

/// The brightness plane of a locked camera frame.
struct Brightness {
    private let data: UnsafePointer<UInt8>, stride: Int
    let width: Int, height: Int

    init?(_ buffer: CVPixelBuffer) {
        guard let address = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return nil }
        data = UnsafeRawPointer(address).assumingMemoryBound(to: UInt8.self)
        width = CVPixelBufferGetWidthOfPlane(buffer, 0); height = CVPixelBufferGetHeightOfPlane(buffer, 0); stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
    }

    /// The middle of the darkest quarter of the eye, which is the pupil and iris.
    func pupil(near seed: CGPoint, outline: [CGPoint], eyeWidth: CGFloat) -> CGPoint? {
        guard eyeWidth >= 12, !outline.isEmpty else { return nil }
        let eye = CGMutablePath()
        eye.addLines(between: outline)
        eye.closeSubpath()
        let bounds = eye.boundingBoxOfPath.insetBy(dx: 1, dy: 0)
        let search = bounds.intersection(CGRect(x: seed.x - eyeWidth * 0.30, y: bounds.minY, width: eyeWidth * 0.60, height: bounds.height))
        guard !search.isNull, search.width > 2, search.height > 2 else { return nil }
        let left = max(1, Int(search.minX.rounded(.up))), right = min(width - 2, Int(search.maxX.rounded(.down)))
        let top = max(1, Int(search.minY.rounded(.up))), bottom = min(height - 2, Int(search.maxY.rounded(.down)))
        guard left <= right, top <= bottom else { return nil }

        var pixels: [(point: CGPoint, value: Int)] = []
        for y in top...bottom {
            for x in left...right {
                let p = CGPoint(x: CGFloat(x) + 0.5, y: CGFloat(y) + 0.5)
                guard eye.contains(p) else { continue }
                let i = y * stride + x
                pixels.append((p, (Int(data[i]) * 4 + Int(data[i - 1]) + Int(data[i + 1]) + Int(data[i - stride]) + Int(data[i + stride])) / 8))
            }
        }
        guard pixels.count >= 12 else { return nil }
        let levels = pixels.map(\.value).sorted(), threshold = levels[levels.count / 4]
        guard levels[levels.count * 3 / 4] - threshold >= 8 else { return nil }
        var middle = CGPoint.zero, total = 0.0
        for p in pixels where p.value <= threshold {
            let distance = hypot(p.point.x - seed.x, p.point.y - seed.y) / eyeWidth
            let weight = Double(threshold - p.value + 3) * exp(-18 * distance * distance)
            middle.x += p.point.x * weight; middle.y += p.point.y * weight; total += weight
        }
        return total > 0 ? CGPoint(x: middle.x / total, y: middle.y / total) : nil
    }
}
