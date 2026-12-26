import AVFoundation
import Foundation
import Speech

/// Turns a phrase into text, on this Mac.
public protocol Recognizer: Sendable {
    /// Quick enough to read a phrase again and again while it is spoken.
    var live: Bool { get }
    func transcribe(_ pcm: PCM) async throws -> String
    func stop()
}
extension Whisper: Recognizer { public var live: Bool { false } }

/// The recognizer in macOS 26 and later. It needs no permission for speech recognition, and macOS keeps its models.
@available(macOS 26, *)
public final class AppleSpeech: Recognizer {
    public let live = true
    private let locale: Locale, format: AVAudioFormat
    private init(_ l: Locale, _ f: AVAudioFormat) { locale = l; format = f }

    /// The language this Mac is set to, if Apple's recognizer reads it. It reads one language, and turns others into words of that one.
    static func locale(near current: Locale = .current) async -> Locale? {
        guard SpeechTranscriber.isAvailable, let l = await SpeechTranscriber.supportedLocale(equivalentTo: current), l.language.languageCode == current.language.languageCode else { return nil }
        return l
    }
    /// Gets the language from Apple first when this Mac does not have it yet.
    public static func start(_ locale: Locale) async throws -> AppleSpeech {
        let t = module(locale)
        if let r = try await AssetInventory.assetInstallationRequest(supporting: [t]) { try await r.downloadAndInstall() }
        guard let f = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [t]), f.sampleRate == 16_000, f.commonFormat == .pcmFormatInt16, f.channelCount == 1 else {
            throw AxonError("Apple's speech recognition does not take the microphone's format.")
        }
        let s = AppleSpeech(locale, f)
        _ = try await s.transcribe(PCM(repeating: 0, count: 16_000)) // loads the model, so that the first command does not wait
        return s
    }
    private static func module(_ l: Locale) -> SpeechTranscriber { SpeechTranscriber(locale: l, transcriptionOptions: [], reportingOptions: [], attributeOptions: []) }

    public func transcribe(_ pcm: PCM) async throws -> String {
        guard !pcm.isEmpty, let b = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(pcm.count)), let to = b.int16ChannelData?[0] else { return "" }
        pcm.withUnsafeBufferPointer { to.update(from: $0.baseAddress!, count: pcm.count) }
        b.frameLength = AVAudioFrameCount(pcm.count)
        let t = Self.module(locale), analyzer = SpeechAnalyzer(modules: [t], options: .init(priority: .userInitiated, modelRetention: .processLifetime))
        async let text = t.results.reduce(into: "") { $0 += String($1.text.characters) }
        let input = AnalyzerInput(buffer: b)
        _ = try await analyzer.analyzeSequence(
            AsyncStream {
                $0.yield(input); $0.finish()
            })
        try await analyzer.finalizeAndFinishThroughEndOfInput()
        return try await text.trimmed
    }
    public func stop() {}
}

public enum SpeechChoice: String, CaseIterable, Sendable { case whisper, apple }

private struct SpeechRecognizer: Recognizer {
    let speech: Speech
    var live: Bool { false }
    func transcribe(_ pcm: PCM) async throws -> String { try await speech.transcribe(pcm) }
    func stop() { Task { await speech.stop() } }
}

/// Whisper is the default. It understands accents and other languages better, and the name "Axon" much better.
public func startRecognizer(_ choice: SpeechChoice, log: (String) -> Void = { _ in }) async throws -> any Recognizer {
    if choice == .apple {
        if #available(macOS 26, *), let l = await AppleSpeech.locale() {
            do { return try await AppleSpeech.start(l) } catch { log("Apple's speech recognition did not start, so whisper listens: \(error.localizedDescription)") }
        } else {
            log("Apple's speech recognition does not support this Mac's language or macOS version, so whisper listens.")
        }
    }
    return SpeechRecognizer(speech: try await Speech.start())
}
