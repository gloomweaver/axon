import CryptoKit
import Foundation
import Network
import Testing

@testable import AxonEngine

/// Files with HTTP ranges, and the two Ollama calls that Axon uses. It can drop connections halfway.
final class ModelServer: @unchecked Sendable {
    private let listener = try! NWListener(using: .tcp, on: .any), queue = DispatchQueue(label: "models")
    var file = Data(), page: String?, models: [String: String] = [:]
    /// Bytes to send before each connection breaks. Empty sends everything.
    var cuts: [Int] = []
    /// Lines that /api/pull answers with, one entry for each call.
    var pulls: [[String]] = [], hang = false
    private(set) var ranges: [String?] = [], pulled: [String] = []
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
            let list = models.map { ["name": $0.key, "digest": $0.value] }
            return send("200 OK", "", try! JSONSerialization.data(withJSONObject: ["models": list]))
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
            case .file(let u, let d): #expect(d.count == 64 && URL(string: u)?.scheme == "https" && !u.contains("/resolve/main/"))
            }
        }
    }
}
