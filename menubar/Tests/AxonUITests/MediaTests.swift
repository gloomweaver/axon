import AVFoundation
import Testing

@testable import AxonUI

/// The player gets a film from memory, so that no copy of it is left on the disk.
@Test func aFilmPlaysFromMemory() async throws {
    let f = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mp4")
    defer { try? FileManager.default.removeItem(at: f) }
    let w = try AVAssetWriter(outputURL: f, fileType: .mp4),
        i = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 128, AVVideoHeightKey: 128])
    let a = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: i, sourcePixelBufferAttributes: nil)
    w.add(i); #expect(w.startWriting()); w.startSession(atSourceTime: .zero)
    for n in 0..<10 {
        var b: CVPixelBuffer?
        CVPixelBufferCreate(nil, 128, 128, kCVPixelFormatType_32BGRA, nil, &b)
        while !i.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
        #expect(a.append(try #require(b), withPresentationTime: CMTime(value: Int64(n), timescale: 10)))
    }
    i.markAsFinished(); await w.finishWriting()
    let film = FilmSource(try Data(contentsOf: f))
    try FileManager.default.removeItem(at: f)
    #expect(abs(try await film.asset.load(.duration).seconds - 1) < 0.2)
    #expect(try await AVAssetImageGenerator(asset: film.asset).image(at: .zero).image.width == 128)
}
