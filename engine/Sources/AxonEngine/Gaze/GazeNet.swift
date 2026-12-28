import CoreImage
import CoreVideo
import Foundation

// Runs MobileGaze (https://github.com/yakhyo/gaze-estimation), © 2025 Yakhyokhuja Valikhujaev, MIT. See THIRD_PARTY_NOTICES.md.

/// Estimates 3D gaze angles (yaw, pitch in radians) directly from a cropped face image using an ONNX neural network.
final class GazeNet {
    static let inputSize = 448
    private static let bins = 90, binWidth = 4.0, angleOffset = 180.0
    private static let mean: (Float, Float, Float) = (0.485, 0.456, 0.406)
    private static let std: (Float, Float, Float) = (0.229, 0.224, 0.225)

    private let model: Model
    private let context = CIContext(options: [.useSoftwareRenderer: false])
    private let colorSpace = CGColorSpaceCreateDeviceRGB()
    private var rgba: [UInt8]
    private var tensor: [Float]

    init(file: URL = Config.modelFile(ModelSpec.gazeModel)) throws {
        model = try Model(file)
        let n = Self.inputSize * Self.inputSize
        rgba = [UInt8](repeating: 0, count: n * 4)
        tensor = [Float](repeating: 0, count: n * 3)
    }

    /// Crops the face (Vision normalized bottom-left coordinates) from `frame` and returns `(yaw, pitch)` in radians.
    func estimate(_ frame: CVPixelBuffer, faceBox: CGRect) -> (yaw: Double, pitch: Double)? {
        let image = CIImage(cvPixelBuffer: frame)
        let extent = image.extent
        guard extent.width > 0, extent.height > 0 else { return nil }

        // Vision's face box is slightly tighter than RetinaFace's; add a small 10% margin and clamp to the frame.
        let raw = CGRect(
            x: faceBox.minX * extent.width,
            y: faceBox.minY * extent.height,
            width: faceBox.width * extent.width,
            height: faceBox.height * extent.height
        )
        let crop = raw.insetBy(dx: -raw.width * 0.10, dy: -raw.height * 0.10).intersection(extent).integral
        guard !crop.isNull, crop.width >= 16, crop.height >= 16 else { return nil }

        let size = Self.inputSize
        let scaled = image
            .cropped(to: crop)
            .transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY))
            .transformed(by: CGAffineTransform(scaleX: CGFloat(size) / crop.width, y: CGFloat(size) / crop.height))

        rgba.withUnsafeMutableBytes { buf in
            guard let base = buf.baseAddress else { return }
            context.render(
                scaled,
                toBitmap: base,
                rowBytes: size * 4,
                bounds: CGRect(x: 0, y: 0, width: size, height: size),
                format: .RGBA8,
                colorSpace: colorSpace
            )
        }

        // CIContext renders bottom-up; flip vertically to top-down NCHW with ImageNet normalization.
        let plane = size * size
        let inv255: Float = 1.0 / 255.0
        for y in 0..<size {
            let srcRow = (size - 1 - y) * size * 4
            let dstRow = y * size
            for x in 0..<size {
                let p = srcRow + x * 4
                let i = dstRow + x
                tensor[i] = (Float(rgba[p]) * inv255 - Self.mean.0) / Self.std.0
                tensor[plane + i] = (Float(rgba[p + 1]) * inv255 - Self.mean.1) / Self.std.1
                tensor[2 * plane + i] = (Float(rgba[p + 2]) * inv255 - Self.mean.2) / Self.std.2
            }
        }

        guard let out = try? model.run([(nil, .floats(tensor, [1, 3, Int64(size), Int64(size)]))], sizes: [Self.bins, Self.bins]),
              out.count == 2, out[0].count == Self.bins, out[1].count == Self.bins
        else { return nil }

        let yaw = Self.decode(out[0]), pitch = Self.decode(out[1])
        guard yaw.isFinite, pitch.isFinite else { return nil }
        return (yaw, pitch)
    }

    static func decode(_ logits: [Float]) -> Double {
        guard let top = logits.max() else { return 0 }
        var sum = 0.0, weighted = 0.0
        for (i, v) in logits.enumerated() {
            let w = exp(Double(v - top))
            sum += w
            weighted += w * Double(i)
        }
        guard sum > 0 else { return 0 }
        return ((weighted / sum) * binWidth - angleOffset) * .pi / 180.0
    }
}
