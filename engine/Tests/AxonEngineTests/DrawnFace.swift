import CoreGraphics
import CoreVideo
import Foundation

/// A camera frame with a drawn face, so that the way from a picture to a point on the screen is tested without a camera or a real person.
enum DrawnFace {
    /// `look` is where the eyes point: 0, 0 is straight ahead, 1, 1 is the upper right. `shift` moves the head sideways.
    static func frame(look: CGPoint, shift: Double = 0) -> CVPixelBuffer {
        let w = 1280, h = 720
        var gray = [UInt8](repeating: 0, count: w * h)
        gray.withUnsafeMutableBytes {
            draw(CGContext(data: $0.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)!, look, shift)
        }
        var buffer: CVPixelBuffer!
        CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, nil, &buffer)
        CVPixelBufferLockBaseAddress(buffer, [])
        let y = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!, row = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        gray.withUnsafeBytes { for i in 0..<h { memcpy(y + i * row, $0.baseAddress! + i * w, w) } }
        memset(CVPixelBufferGetBaseAddressOfPlane(buffer, 1)!, 128, CVPixelBufferGetBytesPerRowOfPlane(buffer, 1) * h / 2)
        CVPixelBufferUnlockBaseAddress(buffer, [])
        return buffer
    }

    private static func draw(_ c: CGContext, _ look: CGPoint, _ shift: Double) {
        func gray(_ v: Double) { c.setFillColor(gray: v, alpha: 1); c.setStrokeColor(gray: v, alpha: 1) }
        func oval(_ x: Double, _ y: Double, _ rx: Double, _ ry: Double) { c.fillEllipse(in: CGRect(x: x - rx, y: y - ry, width: rx * 2, height: ry * 2)) }
        func curve(_ a: CGPoint, _ b: CGPoint, over m: CGPoint) { c.move(to: a); c.addQuadCurve(to: b, control: m) }
        gray(0.35); c.fill(CGRect(x: 0, y: 0, width: 1280, height: 720))
        c.translateBy(x: 640 + shift, y: 360); c.scaleBy(x: 0.6, y: 0.6)
        gray(0.15); oval(0, 40, 175, 230)
        gray(0.6); c.fill(CGRect(x: -60, y: -340, width: 120, height: 180))
        gray(0.8); oval(0, -5, 150, 205)
        for x in [-62.0, 62] {
            gray(0.62); oval(x, 42, 42, 24)
            let eye = CGMutablePath()
            eye.move(to: CGPoint(x: x - 32, y: 38))
            eye.addQuadCurve(to: CGPoint(x: x + 32, y: 38), control: CGPoint(x: x, y: 68)); eye.addQuadCurve(to: CGPoint(x: x - 32, y: 38), control: CGPoint(x: x, y: 14))
            c.saveGState()
            c.addPath(eye); c.clip()
            gray(0.95); c.fill(CGRect(x: x - 40, y: 0, width: 80, height: 80))
            gray(0.25); oval(x + look.x * 14, 40 + look.y * 9, 12, 12)
            gray(0.03); oval(x + look.x * 14, 40 + look.y * 9, 6, 6)
            c.restoreGState()
            gray(0.2); c.addPath(eye); c.setLineWidth(3); c.strokePath()
            curve(CGPoint(x: x - 36, y: 82), CGPoint(x: x + 36, y: 82), over: CGPoint(x: x, y: 100)); c.setLineWidth(10); c.strokePath()
        }
        gray(0.5); c.setLineWidth(5)
        c.move(to: CGPoint(x: -8, y: 40)); c.addLine(to: CGPoint(x: -22, y: -40)); c.addQuadCurve(to: CGPoint(x: 22, y: -40), control: CGPoint(x: 0, y: -60)); c.strokePath()
        gray(0.42); curve(CGPoint(x: -50, y: -100), CGPoint(x: 50, y: -100), over: CGPoint(x: 0, y: -80)); c.addQuadCurve(to: CGPoint(x: -50, y: -100), control: CGPoint(x: 0, y: -135)); c.fillPath()
    }
}
