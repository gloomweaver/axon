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
    @Published public private(set) var specs: [ModelSpec]
    /// Every model in Ollama, with what it can do.
    @Published private var installed: [String: Set<String>?] = [:]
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
    /// Checksums of files outside Axon's own folder, which are only worked out once.
    private var sums: [URL: String] = [:]
    /// Models that did not pass their test. They get another chance when Axon starts again.
    private var refused: Set<String> = []
    private var record: ModelRecord
    /// Whether a task is running. The app connects it to the engine.
    public var working: () -> Bool = { false }
    private let test: @Sendable (ModelSpec, URL) async throws -> Void
    /// Room that stays free on the disk.
    static let spare: Int64 = 2_000_000_000

    public convenience init() { self.init(ModelSpec.needed) }
    init(
        _ specs: [ModelSpec], folder: URL = Config.models, ollama: OllamaLibrary = OllamaLibrary(), waits: [Double] = Download.waits, find: @escaping (String) -> URL = Config.modelFile,
        test: @escaping @Sendable (ModelSpec, URL) async throws -> Void = ModelStore.load, free: (() -> Int64)? = nil
    ) {
        self.specs = specs; self.folder = folder; self.ollama = ollama; self.waits = waits; self.find = find; self.test = test
        record = .load(folder)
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
    /// Whether a use works, with the listed models or with older ones that they are about to replace.
    /// An optional model only counts when nothing else has that use.
    public func has(_ use: ModelSpec.Use) -> Bool {
        let all = specs.filter { $0.uses.contains(use) }, must = all.filter { !$0.optional }
        return (must.isEmpty ? all : must).allSatisfy { states[$0.name] == .ready || hasOlder($0) }
    }
    /// True when everything works already, and the download only brings newer models.
    public var updating: Bool { !unready.isEmpty && unready.allSatisfy { hasOlder($0) || $0.optional && $0.uses.allSatisfy(has) } }
    private func hasOlder(_ s: ModelSpec) -> Bool {
        switch s.source {
        case .ollama: s.uses.allSatisfy { ![nil, s.name].contains(record.inUse[$0.rawValue]) }
        case .file: Self.size(find(s.name)) != nil
        case .folder: false
        }
    }

    /// The models in Ollama that could do a job, for the settings. The ones whose abilities are unknown count too.
    public func choices(for use: ModelSpec.Use) -> [String] { installed.filter { $0.value?.contains(use == .seeing ? "vision" : "tools") ?? true }.keys.sorted() }
    /// Whether a model can reason before it answers. Ollama refuses to ask the others for it.
    public func thinks(_ name: String) -> Bool {
        if OpenRouter.isOpenRouter(name) { return true }
        return (installed[name] ?? nil)?.contains("thinking") ?? true
    }
    /// Takes over a new choice of models.
    public func follow(_ needed: [ModelSpec] = ModelSpec.needed) async { specs = needed; await check() }

    /// Looks again at what is here.
    public func check() async {
        installed = await ollama.abilities() ?? [:]
        let usesOllama = specs.contains { if case .ollama = $0.source { true } else { false } }
        let there = usesOllama ? await ollama.installed() : [:]
        for s in specs {
            // Another version can have the same size, so only the checksum tells.
            guard case .file = s.source, case let f = find(s.name), sums[f] == nil, Self.size(f) == s.size else { continue }
            sums[f] = await Task.detached { Download.sha256(of: f) }.value
        }
        guard !busy else { return }
        record = .load(folder)
        if let there, case let gone = record.inUse.filter({ there[$0.value] == nil }), !gone.isEmpty {
            for use in gone.keys { record.inUse[use] = nil }
            try? record.save(folder)
        }
        for s in specs { states[s.name] = state(s, there) }
        ollamaProblem = there == nil ? OllamaLibrary.problem : nil
        count()
    }
    private func state(_ s: ModelSpec, _ there: [String: String]?) -> State {
        switch s.source {
        // Another build under the same name is the person's own choice, so it is used and never replaced.
        case .ollama: return there.map { $0[s.name] != nil ? .ready : .missing } ?? .unknown
        // A file in Axon's folder was checked before it got its name.
        case .file(_, let sum): return Self.size(s.place(in: folder)!) == s.size || sums[find(s.name)] == sum ? .ready : .missing
        case .folder: return s.complete(in: folder) ? .ready : .missing
        }
    }
    nonisolated static func size(_ f: URL) -> Int64? { (try? FileManager.default.attributesOfItem(atPath: f.path))?[.size] as? Int64 }
    private func count() {
        total = missing.reduce(0) { $0 + $1.size }
        done = missing.reduce(0) { $0 + partial($1) }
    }
    private func partial(_ s: ModelSpec) -> Int64 {
        let files = s.files(in: folder)
        // A folder keeps the files that are complete. A single file that is complete is not missing.
        return files.isEmpty ? pulled[s.name] ?? 0 : files.reduce(0) { $0 + (Self.size(Download.partial($1.file)) ?? (files.count > 1 ? Self.size($1.file) : nil) ?? 0) }
    }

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
            current = nil
            if !Task.isCancelled { await replace() }
            work = nil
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
            // A first model has nothing to be compared with, and may arrive before the programs that run it.
            var tryout: (@Sendable (URL) async throws -> Void)?
            if hasOlder(s) { tryout = { [test] file in try await test(s, file) } }
            switch s.source {
            case .ollama:
                // It may have been pulled by hand in the meantime. Then it is not Axon's to delete.
                if await ollama.installed()?[s.name] == nil {
                    try await ollama.pull(s.name, meter)
                    if let digest = await ollama.installed()?[s.name] { record = .load(folder); record.pulled[s.name] = digest; try record.save(folder) }
                }
            case .file(let url, let sum): try await Download(url: URL(string: url)!, file: s.place(in: folder)!, size: s.size, sha256: sum, waits: waits, test: tryout).run(meter)
            case .folder:
                var before: Int64 = 0
                for (part, file) in s.files(in: folder) {
                    if Self.size(file) != part.size {
                        try await Download(url: URL(string: part.url)!, file: file, size: part.size, sha256: part.sha256, waits: waits).run(Meter(after: before, in: meter))
                    }
                    before += part.size
                    meter.bytes = before
                }
            }
            states[s.name] = .ready
            done = others + s.size
        } catch {
            if case .ollama = s.source { pulled[s.name] = min(meter.bytes, s.size) }
            done = others + partial(s)
            if !Task.isCancelled { failure = error.localizedDescription }
        }
    }
    /// Switches to the listed models that are here and pass their test, and then deletes the ones they replace.
    /// A task that is running finishes on the old model first.
    public func replace() async {
        guard let there = await ollama.installed() else { return pruneFiles() }
        record = .load(folder)
        var chosen: [String: String] = [:]
        for s in specs {
            guard case .ollama = s.source, there[s.name] != nil, !refused.contains(s.name) else { continue }
            for use in s.uses {
                if let old = record.inUse[use.rawValue], old != s.name, there[old] != nil {
                    // The test needs the memory that the old model has during a task.
                    guard await idle() else { return }
                    do { try await ollama.test(s.name, use) } catch {
                        if Task.isCancelled { return }
                        refused.insert(s.name)
                        failure = "\(s.name) did not pass its test, so Axon keeps \(old): \(error.localizedDescription)"
                        continue
                    }
                }
                chosen[use.rawValue] = s.name
            }
        }
        // From here to the saved record nothing else runs on the main actor, so no task can start in between.
        guard await idle() else { return }
        record = .load(folder)
        let before = record
        record.inUse.merge(chosen) { $1 }
        // Saved before anything is deleted, so that a crash cannot leave Axon with a model that is gone.
        do { if record != before { try record.save(folder) } } catch { failure = error.localizedDescription; return }
        let kept = Set(specs.map(\.name) + record.inUse.values + [Config.model, Config.visionModel])
        let old = record.pulled.filter { !kept.contains($0.key) }
        if !old.isEmpty {
            guard let now = await ollama.installed() else { return }
            for (name, digest) in old {
                // With another digest, somebody else has pulled it again since.
                if now[name] == digest, (try? await ollama.delete(name)) == nil { continue }
                record.pulled[name] = nil
            }
            try? record.save(folder)
        }
        pruneFiles()
    }
    /// Waits for the end of a running task. False when the download was paused meanwhile.
    private func idle() async -> Bool {
        while working() { do { try await Task.sleep(for: .milliseconds(200)) } catch { return false } }
        return true
    }
    /// Axon's folder holds nothing but its own downloads. Old ones go once every listed file is here.
    private func pruneFiles() {
        let files = specs.compactMap { s in s.place(in: folder).map { (s, $0) } }
        guard !files.isEmpty, files.allSatisfy({ $0.0.complete(in: folder) || states[$0.0.name] == .ready }) else { return }
        let kept = Set(files.map { $0.1.deletingLastPathComponent().lastPathComponent })
        for d in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where d.has("^[0-9a-f]{12}$") && !kept.contains(d) {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(d))
        }
    }
    /// The test of a file: the program that will use it has to load it.
    nonisolated static func load(_ s: ModelSpec, _ file: URL) async throws {
        if s.name.hasSuffix(".onnx") {
            _ = try AxonEngine.Model(file)
        } else {
            let w = try await Whisper.start(file)
            defer { w.stop() }
            _ = try await w.transcribe(PCM(repeating: 0, count: 16_000))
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
