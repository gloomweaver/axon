import Foundation
import WhisperKit

/// Something that turns a phrase into text.
protocol SpeechModel: Sendable {
    func transcribe(_ pcm: PCM) async throws -> String
    func stop()
}
extension Whisper: SpeechModel {}

/// Whisper on the Neural Engine, which leaves the GPU to the language model.
final class NeuralWhisper: SpeechModel, @unchecked Sendable {
    private let kit: WhisperKit, prompt: [Int]
    private init(_ k: WhisperKit, _ p: [Int]) { kit = k; prompt = p }

    /// Loads the model. The first time, and again after an update of macOS, Core ML prepares it for this Mac, which takes minutes.
    static func start(_ folder: URL) async throws -> NeuralWhisper {
        // Without a folder for the tokenizer, WhisperKit looks in Documents, and macOS would ask the person about that.
        let k = try await WhisperKit(
            WhisperKitConfig(
                modelFolder: folder.path, tokenizerFolder: folder, computeOptions: .init(audioEncoderCompute: .cpuAndNeuralEngine, textDecoderCompute: .cpuAndNeuralEngine),
                verbose: false, logLevel: .error, load: true, download: false))
        guard let t = k.tokenizer else { throw AxonError("The speech model for the Neural Engine has no tokenizer.") }
        return NeuralWhisper(k, t.encode(text: " " + WakePhrase.axon.text + ".").filter { $0 < t.specialTokens.specialTokenBegin })
    }
    func transcribe(_ pcm: PCM) async throws -> String {
        let sound = pcm.map { Float($0) / 32768 }, (text, language) = try await read(sound, nil)
        return await Whisper.languages.contains(language) ? text : try await read(sound, "en").0
    }
    private func read(_ sound: [Float], _ language: String?) async throws -> (String, String) {
        let o = DecodingOptions(language: language, detectLanguage: language == nil, skipSpecialTokens: true, withoutTimestamps: true, promptTokens: prompt)
        let r = try await kit.transcribe(audioArray: sound, decodeOptions: o)
        return (Whisper.words(r.map(\.text).joined(separator: " ")), r.first?.language ?? "en")
    }
    func stop() {}
}

/// Hears with the Neural Engine when it can, and with whisper-server on the GPU until then.
public actor Speech {
    typealias Start = @Sendable () async throws -> SpeechModel
    private let server: Start
    private var model: SpeechModel?, loading: Task<Void, Never>?, active = 0, old: [SpeechModel] = [], stopped = false
    private(set) var neural = false
    private init(_ server: @escaping Start) { self.server = server }

    public static func start() async throws -> Speech {
        let spec = ModelSpec.list.first { $0.name == ModelSpec.neuralSpeech }!, folder = spec.place(in: Config.models)!
        let load: Start = { try await NeuralWhisper.start(folder) }
        return try await start(neural: spec.complete(in: Config.models) ? load : nil, server: { try await Whisper.start() })
    }
    /// Waits a little for the Neural Engine. When it needs longer, whisper-server works meanwhile.
    static func start(neural: Start?, server: @escaping Start, patience: Duration = .seconds(5), limit: Duration = .seconds(1)) async throws -> Speech {
        let s = Speech(server)
        guard let neural else { try await s.useServer(); return s }
        let load = Task {
            do {
                let m = try await neural(), quiet = PCM(repeating: 0, count: 16_000)
                _ = try await m.transcribe(quiet)
                // Core ML does not say when it uses the CPU instead, but then this takes far too long.
                let time = try await ContinuousClock().measure { _ = try await m.transcribe(quiet) }
                guard time < limit else { throw AxonError("it needs \(time) for a phrase") }
                await s.use(m)
            } catch { NSLog("Axon hears without the Neural Engine: %@", "\(error)") }
        }
        await s.keep(load)
        let first = Task { try await Task.sleep(for: patience) }
        Task { await load.value; first.cancel() }
        try? await first.value
        if await s.model == nil { try await s.useServer() }
        return s
    }
    private func keep(_ t: Task<Void, Never>) { loading = t }
    private func use(_ m: SpeechModel) {
        guard !stopped else { return m.stop() }
        if let model { old.append(model) }
        model = m; neural = true
        clean()
    }
    private func useServer() async throws {
        let m = try await server()
        // The Neural Engine may have become ready while the server started.
        if stopped || neural { m.stop() } else { model = m }
    }
    /// The replaced model stops once nobody waits for its answer.
    private func clean() {
        guard active == 0 else { return }
        for m in old { m.stop() }
        old = []
    }
    public func transcribe(_ pcm: PCM) async throws -> String {
        active += 1
        defer { active -= 1; clean() }
        guard let m = model else { throw AxonError("Axon is not listening.") }
        guard neural else { return try await m.transcribe(pcm) }
        do { return try await m.transcribe(pcm) } catch {
            NSLog("The Neural Engine failed, so Axon uses whisper-server: %@", "\(error)")
            neural = false
            try await useServer()
            return try await model!.transcribe(pcm)
        }
    }
    public func stop() {
        stopped = true
        loading?.cancel()
        model?.stop(); model = nil
        clean()
    }
}
