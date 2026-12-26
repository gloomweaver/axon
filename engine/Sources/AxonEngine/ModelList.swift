import Foundation

/// A model that Axon needs, with everything required to fetch and check it.
public struct ModelSpec: Sendable {
    public enum Use: String, CaseIterable, Sendable { case hearing, thinking, seeing }
    public enum Source: Sendable {
        /// A plain file. The address should name a fixed revision, so that it always gives the same bytes.
        case file(String, sha256: String)
        /// A name in the Ollama library. The digest is the one `ollama list` shows for the build that was tested.
        case ollama(digest: String)
    }
    public let name: String, version: String, uses: [Use], size: Int64, license: String, source: Source
    /// Axon does everything else without this model.
    public var optional = false

    /// The models this version of Axon was tested with. To change one, edit its line. They are fetched from top to bottom.
    /// Keep the name of a file when only its version changes. Axon then uses the old version until the new one is here.
    public static let list: [ModelSpec] = [
        .init(
            name: "melspectrogram.onnx", version: "0.5.1", uses: [.hearing], size: 1_087_958, license: "CC BY-NC-SA 4.0",
            source: .file("\(wake)/melspectrogram.onnx", sha256: "ba2b0e0f8b7b875369a2c89cb13360ff53bac436f2895cced9f479fa65eb176f")),
        .init(
            name: "embedding_model.onnx", version: "0.5.1", uses: [.hearing], size: 1_326_578, license: "CC BY-NC-SA 4.0",
            source: .file("\(wake)/embedding_model.onnx", sha256: "70d164290c1d095d1d4ee149bc5e00543250a7316b59f31d056cff7bd3075c1f")),
        .init(
            name: "silero_vad.onnx", version: "0.5.1", uses: [.hearing], size: 1_807_522, license: "MIT",
            source: .file("\(wake)/silero_vad.onnx", sha256: "a35ebf52fd3ce5f1469b2a36158dba761bc47b973ea3382b3186ca15b1f5af28")),
        .init(
            name: "ggml-large-v3-turbo-q5_0.bin", version: "large-v3-turbo", uses: [.hearing], size: 574_041_195, license: "MIT",
            source: .file(
                "https://huggingface.co/ggerganov/whisper.cpp/resolve/5359861c739e955e79d9a303bcbc70fb988958b1/ggml-large-v3-turbo-q5_0.bin",
                sha256: "394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2")),
        .init(
            name: "qwen3.5:9b", version: "3.5", uses: [.thinking], size: 7_639_229_431, license: "Apache 2.0",
            source: .ollama(digest: "d63f830f28d515fefea546f213fca7a75e9dd5176ef51a6deabc952d1c99a911")),
        .init(
            name: "qwen2.5vl:7b", version: "2.5", uses: [.seeing], size: 5_969_245_856, license: "Apache 2.0",
            source: .ollama(digest: "5ced39dfa4bac325dc183dd1e4febaa1c46b3ea28bce48896c8e69c1e79611cc"), optional: true),
    ]
    private static let wake = "https://github.com/dscripka/openWakeWord/releases/download/v0.5.1"

    /// The Ollama model that the list names for a use.
    public static func ollama(_ use: Use) -> String {
        list.first { if case .ollama = $0.source { $0.uses.contains(use) } else { false } }?.name ?? ""
    }
    /// The list without the models that a setting such as AXON_MODEL replaces.
    public static var needed: [ModelSpec] {
        list.filter {
            guard case .ollama = $0.source else { return true }
            return $0.uses.contains(.thinking) && $0.name == Config.model || $0.uses.contains(.seeing) && $0.name == Config.visionModel
        }
    }
    /// Where a downloaded file goes. The checksum in the path keeps two versions of a file apart.
    func place(in folder: URL) -> URL? {
        guard case .file(_, let sum) = source else { return nil }
        return folder.appendingPathComponent("\(sum.prefix(12))/\(name)")
    }
}
