import AxonDaemonCore
import Foundation

public typealias JSON = [String: Any]

public struct Tool {
    public let name: String, description: String, schema: JSON
    public init(name: String, description: String, schema: JSON) { self.name = name; self.description = description; self.schema = schema }
    init(_ j: JSON) { self.init(name: j["name"] as? String ?? "", description: j["description"] as? String ?? "", schema: j["inputSchema"] as? JSON ?? [:]) }
}

public struct ToolOutput {
    public var text: String, structured: JSON?, images: [String], isError: Bool
    /// The screen after the call, for the agent.
    var screen: Screen?
    public init(_ text: String, structured: JSON? = nil, images: [String] = [], isError: Bool = false) { self.text = text; self.structured = structured; self.images = images; self.isError = isError }
    /// From an MCP tool result.
    init(content: [JSON], structured: JSON?, isError: Bool) {
        self.init(content.compactMap { $0["text"] as? String }.joined(separator: "\n"), structured: structured, images: content.compactMap { $0["data"] as? String }, isError: isError)
    }
}

/// What the agent needs from a target. Cancelling the surrounding task stops the call.
public protocol ToolClient: AnyObject {
    func listTools() async throws -> [Tool]
    func call(_ name: String, _ args: JSON) async throws -> ToolOutput
    func close() async
}

/// The daemon's tools for this screen, run inside this process.
public final class LocalTools: ToolClient {
    private let tools: AxonTools
    private let queue = DispatchQueue(label: "axon.tools", attributes: .concurrent)
    public init(highlight: Bool) { tools = AxonTools(highlight: highlight) }
    public func listTools() async throws -> [Tool] { tools.definitions.map(Tool.init) }
    public func call(_ name: String, _ args: JSON) async throws -> ToolOutput {
        let cancel = Cancellation()
        let out: ToolOutput = await withTaskCancellationHandler {
            await withCheckedContinuation { k in
                queue.async { [tools] in // tools block, and some of them wait for the main thread
                    do {
                        guard let r = try tools.call(name, args, cancel: cancel) else { return k.resume(returning: ToolOutput("There is no tool named \(name).", isError: true)) }
                        k.resume(returning: ToolOutput(content: r.content, structured: r.structured, isError: r.isError))
                    } catch { k.resume(returning: ToolOutput((error as? ToolError)?.description ?? error.localizedDescription, isError: true)) }
                }
            }
        } onCancel: {
            cancel.cancel()
        }
        try Task.checkCancellation()
        return out
    }
    public func close() async {}
}

/// An MCP client for one server: the daemon in a VM over HTTP, or a program over stdin and stdout.
public final class MCPClient: ToolClient, @unchecked Sendable {
    private enum Link {
        case http(URL, String, URLSession)
        case stdio(Process, FileHandle)
    }
    private let link: Link
    private let lock = NSLock()
    private var nextID = 1
    private var session: String?
    private var waiting: [Int: CheckedContinuation<JSON, Error>] = [:]
    private var ended: String?

    private init(_ link: Link) { self.link = link }

    public static func http(_ url: URL, token: String) async throws -> MCPClient {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 620; c.connectionProxyDictionary = [:]
        let m = MCPClient(.http(url, token, URLSession(configuration: c)))
        try await m.handshake()
        return m
    }
    public static func stdio(_ program: String, _ args: [String], environment: [String: String] = [:]) async throws -> MCPClient {
        let p = Process(), i = Pipe(), o = Pipe()
        p.executableURL = URL(fileURLWithPath: try Programs.path(program))
        p.arguments = args
        p.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
        p.standardInput = i; p.standardOutput = o; p.standardError = FileHandle.nullDevice
        _ = fcntl(i.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try p.run()
        let m = MCPClient(.stdio(p, i.fileHandleForWriting))
        Thread.detachNewThread { m.read(o.fileHandleForReading) }
        do { try await m.handshake() } catch { await m.close(); throw error }
        return m
    }

    private func handshake() async throws {
        _ = try await request("initialize", ["protocolVersion": "2025-06-18", "capabilities": JSON(), "clientInfo": ["name": "axon", "version": "0.4.0"]])
        try await notify("notifications/initialized", [:])
    }
    public func listTools() async throws -> [Tool] {
        var all: [Tool] = [], cursor: String?
        repeat {
            let r = try await request("tools/list", cursor.map { ["cursor": $0] } ?? [:])
            all += (r["tools"] as? [JSON] ?? []).map(Tool.init)
            cursor = r["nextCursor"] as? String
        } while cursor != nil
        return all
    }
    public func call(_ name: String, _ args: JSON) async throws -> ToolOutput {
        let r = try await request("tools/call", ["name": name, "arguments": args])
        return ToolOutput(content: r["content"] as? [JSON] ?? [], structured: r["structuredContent"] as? JSON, isError: r["isError"] as? Bool ?? false)
    }
    public func close() async {
        switch link {
        case .http(_, _, let s): s.invalidateAndCancel()
        case .stdio(let p, let i):
            try? i.close()
            // A server ends when its input ends. One that does not is stopped.
            for _ in 0..<30 where p.isRunning { try? await Task.sleep(for: .milliseconds(100)) }
            if p.isRunning { p.terminate() }
        }
    }

    private func body(_ o: JSON) throws -> Data { try JSONSerialization.data(withJSONObject: o.merging(["jsonrpc": "2.0"]) { a, _ in a }, options: [.withoutEscapingSlashes]) }
    private func unwrap(_ m: JSON) throws -> JSON {
        if let e = m["error"] as? JSON { throw AxonError(e["message"] as? String ?? "The tool server reported an error.") }
        return m["result"] as? JSON ?? [:]
    }
    private func notify(_ method: String, _ params: JSON) async throws {
        let d = try body(["method": method, "params": params])
        switch link {
        case .http: _ = try await post(d)
        case .stdio(_, let i): try write(d, i)
        }
    }
    private func write(_ d: Data, _ to: FileHandle) throws { lock.lock(); defer { lock.unlock() }; try to.write(contentsOf: d + [0x0A]) }

    private func request(_ method: String, _ params: JSON) async throws -> JSON {
        try Task.checkCancellation()
        let id = lock.withLock {
            defer { nextID += 1 }; return nextID
        }
        let d = try body(["id": id, "method": method, "params": params])
        switch link {
        case .http:
            // Cancelling closes the connection, and the daemon stops a call whose caller has hung up.
            do { return try unwrap(try await post(d)) } catch let e as URLError where e.code == .cancelled { throw CancellationError() }
        case .stdio(_, let i):
            return try unwrap(
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { k in
                        let gone: String? = lock.withLock {
                            if ended == nil { waiting[id] = k }; return ended
                        }
                        if let gone { return k.resume(throwing: AxonError(gone)) }
                        if Task.isCancelled { finish(id, .failure(CancellationError())); return }
                        do { try write(d, i) } catch { finish(id, .failure(error)) }
                    }
                } onCancel: {
                    if let c = try? body(["method": "notifications/cancelled", "params": ["requestId": id]]) { try? write(c, i) }
                    finish(id, .failure(CancellationError()))
                })
        }
    }
    private func finish(_ id: Int, _ r: Result<JSON, Error>) { lock.withLock { waiting.removeValue(forKey: id) }?.resume(with: r) }

    private func post(_ d: Data) async throws -> JSON {
        guard case .http(let url, let token, let s) = link else { return [:] }
        var r = URLRequest(url: url)
        r.httpMethod = "POST"; r.httpBody = d
        r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.setValue("application/json", forHTTPHeaderField: "Accept") // an event stream would only wrap the same answer, which may be a large picture
        if let id = lock.withLock({ session }) { r.setValue(id, forHTTPHeaderField: "Mcp-Session-Id") }
        let (data, reply) = try await s.data(for: r)
        let h = reply as! HTTPURLResponse
        guard (200..<300).contains(h.statusCode) else { throw AxonError("The daemon answered \(h.statusCode).") }
        if let id = h.value(forHTTPHeaderField: "Mcp-Session-Id") { lock.withLock { session = id } }
        if data.isEmpty { return [:] }
        var json = data
        if h.mimeType == "text/event-stream" {
            json = Data(String(decoding: data, as: UTF8.self).components(separatedBy: "\n").filter { $0.hasPrefix("data:") }.map { $0.dropFirst(5) }.joined().utf8)
        }
        return try JSONSerialization.jsonObject(with: json) as? JSON ?? [:]
    }

    private func read(_ from: FileHandle) {
        var pending = Data()
        while case let d = from.availableData, !d.isEmpty {
            pending.append(d)
            while let nl = pending.firstIndex(of: 0x0A) {
                if let m = try? JSONSerialization.jsonObject(with: pending[pending.startIndex..<nl]) as? JSON, m["method"] == nil, let id = m["id"] as? Int { finish(id, .success(m)) }
                pending = Data(pending[(nl + 1)...])
            }
        }
        let left: [CheckedContinuation<JSON, Error>] = lock.withLock {
            ended = "The tool server stopped."; defer { waiting = [:] }; return Array(waiting.values)
        }
        for k in left { k.resume(throwing: AxonError("The tool server stopped.")) }
    }
}
