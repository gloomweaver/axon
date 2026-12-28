import AVFoundation

/// Where eye measurements come from. Tests stand in for the camera.
public protocol GazeSource: AnyObject {
    /// Returns the id of the camera, because a calibration belongs to one camera.
    func start(_ onFrame: @escaping @Sendable (Result<[Double], GazeProblem>) -> Void) async throws -> String
    func stop()
}

/// Measures the eyes in each camera frame and drops the frame. Nothing is saved or sent.
final class GazeCamera: NSObject, GazeSource, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private static let perSecond = 15.0
    // Everything below is only used on this queue.
    private let queue = DispatchQueue(label: "axon.gaze", qos: .userInitiated)
    private let eyes = EyeReader()
    private var session: AVCaptureSession?, onFrame: (@Sendable (Result<[Double], GazeProblem>) -> Void)?
    private var run = 0, last = 0.0

    func start(_ onFrame: @escaping @Sendable (Result<[Double], GazeProblem>) -> Void) async throws -> String {
        let mine = queue.sync {
            run += 1; return run
        }
        let denied = AxonError("Allow the camera for Axon in System Settings, Privacy & Security, Camera.")
        guard await AVCaptureDevice.requestAccess(for: .video) else { throw denied }
        return try await withCheckedThrowingContinuation { k in
            queue.async {
                // Switched off while macOS was asking for permission.
                guard self.run == mine else { return k.resume(throwing: CancellationError()) }
                k.resume(with: Result { try self.open(onFrame) })
            }
        }
    }
    func stop() {
        queue.async {
            self.run += 1; self.close()
        }
    }

    private func close() { session?.stopRunning(); session = nil; onFrame = nil }
    private func open(_ onFrame: @escaping @Sendable (Result<[Double], GazeProblem>) -> Void) throws -> String {
        close()
        let session = AVCaptureSession(), output = AVCaptureVideoDataOutput()
        let camera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .unspecified) ?? AVCaptureDevice.default(for: .video)
        guard let camera, let input = try? AVCaptureDeviceInput(device: camera), session.canAddInput(input), session.canAddOutput(output) else {
            throw AxonError("No camera found. Is the lid open?")
        }
        output.alwaysDiscardsLateVideoFrames = true
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
        output.setSampleBufferDelegate(self, queue: queue)
        if session.canSetSessionPreset(.hd1280x720) { session.sessionPreset = .hd1280x720 }
        session.addInput(input); session.addOutput(output)
        session.startRunning()
        guard session.isRunning else { throw AxonError("The camera did not start.") }
        self.session = session; self.onFrame = onFrame
        return eyes.isNeural ? "\(camera.uniqueID)+neural" : camera.uniqueID
    }

    func captureOutput(_: AVCaptureOutput, didOutput sample: CMSampleBuffer, from _: AVCaptureConnection) {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - last >= 0.9 / Self.perSecond, let onFrame, let frame = CMSampleBufferGetImageBuffer(sample) else { return }
        last = now
        onFrame(eyes.read(frame))
    }
}
