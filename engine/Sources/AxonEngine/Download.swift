import AppKit
import CryptoKit
import Foundation

/// Bytes so far. The network writes it and the menu reads it.
final class Meter: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int64 = 0
    private let whole: Meter?, before: Int64
    init() { whole = nil; before = 0 }
    /// Counts one file of several, and passes the sum on.
    init(after before: Int64, in whole: Meter) { self.whole = whole; self.before = before }
    var bytes: Int64 {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue }; whole?.bytes = before + newValue }
    }
}

/// Fetches one file. It continues where an earlier try stopped, also after a restart, and the file only gets its
/// real name once its checksum is right.
struct Download: Sendable {
    /// Something a later try can fix, such as a lost connection.
    struct Dropped: Error { let why: String }
    /// Seconds to wait after each try that brought nothing. A try that brought something starts the list again.
    static let waits: [Double] = [1, 2, 4, 8, 15, 30]

    let url: URL, file: URL, size: Int64, sha256: String
    var waits = Self.waits
    /// Tries the finished file before it gets its name.
    var test: (@Sendable (URL) async throws -> Void)?
    static func partial(_ file: URL) -> URL { file.appendingPathExtension("part") }

    func run(_ meter: Meter) async throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        // The lock keeps the app and the command line from writing to one file.
        let fd = open(Self.partial(file).path, O_RDWR | O_CREAT | O_EXLOCK | O_NONBLOCK, 0o644)
        guard fd >= 0 else { throw AxonError(errno == EWOULDBLOCK ? "Another copy of Axon is downloading \(file.lastPathComponent)." : "Axon cannot write to \(file.path).") }
        defer { close(fd) }
        for last in [false, true] {
            try await Self.retry(waits, meter) { try await fetch(fd, meter) }
            if try Self.sha256(fd) == sha256 {
                fsync(fd)
                try await test?(Self.partial(file))
                guard rename(Self.partial(file).path, file.path) == 0 else { throw AxonError("Axon cannot write to \(file.path).") }
                return
            }
            // A damaged part cannot be repaired, so start over, once.
            ftruncate(fd, 0)
            meter.bytes = 0
            if last { throw AxonError("\(file.lastPathComponent) does not match its checksum, so Axon will not use it.") }
        }
    }

    static func retry(_ waits: [Double], _ meter: Meter, _ work: () async throws -> Void) async throws {
        var failures = 0
        while true {
            let before = meter.bytes
            do { return try await work() } catch let e as Dropped {
                try Task.checkCancellation()
                if meter.bytes > before { failures = 0 }
                guard failures < waits.count else { throw AxonError(e.why) }
                try await Task.sleep(for: .seconds(waits[failures]))
                failures += 1
            }
        }
    }

    private func fetch(_ fd: Int32, _ meter: Meter) async throws {
        var have = lseek(fd, 0, SEEK_END)
        if have > size { ftruncate(fd, 0); have = lseek(fd, 0, SEEK_SET) }
        meter.bytes = have
        if have == size { return }
        var r = URLRequest(url: url, timeoutInterval: 30)
        r.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if have > 0 { r.setValue("bytes=\(have)-", forHTTPHeaderField: "Range") }
        let writer = Writer(fd: fd, have: have, size: size, meter: meter)
        let session = URLSession(configuration: .ephemeral, delegate: writer, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task = session.dataTask(with: r)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { k in
                writer.done = k; task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    static func sha256(of file: URL) -> String? {
        let fd = open(file.path, O_RDONLY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        return try? sha256(fd)
    }
    private static func sha256(_ fd: Int32) throws -> String {
        lseek(fd, 0, SEEK_SET)
        let f = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        var h = SHA256()
        while let d = try f.read(upToCount: 4 << 20), !d.isEmpty { try Task.checkCancellation(); h.update(data: d) }
        return h.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Writes the body to the file as it arrives.
    private final class Writer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        let fd: Int32, size: Int64, meter: Meter
        var have: Int64, failure: Error?, done: CheckedContinuation<Void, Error>?
        init(fd: Int32, have: Int64, size: Int64, meter: Meter) { self.fd = fd; self.have = have; self.size = size; self.meter = meter }

        func urlSession(_: URLSession, dataTask: URLSessionDataTask, didReceive r: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            let h = r as? HTTPURLResponse, code = h?.statusCode ?? 0
            switch code {
            case 206 where h?.value(forHTTPHeaderField: "Content-Range")?.hasPrefix("bytes \(have)-") == true: break
            // The whole file again. The length tells it from the sign-in page of a public network, which must not replace what is there.
            case 200 where r.expectedContentLength == size: ftruncate(fd, 0); lseek(fd, 0, SEEK_SET); have = 0
            case 400..<500 where code != 408 && code != 429: failure = AxonError("\(r.url?.host ?? "The server") refused the download (\(code)).")
            default: failure = Dropped(why: "\(r.url?.host ?? "The server") did not send the file (\(code)).")
            }
            completionHandler(failure == nil ? .allow : .cancel)
        }
        func urlSession(_: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard failure == nil else { return }
            do {
                guard have + Int64(data.count) <= size else { throw AxonError("The server sent more than the file should have.") }
                try FileHandle(fileDescriptor: fd, closeOnDealloc: false).write(contentsOf: data)
                have += Int64(data.count)
                meter.bytes = have
            } catch { failure = error; dataTask.cancel() }
        }
        func urlSession(_: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if let failure {
                done?.resume(throwing: failure)
            } else if (error as? URLError)?.code == .cancelled {
                done?.resume(throwing: CancellationError())
            } else if let error {
                done?.resume(throwing: Dropped(why: "The connection was lost. \(error.localizedDescription)"))
            } else if have < size {
                done?.resume(throwing: Dropped(why: "The connection was lost."))
            } else {
                done?.resume()
            }
            done = nil
        }
    }
}

/// Ollama downloads, checks and keeps its own models. Axon only asks it to.
struct OllamaLibrary: Sendable {
    var url = Config.ollama, waits = Download.waits
    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 300; c.connectionProxyDictionary = [:]
        return URLSession(configuration: c)
    }()
    static var isInstalled: Bool { FileManager.default.fileExists(atPath: "/Applications/Ollama.app") || (try? Programs.path("ollama")) != nil }
    static var problem: String {
        isInstalled ? "Ollama is not running. Open it, and Axon goes on." : "Ollama is not installed. Get it from ollama.com and open it."
    }

    /// Names and digests, or nil when Ollama does not answer.
    func installed() async -> [String: String]? {
        await tags().map { Dictionary($0.map { ($0.name, $0.digest) }, uniquingKeysWith: { a, _ in a }) }
    }
    /// What each model can do, such as "tools" and "vision". Nil for a model when an older Ollama does not say.
    func abilities() async -> [String: Set<String>?]? {
        await tags().map { Dictionary($0.map { ($0.name, $0.abilities) }, uniquingKeysWith: { a, _ in a }) }
    }
    private func tags() async -> [(name: String, digest: String, abilities: Set<String>?)]? {
        guard let (data, _) = try? await Self.session.data(for: URLRequest(url: url.appendingPathComponent("api/tags"), timeoutInterval: 5)),
            let models = (try? JSONSerialization.jsonObject(with: data) as? JSON)?["models"] as? [JSON]
        else { return nil }
        return models.compactMap { m in (m["name"] as? String).map { ($0, m["digest"] as? String ?? "", (m["capabilities"] as? [String]).map(Set.init)) } }
    }

    private func ask(_ method: String, _ path: String, _ body: JSON) async throws -> JSON {
        var r = URLRequest(url: url.appendingPathComponent(path))
        r.httpMethod = method
        r.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, reply) = try await Self.session.data(for: r), j = try? JSONSerialization.jsonObject(with: data) as? JSON
        guard (reply as? HTTPURLResponse)?.statusCode == 200 else { throw AxonError(j?["error"] as? String ?? "no answer") }
        return j ?? [:]
    }
    func delete(_ name: String) async throws { _ = try await ask("DELETE", "api/delete", ["model": name]) }
    /// One small question for each use: the model has to call a tool, or to say something about a picture.
    func test(_ name: String, _ use: ModelSpec.Use) async throws {
        var message: JSON = ["role": "user", "content": "Call the tool open_app with the name Notes."]
        var body: JSON = ["model": name, "stream": false, "options": ["temperature": 0, "num_ctx": 16_384, "num_predict": 1024] as JSON]
        if use == .seeing {
            message = ["role": "user", "content": "What color is this picture?", "images": [Self.picture]]
        } else {
            let schema: JSON = ["type": "object", "properties": ["name": ["type": "string"]], "required": ["name"]]
            body["tools"] = [["type": "function", "function": ["name": "open_app", "description": "Opens an app", "parameters": schema] as JSON] as JSON]
        }
        body["messages"] = [message]
        body["think"] = use == .thinking && Config.think
        let answer = try await ask("POST", "api/chat", body)["message"] as? JSON
        let called = ((answer?["tool_calls"] as? [JSON])?.first?["function"] as? JSON)?["name"] as? String == "open_app"
        guard use == .seeing ? (answer?["content"] as? String)?.trimmed.isEmpty == false : called else { throw AxonError("it gave no useful answer") }
    }
    /// A plain red square.
    private static let picture: String = {
        let n = 64
        let c = CGContext(data: nil, width: n, height: n, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        c.setFillColor(red: 1, green: 0, blue: 0, alpha: 1); c.fill(CGRect(x: 0, y: 0, width: n, height: n))
        return NSBitmapImageRep(cgImage: c.makeImage()!).representation(using: .png, properties: [:])!.base64EncodedString()
    }()

    /// Ollama continues a partial download by itself, and stops when this connection closes.
    func pull(_ name: String, _ meter: Meter) async throws {
        try await Download.retry(waits, meter) {
            var r = URLRequest(url: url.appendingPathComponent("api/pull"))
            r.httpMethod = "POST"
            r.httpBody = try JSONSerialization.data(withJSONObject: ["model": name])
            var layers: [String: Int64] = [:]
            do {
                for try await line in try await Self.session.bytes(for: r).0.lines {
                    guard let j = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? JSON else { continue }
                    if let e = j["error"] as? String {
                        let why = "Ollama could not download \(name): \(e)"
                        throw e.has("(?i)not exist|not found|no space") ? AxonError(why) : Download.Dropped(why: why) as Error
                    }
                    if j["status"] as? String == "success" { return }
                    if let d = j["digest"] as? String, let n = j["completed"] as? Int64 { layers[d] = n; meter.bytes = max(meter.bytes, layers.values.reduce(0, +)) }
                }
            } catch let e as URLError where e.code != .cancelled {
                throw e.code == .cannotConnectToHost ? AxonError(Self.problem) : Download.Dropped(why: "The connection to Ollama was lost.") as Error
            }
            try Task.checkCancellation()
            throw Download.Dropped(why: "Ollama stopped before \(name) was complete.")
        }
    }
}
