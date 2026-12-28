import AVFoundation
import SoundAnalysis

/// Listens for a few kinds of sound with the classifier that is part of macOS. It gets the microphone's sound after the
/// Mac's own sound was removed, and that own sound as a second opinion: a snap in a video is in both.
public final class SoundWatch: @unchecked Sendable {
    /// Every sound the classifier can tell apart, such as `finger_snapping`.
    public static let known: Set<String> = Set((try? SNClassifySoundRequest(classifierIdentifier: .version1))?.knownClassifications ?? [])
    /// Seconds of sound per look.
    static let window = 0.75
    /// How sure the classifier has to be. Water drops, glass and crackling often pass for a snap at 0.8, and claps are seldom mistaken.
    static func sure(_ sound: String) -> Double { ["finger_snapping", "knock"].contains(sound) ? 0.9 : 0.8 }
    /// Less than this in the speakers' own sound already means that the Mac made it.
    static let doubt = 0.05
    private static let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!

    private let queue = DispatchQueue(label: "axon.sounds", qos: .utility)
    private var sounds: Set<String> = [], analyzer: SNAudioStreamAnalyzer?, results = Results(), at: AVAudioFramePosition = 0
    /// The last seconds of what the speakers played, up to the same moment as the microphone.
    private var played: [Float] = [], blind = false
    /// Until when a sound counts as the same one, in samples.
    private var holds: [String: AVAudioFramePosition] = [:]
    /// Called with the sound's name. Not on the main thread.
    public var onHeard: @Sendable (String) -> Void = { _ in }
    /// Called when a sound was left out because the Mac may have made it.
    public var onOwn: @Sendable (String) -> Void = { _ in }
    public init() {}

    private final class Results: NSObject, SNResultsObserving {
        var new: [SNClassificationResult] = []
        func request(_ request: SNRequest, didProduce result: SNResult) { if let r = result as? SNClassificationResult { new.append(r) } }
    }

    /// Replaces the sounds to wait for. With none, the classifier is not loaded and nothing is computed.
    public func listen(for s: Set<String>) {
        queue.async { [self] in
            guard s != sounds else { return }
            sounds = s
            if s.isEmpty { reset() }
        }
    }
    /// Forgets what was heard so far, such as while the microphone is muted.
    public func pause() { queue.async { self.reset() } }
    private func reset() { analyzer = nil; results = Results(); at = 0; played = []; holds = [:] }

    /// The next piece of sound. `speaker` is what the Mac played meanwhile, or nil when that is not known.
    /// `playing` says whether the Mac may be audible without `speaker` showing it. Nothing is reported then.
    public func push(_ clean: PCM, speaker: [Float]?, playing: Bool = false) {
        queue.async { [self] in
            guard !sounds.isEmpty, !clean.isEmpty else { return }
            do { try look(clean, speaker, playing) } catch { reset() }
        }
    }
    /// Waits until everything pushed so far was looked at.
    func drain() { queue.sync {} }

    private func look(_ clean: PCM, _ speaker: [Float]?, _ playing: Bool) throws {
        if analyzer == nil { analyzer = try Self.analyzer(results) }
        analyzer?.analyze(Self.buffer(clean.map { Float($0) / 32768 }), atAudioFramePosition: at)
        at += AVAudioFramePosition(clean.count)
        played += speaker ?? [Float](repeating: 0, count: clean.count)
        if played.count > 4 * 16_000 { played.removeFirst(played.count - 3 * 16_000) }
        blind = playing
        let found = results.new
        results.new = []
        for r in found {
            let end = AVAudioFramePosition((r.timeRange.end.seconds * 16_000).rounded())
            for s in sounds {
                guard let c = r.classification(forIdentifier: s)?.confidence, c >= Self.sure(s) / 2 else { continue }
                let held = holds[s].map { end < $0 } ?? false
                guard held || c >= Self.sure(s) else { continue }
                // A sound that goes on counts once. It has to be gone for a second before it counts again.
                holds[s] = end + 16_000 + 8_000
                if held { continue }
                if try own(s, end) { onOwn(s) } else { onHeard(s) }
            }
        }
    }
    /// Whether the Mac made this sound itself. In doubt it did, because a missed snap costs less than one nobody made.
    private func own(_ sound: String, _ end: AVAudioFramePosition) throws -> Bool {
        if blind { return true }
        let late = max(0, Int(at - end)), length = Int((Self.window + 0.5) * 16_000)
        let part = Array(played.dropLast(late).suffix(length))
        guard part.contains(where: { abs($0) > 30 }) else { return false } // -60 dB
        let seen = Results()
        let a = try Self.analyzer(seen)
        a.analyze(Self.buffer(part.map { $0 / 32768 }), atAudioFramePosition: 0)
        a.completeAnalysis()
        return seen.new.contains { ($0.classification(forIdentifier: sound)?.confidence ?? 0) >= Self.doubt }
    }

    private static func analyzer(_ to: Results) throws -> SNAudioStreamAnalyzer {
        let a = SNAudioStreamAnalyzer(format: format), r = try SNClassifySoundRequest(classifierIdentifier: .version1)
        r.windowDuration = CMTime(seconds: window, preferredTimescale: 16_000); r.overlapFactor = 0.75
        try a.add(r, withObserver: to)
        return a
    }
    private static func buffer(_ s: [Float]) -> AVAudioPCMBuffer {
        let b = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(s.count))!
        b.frameLength = AVAudioFrameCount(s.count)
        s.withUnsafeBufferPointer { b.floatChannelData![0].update(from: $0.baseAddress!, count: s.count) }
        return b
    }
}
