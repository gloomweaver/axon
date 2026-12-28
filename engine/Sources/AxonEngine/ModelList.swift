import CryptoKit
import Foundation

/// A model that Axon needs, with everything required to fetch and check it.
public struct ModelSpec: Sendable {
    public enum Use: String, CaseIterable, Sendable { case hearing, thinking, seeing }
    public enum Source: Sendable {
        /// A plain file. The address should name a fixed revision, so that it always gives the same bytes.
        case file(String, sha256: String)
        /// A folder of plain files, which are useless one without the other.
        case folder([Part])
        /// A name in the Ollama library. The digest is the one `ollama list` shows for the build that was tested.
        case ollama(digest: String)
    }
    public struct Part: Sendable {
        let url: String, path: String, size: Int64, sha256: String
        init(_ url: String, _ path: String, _ size: Int64, _ sha256: String) { self.url = url; self.path = path; self.size = size; self.sha256 = sha256 }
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
        // The same speech model for the Neural Engine. Without it, or until it is loaded, Axon uses the one above.
        .init(
            name: neuralSpeech, version: "large-v3-turbo", uses: [.hearing], size: 636_362_301, license: "MIT",
            source: .folder([
                .init("\(neural)/MelSpectrogram.mlmodelc/coremldata.bin", "MelSpectrogram.mlmodelc/coremldata.bin", 329, "98efa1e351b759e078c4044668926d32bee886caf7596ae897e08e21da45565a"),
                .init("\(neural)/MelSpectrogram.mlmodelc/metadata.json", "MelSpectrogram.mlmodelc/metadata.json", 1_850, "2bc552e09a6f124d9e6c178dd1a6979e010206acb26308b2224887c9dcbeb35f"),
                .init("\(neural)/MelSpectrogram.mlmodelc/model.mil", "MelSpectrogram.mlmodelc/model.mil", 10_143, "c270b95b5f81d7f7d0b8a3e8f991d4e5812a37cad29349868a35b91f3a6a4463"),
                .init("\(neural)/MelSpectrogram.mlmodelc/weights/weight.bin", "MelSpectrogram.mlmodelc/weights/weight.bin", 373_376, "009d9fb8f6b589accfa08cebf1c712ef07c3405229ce3cfb3a57ee033c9d8a49"),
                .init("\(neural)/AudioEncoder.mlmodelc/coremldata.bin", "AudioEncoder.mlmodelc/coremldata.bin", 348, "ffa9eb76e8e9d9be75a4d527e5249e61d67fd43081c5aa110fd24efa6c8c5ea3"),
                .init("\(neural)/AudioEncoder.mlmodelc/metadata.json", "AudioEncoder.mlmodelc/metadata.json", 1_974, "2cd0538f90a012de3f07d38669026d527490eff1dcfd2479a81c48206a90f0a2"),
                .init("\(neural)/AudioEncoder.mlmodelc/model.mil", "AudioEncoder.mlmodelc/model.mil", 7_589_739, "ef5a252831e61bb91d6547fe1add3d0658895b518d47d70004322b40a2192668"),
                .init("\(neural)/AudioEncoder.mlmodelc/weights/weight.bin", "AudioEncoder.mlmodelc/weights/weight.bin", 421_968_768, "e4740fa28ed65907af754af893dfce98473fafb84dd8d718ad346985fe7678c1"),
                .init("\(neural)/TextDecoder.mlmodelc/coremldata.bin", "TextDecoder.mlmodelc/coremldata.bin", 633, "605dad4099a82cf2c7afe93e6d8e322f1c16d4160ab27bd017ec2517b81c1bdd"),
                .init("\(neural)/TextDecoder.mlmodelc/metadata.json", "TextDecoder.mlmodelc/metadata.json", 4_924, "e3ce6d83884552ffcc2c34799e8e1211dcda59f1aaea5a79bf988c6cd16abbf0"),
                .init("\(neural)/TextDecoder.mlmodelc/model.mil", "TextDecoder.mlmodelc/model.mil", 217_177, "ebaf8566f367b6465276c3ed57bb99063888fa955b67828585bf19db24c85f56"),
                .init("\(neural)/TextDecoder.mlmodelc/weights/weight.bin", "TextDecoder.mlmodelc/weights/weight.bin", 203_199_860, "d69700903d518ada33170ab77faaaf464496fb9ff65752c6d5a6109aa2fb02db"),
                .init("\(words)/tokenizer.json", "tokenizer.json", 2_710_337, "297b13372ac43916285644fb9687add3cc62ee2a1adb60da3dc25cc94c1871fd"),
                .init("\(words)/tokenizer_config.json", "tokenizer_config.json", 282_843, "844b642c73a91359722f47b35705f7174686df33d252695d8572cf9ac03a6389"),
            ]), optional: true),
        .init(
            name: "qwen3:8b", version: "3", uses: [.thinking], size: 5_225_388_164, license: "Apache 2.0",
            source: .ollama(digest: "500a1f067a9f782620b40bee6f7b0c89e17ae61f686b92c24933e4ca4b2b8b41")),
        .init(
            name: "qwen2.5vl:7b", version: "2.5", uses: [.seeing], size: 5_969_245_856, license: "Apache 2.0",
            source: .ollama(digest: "5ced39dfa4bac325dc183dd1e4febaa1c46b3ea28bce48896c8e69c1e79611cc"), optional: true),
        .init(
            name: gazeModel, version: "weights", uses: [.seeing], size: 4_974_521, license: "MIT",
            source: .file(
                "https://github.com/yakhyo/gaze-estimation/releases/download/weights/mobileone_s0_gaze.onnx",
                sha256: "8b4fdc4e3da44733c9a82e7776b411e4a39f94e8e285aee0fc85a548a55f7d9f"), optional: true),
    ]
    static let gazeModel = "mobileone_s0_gaze.onnx"
    static let neuralSpeech = "whisper-large-v3-turbo-neural"
    private static let neural = "https://huggingface.co/argmaxinc/whisperkit-coreml/resolve/0f63a7800b00dd0226abd051b906c246e1907482/openai_whisper-large-v3-v20240930_turbo_632MB"
    private static let words = "https://huggingface.co/openai/whisper-large-v3-turbo/resolve/41f01f3fe87f28c78e2fbf8b568835947dd65ed9"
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
        let sum: String
        switch source {
        case .file(_, let s): sum = s
        case .folder(let parts): sum = SHA256.hash(data: Data(parts.map(\.sha256).joined().utf8)).map { String(format: "%02x", $0) }.joined()
        case .ollama: return nil
        }
        return folder.appendingPathComponent("\(sum.prefix(12))/\(name)")
    }
    /// The plain files of a model and where each one goes. Empty for a model in Ollama.
    func files(in folder: URL) -> [(part: Part, file: URL)] {
        guard let place = place(in: folder) else { return [] }
        switch source {
        case .file(let url, let sum): return [(Part(url, name, size, sum), place)]
        case .folder(let parts): return parts.map { ($0, place.appendingPathComponent($0.path)) }
        case .ollama: return []
        }
    }
    /// Whether every file is here. Each was checked before it got its name.
    func complete(in folder: URL) -> Bool {
        let all = files(in: folder)
        return !all.isEmpty && all.allSatisfy { ModelStore.size($0.file) == $0.part.size }
    }
}
