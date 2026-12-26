import CoreMedia
import Foundation
import ScreenCaptureKit

/// A running stream of pictures of one window, or of an area in it. Only what changed is handed out, so that a program can follow a window closely.
final class FrameStream: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    /// A changed part. Positions count from the top left corner of the area. time is when macOS showed it, on the clock of `now`.
    struct Change { var x = 0, y = 0, width = 0, height = 0, rgba = Data(), time = 0.0, skipped = 0 }

    static let topRate = 60
    static var now: Double { CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock())) }

    let area: CGRect
    private let width: Int, height: Int
    private let lock = NSCondition()
    private var stream: SCStream?, config = SCStreamConfiguration(), window: CGWindowID = 0, restarts = 0
    private var newest: [UInt32] = [], given: [UInt32] = [], time = 0.0, count = 0, seen = 0, ended: String?
    private(set) var asked = Date()

    /// area counts from the top left corner of the window. Without one it is the whole window.
    init(_ app: AppInfo, area: CGRect?, fps: Int) throws {
        guard CGPreflightScreenCaptureAccess() else { throw ToolError("Screen Recording permission is not granted.") }
        guard let w = Screen.window(of: app.pid) else { throw ToolError("\(app.name) has no window to capture.") }
        let all = CGRect(origin: .zero, size: w.frame.size)
        self.area = (area ?? all).integral.intersection(all)
        guard self.area.width >= 2, self.area.height >= 2 else { throw ToolError("The area is outside the window.") }
        width = Int(self.area.width); height = Int(self.area.height)
        super.init()
        window = w.id
        config.width = width; config.height = height; config.sourceRect = self.area
        config.pixelFormat = kCVPixelFormatType_32BGRA; config.colorSpaceName = CGColorSpace.sRGB
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(min(Self.topRate, max(1, fps))))
        config.queueDepth = 4; config.showsCursor = false; config.ignoreShadowsSingleWindow = true
        try start()
    }

    private func start() throws {
        let started = try Screen.wait(15) { [self] in
            guard let s = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true).windows.first(where: { $0.windowID == window }) else { throw ToolError("The window is gone.") }
            let stream = SCStream(filter: SCContentFilter(desktopIndependentWindow: s), configuration: config, delegate: self)
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: DispatchQueue(label: "axon.frames", qos: .userInteractive))
            try await stream.startCapture()
            return stream
        }
        let late = lock.withLock { () -> Bool in
            if ended == nil { stream = started }
            return ended != nil
        }
        if late { started.stopCapture { _ in } }
    }

    func stop() {
        lock.withLock {
            ended = ended ?? "The stream was stopped."; lock.broadcast()
        }
        lock.withLock { stream }?.stopCapture { _ in }
    }
    /// macOS sometimes interrupts a stream for no reason that a program could do something about.
    func stream(_: SCStream, didStopWithError error: Error) {
        let again = lock.withLock { () -> Bool in
            restarts += 1; return ended == nil && restarts <= 3
        }
        Thread.detachNewThread { [self] in
            if again { usleep(200_000); if (try? start()) != nil { return } }
            lock.withLock {
                ended = ended ?? error.localizedDescription; lock.broadcast()
            }
        }
    }

    func stream(_: SCStream, didOutputSampleBuffer b: CMSampleBuffer, of _: SCStreamOutputType) {
        guard let info = (CMSampleBufferGetSampleAttachmentsArray(b, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first, info[.status] as? Int == SCFrameStatus.complete.rawValue,
            let p = b.imageBuffer, CVPixelBufferLockBaseAddress(p, .readOnly) == kCVReturnSuccess
        else { return }
        defer { CVPixelBufferUnlockBaseAddress(p, .readOnly) }
        guard let from = CVPixelBufferGetBaseAddress(p), CVPixelBufferGetWidth(p) == width, CVPixelBufferGetHeight(p) == height else { return }
        let row = CVPixelBufferGetBytesPerRow(p), n = width * 4
        let pixels = [UInt32](unsafeUninitializedCapacity: width * height) { to, filled in
            for y in 0..<height { memcpy(UnsafeMutableRawPointer(to.baseAddress! + y * width), from + y * row, n) }
            filled = width * height
        }
        lock.withLock {
            newest = pixels; time = CMTimeGetSeconds(b.presentationTimeStamp); count += 1; lock.broadcast()
        }
    }

    /// Waits until something in the area changed since the last call. The first call returns the whole area. nil when nothing changed in time.
    func next(wait seconds: Double, cancel: Cancellation) throws -> Change? {
        lock.lock(); defer { lock.unlock() }
        asked = Date()
        let end = Date(timeIntervalSinceNow: seconds)
        var looked = seen
        while true {
            if let ended { throw ToolError("There are no more pictures. \(ended)") }
            if count > looked {
                looked = count
                if let c = change() {
                    given = newest; seen = count
                    return c
                }
            }
            if cancel.isCancelled || !lock.wait(until: min(end, Date(timeIntervalSinceNow: 0.2))), Date() >= end || cancel.isCancelled { return nil }
        }
    }

    private func change() -> Change? {
        var left = 0, top = 0, right = width - 1, bottom = height - 1
        if !given.isEmpty {
            left = width; top = height; right = -1; bottom = -1
            newest.withUnsafeBufferPointer { a in
                given.withUnsafeBufferPointer { b in
                    for y in 0..<height {
                        let r = y * width
                        if memcmp(a.baseAddress! + r, b.baseAddress! + r, width * 4) == 0 { continue }
                        for x in 0..<width where a[r + x] != b[r + x] && Self.differ(a[r + x], b[r + x]) {
                            left = min(left, x); right = max(right, x); top = min(top, y); bottom = y
                        }
                    }
                }
            }
            if right < 0 { return nil }
        }
        var c = Change(x: left, y: top, width: right - left + 1, height: bottom - top + 1, time: time, skipped: given.isEmpty ? 0 : count - seen - 1)
        var out = [UInt32](); out.reserveCapacity(c.width * c.height)
        for y in top...bottom {
            for p in newest[(y * width + left)...(y * width + right)] { out.append((p & 0xFF00_FF00) | (p & 0xFF) << 16 | (p >> 16) & 0xFF) } // BGRA to RGBA
        }
        c.rgba = out.withUnsafeBytes { Data($0) }
        return c
    }
    /// Small differences in color are noise.
    private static func differ(_ a: UInt32, _ b: UInt32) -> Bool {
        for s: UInt32 in [0, 8, 16] where abs(Int((a >> s) & 0xFF) - Int((b >> s) & 0xFF)) > 12 { return true }
        return false
    }
}
