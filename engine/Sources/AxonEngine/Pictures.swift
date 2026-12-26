import AVFoundation
import Accelerate
import ImageIO
import UniformTypeIdentifiers

/// A sound, a picture or a film that belongs to a step of a request.
public struct Media: Equatable, Sendable {
    public enum Kind: String, Sendable {
        case sound = "audio/aac"
        case picture = "image/heic"
        case film = "video/mp4"
    }
    public let kind: Kind, data: Data

    /// Packs a picture again, because the PNG that a model gets is about ten times as large.
    static func picture(_ base64: String) -> Media? {
        guard let d = Data(base64Encoded: base64), let s = CGImageSourceCreateWithData(d as CFData, nil), let i = CGImageSourceCreateImageAtIndex(s, 0, nil) else { return nil }
        let out = NSMutableData()
        guard let to = CGImageDestinationCreateWithData(out, UTType.heic.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(to, i, [kCGImageDestinationLossyCompressionQuality: 0.6] as CFDictionary)
        return CGImageDestinationFinalize(to) ? Media(kind: .picture, data: out as Data) : nil
    }
}

/// Makes a film out of the pictures that a program watches, in memory. Only for one thread.
final class Movie: NSObject, AVAssetWriterDelegate {
    /// How the pixels of a frame arrive: as they are, or packed in runs of equal pixels.
    enum Pixels { case rgba, runs }
    let area: CGSize
    private(set) var frames = 0, bytes = 0, seconds = 0.0
    /// A picture is missing, so what changed since then cannot be drawn until a whole one comes.
    var torn = true
    private var film = Data(), first: Double?
    private let writer = AVAssetWriter(contentType: .mpeg4Movie), input: AVAssetWriterInput, pixels: AVAssetWriterInputPixelBufferAdaptor
    private let width: Int, height: Int
    private var canvas: [UInt8] // BGRA

    /// Nil when the system cannot make one of this size.
    init?(_ area: CGSize) {
        guard area.width >= 1, area.height >= 1, area.width <= 8192, area.height <= 8192 else { return nil }
        self.area = area
        // The codec wants even sizes that are not tiny. The rest stays black.
        width = max(128, Int(area.width) + Int(area.width) % 2); height = max(128, Int(area.height) + Int(area.height) % 2)
        canvas = Array(repeating: 0, count: width * height * 4)
        input = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height, AVVideoCompressionPropertiesKey: [AVVideoQualityKey: 0.6]])
        pixels = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
            ])
        super.init()
        writer.outputFileTypeProfile = .mpeg4AppleHLS
        writer.preferredOutputSegmentInterval = CMTime(seconds: 2, preferredTimescale: 600)
        writer.initialSegmentStartTime = .zero
        writer.delegate = self
        guard writer.canAdd(input) else { return nil }
        writer.add(input)
        guard writer.startWriting() else { return nil }
        writer.startSession(atSourceTime: .zero)
    }
    func assetWriter(_: AVAssetWriter, didOutputSegmentData d: Data, segmentType _: AVAssetSegmentType) { film += d }

    /// Draws what changed and adds the picture. False when it had to be left out.
    func add(_ data: Data, _ format: Pixels, _ box: CGRect, _ time: Double) -> Bool {
        let w = Int(box.width), h = Int(box.height), x = Int(box.minX), y = Int(box.minY)
        guard w > 0, h > 0, x >= 0, y >= 0, x + w <= Int(area.width), y + h <= Int(area.height), w * h * 4 <= canvas.count else { return false }
        if box.size == area { torn = false }
        if torn { return false }
        guard var part = format == .rgba ? data : Self.unpack(data, w * h), part.count == w * h * 4 else { torn = true; return false }
        let row = width * 4
        canvas.withUnsafeMutableBytes { c in
            part.withUnsafeMutableBytes { p in
                var from = vImage_Buffer(data: p.baseAddress, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w * 4)
                var to = vImage_Buffer(data: c.baseAddress! + y * row + x * 4, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: row)
                vImagePermuteChannels_ARGB8888(&from, &to, [2, 1, 0, 3], vImage_Flags(kvImageNoFlags))
            }
        }
        let start = first ?? time, at = time - start
        guard frames == 0 || at > seconds, let pool = pixels.pixelBufferPool else { return false }
        for _ in 0..<200 where !input.isReadyForMoreMediaData { usleep(1000) }
        var b: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &b)
        guard input.isReadyForMoreMediaData, let b else { return false }
        CVPixelBufferLockBaseAddress(b, [])
        let to = CVPixelBufferGetBaseAddress(b)!, n = CVPixelBufferGetBytesPerRow(b)
        canvas.withUnsafeBytes { c in for r in 0..<height { memcpy(to + r * n, c.baseAddress! + r * row, row) } }
        CVPixelBufferUnlockBaseAddress(b, [])
        guard pixels.append(b, withPresentationTime: CMTime(seconds: at, preferredTimescale: 60_000)) else { return false }
        first = start; seconds = at; frames += 1; bytes = film.count
        return true
    }
    /// The whole film.
    func end() -> Media? {
        guard frames > 0 else { writer.cancelWriting(); return nil }
        writer.endSession(atSourceTime: CMTime(seconds: seconds + 0.1, preferredTimescale: 60_000)) // the last picture stays a moment
        input.markAsFinished()
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
        return writer.status == .completed ? Media(kind: .film, data: film) : nil
    }
    /// Each part starts with a number: n for one pixel that repeats n times, or n plus the top bit for n different pixels.
    static func unpack(_ d: Data, _ pixels: Int) -> Data? {
        var out = [UInt32](); out.reserveCapacity(pixels)
        return d.withUnsafeBytes { b in
            let n = b.count / 4
            func at(_ i: Int) -> UInt32 { b.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self) }
            var i = 0
            while i < n {
                let head = at(i), count = Int(head & 0x7FFF_FFFF), plain = head >> 31 == 0
                guard count > 0, out.count + count <= pixels, i + (plain ? 1 : count) < n else { return nil }
                if plain { out.append(contentsOf: repeatElement(at(i + 1), count: count)); i += 2 } else { for k in 1...count { out.append(at(i + k)) }; i += count + 1 }
            }
            return out.count == pixels ? out.withUnsafeBytes { Data($0) } : nil
        }
    }
}
