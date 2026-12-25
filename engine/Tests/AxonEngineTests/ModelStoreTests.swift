import CryptoKit
import Foundation
import Network
import Testing

@testable import AxonEngine

/// Files with HTTP ranges, and the two Ollama calls that Axon uses. It can drop connections halfway.
final class ModelServer: @unchecked Sendable {
    private let listener = try! NWListener(using: .tcp, on: .any), queue = DispatchQueue(label: "models")
    var file = Data(), page: String?, models: [String: String] = [:], abilities: [String: [String]] = [:]
    /// Bytes to send before each connection breaks. Empty sends everything.
    var cuts: [Int] = []
    /// Lines that /api/pull answers with, one entry for each call.
    var pulls: [[String]] = [], hang = false, broken = false, released = false
    private(set) var ranges: [String?] = [], pulled: [String] = [], deleted: [String] = [], asked: [String] = []
    private(set) var url: URL!

    init() async {
        listener.newConnectionHandler = { [self] c in
            c.start(queue: queue); read(c, Data())
        }
        await withCheckedContinuation { k in
            listener.stateUpdateHandler = { if case .ready = $0 { k.resume() } }
            listener.start(queue: queue)
        }
        url = URL(string: "http://127.0.0.1:\(listener.port!.rawValue)")!
    }
    deinit { listener.cancel() }

    private func read(_ c: NWConnection, _ before: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [self] d, _, end, _ in
            let all = before + (d ?? Data()), text = String(decoding: all, as: UTF8.self)
            guard let head = text.range(of: "\r\n\r\n") else { if !end { read(c, all) }; return }
            let length = Int(text.match(#"(?i)content-length: (\d+)"#)?[1] ?? "0")!
            if text[head.upperBound...].utf8.count < length, !end { return read(c, all) }
            answer(c, text)
        }
    }
    private func answer(_ c: NWConnection, _ request: String) {
        func send(_ status: String, _ headers: String, _ body: Data) {
            c.send(
                content: Data("HTTP/1.1 \(status)\r\n\(headers)Connection: close\r\n\r\n".utf8) + body, isComplete: true,
                completion: .contentProcessed { [self] _ in queue.asyncAfter(deadline: .now() + 0.1) { c.cancel() } })
        }
        if request.hasPrefix("GET /api/tags") {
            let list = models.map { m in abilities[m.key].map { ["name": m.key, "digest": m.value, "capabilities": $0] } ?? ["name": m.key, "digest": m.value] as [String: Any] }
            return send("200 OK", "", try! JSONSerialization.data(withJSONObject: ["models": list]))
        }
        if request.hasPrefix("DELETE /api/delete") {
            let name = request.match(#""model":"([^"]+)""#)?[1] ?? ""
            deleted.append(name); models[name] = nil
            return send("200 OK", "", Data())
        }
        if request.hasPrefix("POST /api/chat") {
            asked.append(request.match(#""model":"([^"]+)""#)?[1] ?? "")
            let good = #"{"message":{"content":"red","tool_calls":[{"function":{"name":"open_app","arguments":{}}}]}}"#
            return send("200 OK", "", Data((broken ? #"{"message":{"content":""}}"# : good).utf8))
        }
        if request.hasPrefix("POST /api/pull") {
            let name = request.match(#""model":"([^"]+)""#)?[1] ?? ""
            pulled.append(name)
            if hang { return c.send(content: Data("HTTP/1.1 200 OK\r\nContent-Type: application/x-ndjson\r\n\r\n{\"digest\":\"a\",\"completed\":40}\n".utf8), completion: .idempotent) }
            let lines = pulls.isEmpty ? [#"{"status":"success"}"#] : pulls.removeFirst()
            if lines.last?.contains("success") == true { models[name] = "x" }
            return send("200 OK", "", Data(lines.map { $0 + "\n" }.joined().utf8))
        }
        let range = request.match(#"(?i)range: bytes=(\d+)-"#)?[1]
        ranges.append(range)
        if request.hasPrefix("GET /gone") { return send("404 Not Found", "Content-Length: 0\r\n", Data()) }
        if let page { self.page = nil; return send("200 OK", "Content-Length: \(page.utf8.count)\r\n", Data(page.utf8)) }
        let from = Int(range ?? "0")!, rest = file.dropFirst(from)
        let part = range == nil ? "" : "Content-Range: bytes \(from)-\(file.count - 1)/\(file.count)\r\n"
        send(range == nil ? "200 OK" : "206 Partial Content", "Content-Length: \(rest.count)\r\n\(part)", cuts.isEmpty ? rest : rest.prefix(cuts.removeFirst()))
    }
}

@MainActor
struct ModelStoreTests {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("axon-models-\(UUID().uuidString)")
    let bytes = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 8) })
    func sum(_ d: Data) -> String { SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined() }
    func spec(_ server: ModelServer, _ path: String = "file", sum other: String? = nil, _ use: ModelSpec.Use = .hearing) -> ModelSpec {
        ModelSpec(name: path, version: "1", uses: [use], size: Int64(bytes.count), license: "MIT", source: .file("\(server.url!)/\(path)", sha256: other ?? sum(bytes)))
    }
    let chat = ModelSpec(name: "tiny:1b", version: "1", uses: [.thinking], size: 100, license: "MIT", source: .ollama(digest: "x"))
    func store(_ specs: [ModelSpec], _ server: ModelServer, waits: [Double] = [0, 0], free: Int64 = 1 << 50) async -> ModelStore {
        server.file = bytes
        let nowhere = folder.appendingPathComponent("nowhere")
        let s = ModelStore(specs, folder: folder, ollama: OllamaLibrary(url: server.url, waits: waits), waits: waits, find: { _ in nowhere }, free: { free })
        await s.check()
        return s
    }
    func done(_ s: ModelStore) async { s.download(); await s.wait() }
    func clean() { try? FileManager.default.removeItem(at: folder) }

    @Test func theSettingsOfferOnlyModelsThatCanDoTheJob() async throws {
        defer { clean() }
        let server = await ModelServer()
        server.models = ["eyes:1b": "x", "hands:1b": "x", "old:1b": "x"]
        server.abilities = ["eyes:1b": ["completion", "vision"], "hands:1b": ["completion", "tools", "thinking"]]
        let s = await store([chat], server)
        #expect(s.choices(for: .thinking) == ["hands:1b", "old:1b"] && s.choices(for: .seeing) == ["eyes:1b", "old:1b"])
        #expect(s.thinks("hands:1b") && !s.thinks("eyes:1b") && s.thinks("old:1b"))
    }
    @Test func anotherChoiceOfModelsIsCheckedAtOnce() async throws {
        defer { clean() }
        let server = await ModelServer(), s = await store([chat], server)
        #expect(s.total == 100)
        await s.follow([])
        #expect(s.ready && s.total == 0)
    }
    @Test func aDroppedDownloadContinuesWhereItStopped() async throws {
        defer { clean() }
        let server = await ModelServer(), f = spec(server), s = await store([f], server)
        server.cuts = [100_000, 50_000]
        #expect(s.missing.count == 1 && s.total == 300_000)
        await done(s)
        #expect(s.ready && s.problem == nil)
        #expect(server.ranges.count == 3 && server.ranges[0] == nil && server.ranges[1] != nil)
        #expect(try Data(contentsOf: f.place(in: folder)!) == bytes)
    }
    @Test func anotherStartContinuesToo() async throws {
        defer { clean() }
        let server = await ModelServer(), f = spec(server), first = await store([f], server, waits: [])
        server.cuts = [120_000]
        await done(first)
        #expect(first.failure != nil && !first.ready)
        let second = await store([f], server)
        #expect(second.done > 0)
        await done(second)
        #expect(second.ready && server.ranges.last! == "\(first.done)")
    }
    @Test func aWrongFileIsNeverUsed() async throws {
        defer { clean() }
        let server = await ModelServer(), f = spec(server, sum: sum(Data("other".utf8))), s = await store([f], server)
        await done(s)
        #expect(!s.ready && s.problem?.contains("checksum") == true)
        #expect(server.ranges.count == 2) // tried once more from the start
        #expect(!FileManager.default.fileExists(atPath: f.place(in: folder)!.path))
    }
    @Test func aDamagedPartIsFetchedAgain() async throws {
        defer { clean() }
        let server = await ModelServer(), f = spec(server), part = Download.partial(f.place(in: folder)!)
        try FileManager.default.createDirectory(at: part.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 7, count: 1000).write(to: part)
        let s = await store([f], server)
        await done(s)
        #expect(s.ready && server.ranges == ["1000", nil])
    }
    @Test func aSignInPageDoesNotReplaceWhatIsThere() async throws {
        defer { clean() }
        let server = await ModelServer(), f = spec(server), first = await store([f], server, waits: [])
        server.cuts = [120_000]
        await done(first)
        let s = await store([f], server)
        server.page = "<html>Please sign in</html>"
        await done(s)
        #expect(s.ready && server.ranges.suffix(2) == ["\(first.done)", "\(first.done)"])
    }
    @Test func oneFailureDoesNotStopTheOthers() async throws {
        defer { clean() }
        let server = await ModelServer(), s = await store([spec(server, "gone"), spec(server, "file", .seeing), chat], server)
        await done(s)
        #expect(s.problem?.contains("404") == true)
        #expect(!s.has(.hearing) && s.has(.seeing) && s.has(.thinking))
    }
    @Test func nothingStartsWithoutRoom() async throws {
        defer { clean() }
        let server = await ModelServer(), s = await store([spec(server)], server, free: 1_000_000_000)
        await done(s)
        #expect(s.problem?.contains("free space") == true && server.ranges.isEmpty)
    }
    @Test func pauseKeepsWhatArrived() async throws {
        defer { clean() }
        let server = await ModelServer(), s = await store([spec(server)], server, waits: [60])
        server.cuts = [150_000]
        s.download()
        for _ in 0..<400 where s.done == 0 { try await Task.sleep(for: .milliseconds(5)) }
        await s.pause()
        #expect(!s.busy && s.problem == nil && s.done > 0 && s.missing.count == 1)
    }
    @Test func ollamaIsAskedAgainAfterADrop() async throws {
        defer { clean() }
        let server = await ModelServer(), s = await store([chat], server)
        server.pulls = [[#"{"status":"pulling","digest":"a","total":100,"completed":40}"#], [#"{"status":"pulling","digest":"a","total":100,"completed":100}"#, #"{"status":"success"}"#]]
        await done(s)
        #expect(s.ready && server.pulled == ["tiny:1b", "tiny:1b"])
    }
    @Test func aPausedPullIsStillMissing() async throws {
        defer { clean() }
        let server = await ModelServer(), s = await store([chat], server)
        server.hang = true
        s.download()
        for _ in 0..<400 where s.done == 0 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(s.done == 40)
        await s.pause()
        #expect(s.states["tiny:1b"] == .missing && s.problem == nil && !s.busy && s.done == 40)
        server.hang = false
        await done(s)
        #expect(s.ready)
    }
    @Test func aModelThatIsAlreadyInOllamaIsLeftAlone() async throws {
        defer { clean() }
        let server = await ModelServer()
        server.models = ["tiny:1b": "another build"]
        let s = await store([chat], server)
        await done(s)
        #expect(s.ready && server.pulled.isEmpty)
    }
    // After an update of Axon, with old:1b as the model of the version before.
    func updated(_ server: ModelServer, pulled: [String: String]) async throws -> ModelStore {
        server.models = ["old:1b": "o", "theirs:1b": "t"]
        try ModelRecord(inUse: ["thinking": "old:1b"], pulled: pulled).save(folder)
        return await store([chat], server)
    }
    @Test func aNewerModelReplacesTheOldOne() async throws {
        defer { clean() }
        let server = await ModelServer(), s = try await updated(server, pulled: ["old:1b": "o"])
        #expect(s.updating && s.has(.thinking) && !s.ready)
        #expect(ModelRecord.load(folder).model("tiny:1b", for: .thinking, listed: "tiny:1b") == "old:1b")
        #expect(ModelRecord.load(folder).model("chosen:1b", for: .thinking, listed: "tiny:1b") == "chosen:1b")
        await done(s)
        #expect(s.ready && server.asked == ["tiny:1b"] && server.deleted == ["old:1b"])
        #expect(ModelRecord.load(folder) == ModelRecord(inUse: ["thinking": "tiny:1b"], pulled: ["tiny:1b": "x"]))
    }
    @Test func aRunningTaskFinishesOnTheOldModel() async throws {
        defer { clean() }
        let server = await ModelServer(), s = try await updated(server, pulled: ["old:1b": "o"])
        var working = true
        s.working = { working }
        s.download()
        for _ in 0..<400 where s.current != nil || server.pulled.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        try await Task.sleep(for: .milliseconds(300))
        // The new model is here, but it is neither tried nor used, and the old one stays.
        #expect(s.states["tiny:1b"] == .ready && server.asked.isEmpty && server.deleted.isEmpty && s.busy)
        #expect(ModelRecord.load(folder).model("tiny:1b", for: .thinking, listed: "tiny:1b") == "old:1b")
        working = false
        await s.wait()
        #expect(server.asked == ["tiny:1b"] && server.deleted == ["old:1b"] && ModelRecord.load(folder).inUse == ["thinking": "tiny:1b"])
    }
    @Test func aTaskThatStartsDuringTheTestKeepsTheOldModel() async throws {
        defer { clean() }
        let server = await ModelServer(), s = try await updated(server, pulled: ["old:1b": "o"])
        s.working = { server.asked.count == 1 && !server.released }
        s.download()
        for _ in 0..<400 where server.asked.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        try await Task.sleep(for: .milliseconds(300))
        #expect(server.deleted.isEmpty && ModelRecord.load(folder).inUse == ["thinking": "old:1b"])
        server.released = true
        await s.wait()
        #expect(server.deleted == ["old:1b"] && ModelRecord.load(folder).inUse == ["thinking": "tiny:1b"])
    }
    @Test func aModelThatAxonDidNotPullIsNeverDeleted() async throws {
        defer { clean() }
        // Never pulled by Axon, or pulled again by the person since.
        for pulled in [[:], ["old:1b": "another digest"]] {
            let server = await ModelServer(), s = try await updated(server, pulled: pulled)
            await done(s)
            #expect(s.ready && server.deleted.isEmpty && server.models.count == 3)
        }
    }
    @Test func aNewerModelThatFailsItsTestIsNotUsed() async throws {
        defer { clean() }
        let server = await ModelServer(), s = try await updated(server, pulled: ["old:1b": "o"])
        server.broken = true
        await done(s)
        await s.replace()
        #expect(server.asked.count == 1 && server.deleted.isEmpty && s.problem?.contains("keeps old:1b") == true)
        #expect(ModelRecord.load(folder).inUse == ["thinking": "old:1b"])
    }
    @Test func anOldModelThatIsGoneIsForgotten() async throws {
        defer { clean() }
        let server = await ModelServer()
        try ModelRecord(inUse: ["thinking": "old:1b"]).save(folder)
        let s = await store([chat], server)
        #expect(!s.updating && !s.has(.thinking) && ModelRecord.load(folder).inUse.isEmpty)
    }
    @Test func aNewerFileReplacesTheOldOneAfterItsTest() async throws {
        defer { clean() }
        let server = await ModelServer(), f = spec(server), old = folder.appendingPathComponent("0123456789ab/file"), place = f.place(in: folder)!
        try FileManager.default.createDirectory(at: old.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 1, count: bytes.count).write(to: old) // the same size, but another file
        server.file = bytes
        let folder = folder
        for works in [false, true] {
            let s = ModelStore(
                [f], folder: folder, ollama: OllamaLibrary(url: server.url), waits: [], find: { Config.older($0, in: folder) ?? folder.appendingPathComponent("nowhere") },
                test: { _, _ in if !works { throw AxonError("it does not load") } })
            await s.check()
            #expect(s.updating && s.has(.hearing) && !s.ready)
            await done(s)
            #expect(s.ready == works && FileManager.default.fileExists(atPath: place.path) == works && FileManager.default.fileExists(atPath: old.path) != works)
        }
        #expect(server.ranges.count == 1) // the second try did not download it again
    }
    /// The tiny file without weights that Homebrew installs with whisper-cpp.
    static let tiny = URL(fileURLWithPath: "/opt/homebrew/share/whisper.cpp/for-tests-ggml-tiny.bin")
    @Test(.enabled(if: FileManager.default.fileExists(atPath: tiny.path))) func aNewerWhisperReplacesOneThatIsRunning() async throws {
        defer { clean() }
        let first = try Data(contentsOf: Self.tiny), old = folder.appendingPathComponent("0123456789ab/whisper.bin")
        var second = first
        second[56] ^= 1 // one bit of the sound filters, so it is another file that still loads
        try FileManager.default.createDirectory(at: old.deletingLastPathComponent(), withIntermediateDirectories: true)
        try first.write(to: old)
        let running = try await Whisper.start(old), server = await ModelServer(), folder = folder
        defer { running.stop() }
        server.file = second
        let f = ModelSpec(
            name: "whisper.bin", version: "2", uses: [.hearing], size: Int64(second.count), license: "MIT", source: .file("\(server.url!)/whisper.bin", sha256: sum(second)))
        let s = ModelStore([f], folder: folder, ollama: OllamaLibrary(url: server.url), waits: [], find: { Config.older($0, in: folder) ?? folder.appendingPathComponent("nowhere") })
        await s.check()
        #expect(s.updating && s.has(.hearing))
        await done(s)
        #expect(s.ready && s.problem == nil && !FileManager.default.fileExists(atPath: old.path))
        #expect(try Data(contentsOf: f.place(in: folder)!) == second)
        _ = try await running.transcribe(PCM(repeating: 0, count: 16_000)) // the one that is running does not need its file any more
        let next = try await Whisper.start(f.place(in: folder)!)
        defer { next.stop() }
        _ = try await next.transcribe(PCM(repeating: 0, count: 16_000))
    }
    @Test func aModelOfSeveralFilesArrivesWholeAndContinues() async throws {
        defer { clean() }
        let server = await ModelServer(), n = Int64(bytes.count)
        let parts = ["a", "deep/b"].map { ModelSpec.Part("\(server.url!)/\($0)", $0, n, sum(bytes)) }
        let f = ModelSpec(name: "folder", version: "1", uses: [.hearing], size: 2 * n, license: "MIT", source: .folder(parts), optional: true)
        // The first file and a part of the second one arrive, and then the connection is gone.
        server.cuts = [bytes.count, 100_000, 0, 0, 0, 0]
        let s = await store([f, spec(server)], server, waits: [])
        #expect(!s.has(.hearing) && s.total == 3 * n)
        s.download(); await s.wait()
        #expect(!f.complete(in: folder) && s.states["folder"] == .missing && s.done >= n + 100_000)
        server.cuts = []
        let again = await store([f, spec(server)], server)
        await done(again)
        #expect(f.complete(in: folder) && again.ready && again.problem == nil)
        #expect(server.ranges.contains("100000"))
        #expect(try Data(contentsOf: f.place(in: folder)!.appendingPathComponent("deep/b")) == bytes)
    }
    @Test func anOptionalModelDoesNotKeepAxonFromHearing() async throws {
        defer { clean() }
        let server = await ModelServer(), needed = spec(server), first = await store([needed], server)
        await done(first)
        let extra = ModelSpec(name: "folder", version: "1", uses: [.hearing], size: 9, license: "MIT", source: .folder([.init("\(server.url!)/gone", "a", 9, sum(bytes))]), optional: true)
        let s = await store([needed, extra], server)
        #expect(s.has(.hearing) && s.updating && !s.ready)
    }
    @Test func withoutOllamaTheFilesStillArrive() async throws {
        defer { clean() }
        let server = await ModelServer()
        server.file = bytes
        let nowhere = folder.appendingPathComponent("nowhere")
        let s = ModelStore([chat, spec(server)], folder: folder, ollama: OllamaLibrary(url: URL(string: "http://127.0.0.1:9")!), waits: [], find: { _ in nowhere })
        await s.check()
        #expect(s.states["tiny:1b"] == .unknown && s.total == 300_000 && s.ahead == 300_100)
        await done(s)
        #expect(s.has(.hearing) && !s.ready && s.problem?.contains("Ollama") == true)
    }
    @Test func theListIsComplete() {
        #expect(Set(ModelSpec.list.map(\.name)).count == ModelSpec.list.count)
        for use in ModelSpec.Use.allCases { #expect(ModelSpec.list.contains { $0.uses.contains(use) }) }
        for s in ModelSpec.list {
            #expect(s.size > 0 && !s.license.isEmpty && !s.version.isEmpty)
            switch s.source {
            case .ollama(let d): #expect(d.count == 64)
            case .folder(let parts):
                #expect(s.size == parts.reduce(0) { $0 + $1.size } && Set(parts.map(\.path)).count == parts.count)
                for p in parts { #expect(p.sha256.count == 64 && URL(string: p.url)?.scheme == "https" && !p.url.contains("/resolve/main/")) }
            case .file(let u, let d): #expect(d.count == 64 && URL(string: u)?.scheme == "https" && !u.contains("/resolve/main/"))
            }
        }
    }
}
