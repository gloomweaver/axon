import Foundation

/// What Axon remembers about models in Ollama between versions, in ~/.axon/models/ollama.json.
struct ModelRecord: Codable, Equatable {
    /// The model that works for each use. It stays until the one in the list is here and passed its test.
    var inUse: [String: String] = [:]
    /// Models that Axon itself downloaded, with their digests. It never deletes any other.
    var pulled: [String: String] = [:]

    private static func file(_ folder: URL) -> URL { folder.appendingPathComponent("ollama.json") }
    static func load(_ folder: URL = Config.models) -> ModelRecord { (try? JSONDecoder().decode(ModelRecord.self, from: Data(contentsOf: file(folder)))) ?? ModelRecord() }
    func save(_ folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: Self.file(folder), options: .atomic)
    }
    /// The model to ask: the older one while the listed one is not ready. A model from a setting is taken as it is.
    func model(_ name: String, for use: ModelSpec.Use, listed: String? = nil) -> String {
        name == listed ?? ModelSpec.ollama(use) ? inUse[use.rawValue] ?? name : name
    }
}
