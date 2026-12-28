import Combine
import Foundation

/// Knows which models are on this Mac and downloads the missing ones, one after the other.
@MainActor
public final class ModelStore: ObservableObject {
    public enum State: Equatable, Sendable {
        case ready, missing
        /// Ollama does not answer, so nobody knows.
        case unknown
    }
    public let specs: [ModelSpec]
    @Published public private(set) var states: [String: State] = [:]
    /// The model that is being downloaded.
    @Published public private(set) var current: String?
    /// Bytes of missing models: already here, and in all.
    @Published public private(set) var done: Int64 = 0
    @Published public private(set) var total: Int64 = 0
    /// Why the last download failed, until the next one starts.
    @Published public private(set) var failure: String?
    @Published private var ollamaProblem: String?

    private let folder: URL, ollama: OllamaLibrary, waits: [Double], find: (String) -> URL, free: () -> Int64
    private var work: Task<Void, Never>?
    /// How far Ollama got with models that are not complete. Only Ollama can see its partial files.
    private var pulled: [String: Int64] = [:]
    /// Room that stays free on the disk.
    static let spare: Int64 = 2_000_000_000

    public convenience init() { self.init(ModelSpec.needed) }
    init(
        _ specs: [ModelSpec], folder: URL = Config.models, ollama: OllamaLibrary = OllamaLibrary(), waits: [Double] = Download.waits, find: @escaping (String) -> URL = Config.modelFile,
        free: (() -> Int64)? = nil
    ) {
        self.specs = specs; self.folder = folder; self.ollama = ollama; self.waits = waits; self.find = find
        self.free = free ?? { (try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage) ?? .max }
    }

    /// Pretends that everything is missing, for pictures of the design.
    public convenience init(_ specs: [ModelSpec], missing: Bool) {
        self.init(specs)
        if missing { for s in specs { states[s.name] = .missing }; count() }
    }

    public var busy: Bool { work != nil }
    public var missing: [ModelSpec] { specs.filter { states[$0.name] == .missing } }
    /// What may have to be downloaded, also when Ollama does not say what it has.
    public var unready: [ModelSpec] { specs.filter { states[$0.name] != .ready } }
    public var ahead: Int64 { unready.reduce(0) { $0 + $1.size - partial($1) } }
    public var freeSpace: Int64 { free() }
    /// What the person should know: a failed download, or Ollama that is not there.
    public var problem: String? { failure ?? ollamaProblem }
    public var ready: Bool { specs.allSatisfy { states[$0.name] == .ready } }
    public func has(_ use: ModelSpec.Use) -> Bool { specs.allSatisfy { !$0.uses.contains(use) || states[$0.name] == .ready } }

    /// Looks again at what is here. Files are checked when they arrive, so their size is enough now.
    public func check() async {
        let usesOllama = specs.contains { if case .ollama = $0.source { true } else { false } }
        let there = usesOllama ? await ollama.installed() : [:]
        guard !busy else { return }
        for s in specs { states[s.name] = state(s, there) }
        ollamaProblem = there == nil ? OllamaLibrary.problem : nil
        count()
    }
    private func state(_ s: ModelSpec, _ there: [String: String]?) -> State {
        switch s.source {
        // Another build under the same name is the person's own choice, so it is used and never replaced.
        case .ollama: return there.map { $0[s.name] != nil ? .ready : .missing } ?? .unknown
        case .file: return [s.place(in: folder)!, find(s.name)].contains { Self.size($0) == s.size } ? .ready : .missing
        }
    }
    private static func size(_ f: URL) -> Int64? { (try? FileManager.default.attributesOfItem(atPath: f.path))?[.size] as? Int64 }
    private func count() {
        total = missing.reduce(0) { $0 + $1.size }
        done = missing.reduce(0) { $0 + partial($1) }
    }
    private func partial(_ s: ModelSpec) -> Int64 { s.place(in: folder).flatMap { Self.size(Download.partial($0)) } ?? pulled[s.name] ?? 0 }

    /// Downloads what is missing. One failure does not keep the others from arriving.
    public func download() {
        guard work == nil else { return }
        let queue = missing
        guard !queue.isEmpty else { return }
        failure = nil
        let room = free() - Self.spare
        guard total - done <= room else {
            failure = "The models need \(Self.amount(total - done + Self.spare)) of free space, and this Mac has \(Self.amount(free()))."
            return
        }
        work = Task {
            for s in queue where !Task.isCancelled { await fetch(s) }
            current = nil; work = nil
            if !Task.isCancelled { await check() }
        }
    }
    private func fetch(_ s: ModelSpec) async {
        current = s.name
        let meter = Meter(), others = done - partial(s)
        meter.bytes = partial(s)
        let watch = Task {
            while !Task.isCancelled {
                done = others + min(meter.bytes, s.size)
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        defer { watch.cancel() }
        do {
            switch s.source {
            case .ollama: try await ollama.pull(s.name, meter)
            case .file(let url, let sum): try await Download(url: URL(string: url)!, file: s.place(in: folder)!, size: s.size, sha256: sum, waits: waits).run(meter)
            }
            states[s.name] = .ready
            done = others + s.size
        } catch {
            if case .ollama = s.source { pulled[s.name] = min(meter.bytes, s.size) }
            done = others + partial(s)
            if !Task.isCancelled { failure = error.localizedDescription }
        }
    }
    /// Stops the download and keeps what has arrived.
    public func pause() async {
        guard let work else { return }
        work.cancel()
        await work.value
        await check() // not in the cancelled task, where Ollama could not be asked
    }
    public func wait() async { await work?.value }

    public nonisolated static func amount(_ n: Int64) -> String { n < 100_000_000 ? "\(max(0, n) / 1_000_000) MB" : String(format: "%.1f GB", Double(n) / 1e9) }
}
