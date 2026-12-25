import Foundation

/// JSON-RPC handling for MCP, independent of the transport.
public final class MCPServer {
    public static let version = "0.3.0"
    static let protocols = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
    private let tools: ToolProvider
    private let lock = NSLock()
    private var running: [String: Cancellation] = [:]

    public init(tools: ToolProvider) { self.tools = tools }

    /// Returns the encoded reply, or nil when the message needs none. `scope` separates clients that reuse request ids.
    public func handle(_ data: Data, scope: String, cancel: Cancellation = Cancellation()) -> Data? {
        guard let parsed = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
            return Self.error(NSNull(), -32700, "Parse error")
        }
        guard let msg = parsed as? [String: Any], msg["jsonrpc"] as? String == "2.0" else {
            return Self.error(NSNull(), -32600, "Invalid request")
        }
        guard let method = msg["method"] as? String else { return nil } // a response; this server sends no requests
        let params = msg["params"] as? [String: Any] ?? [:]
        guard let id = msg["id"], id is String || id is NSNumber else {
            if method == "notifications/cancelled", let rid = params["requestId"] {
                lock.lock(); let c = running["\(scope)|\(rid)"]; lock.unlock()
                c?.cancel()
            }
            return nil
        }
        switch method {
        case "initialize":
            let asked = params["protocolVersion"] as? String ?? ""
            return Self.result(
                id,
                [
                    "protocolVersion": Self.protocols.contains(asked) ? asked : Self.protocols[0],
                    "capabilities": ["tools": [String: Any]()],
                    "serverInfo": ["name": "axon-daemon", "version": Self.version],
                ])
        case "ping": return Self.result(id, [:])
        case "tools/list": return Self.result(id, ["tools": tools.definitions])
        case "tools/call":
            guard let name = params["name"] as? String else { return Self.error(id, -32602, "Missing tool name") }
            let key = "\(scope)|\(id)"
            lock.lock(); running[key] = cancel; lock.unlock()
            defer { lock.lock(); running[key] = nil; lock.unlock() }
            var r: ToolResult
            do {
                guard let ok = try tools.call(name, params["arguments"] as? [String: Any] ?? [:], cancel: cancel) else {
                    return Self.error(id, -32602, "Unknown tool: \(name)")
                }
                r = ok
            } catch let e as ToolError { r = .text(e.description, isError: true) } catch { r = .text("\(error.localizedDescription)", isError: true) }
            var body: [String: Any] = ["content": r.content, "isError": r.isError]
            if let s = r.structured { body["structuredContent"] = s }
            return Self.result(id, body)
        default: return Self.error(id, -32601, "Method not found: \(method)")
        }
    }

    static func encode(_ o: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: o, options: [.withoutEscapingSlashes])) ?? Data()
    }
    static func result(_ id: Any, _ r: [String: Any]) -> Data { encode(["jsonrpc": "2.0", "id": id, "result": r]) }
    static func error(_ id: Any, _ code: Int, _ m: String) -> Data {
        encode(["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": m]])
    }
}

/// Newline-delimited JSON on stdin and stdout.
public enum StdioTransport {
    /// Blocks until stdin closes.
    public static func run(_ server: MCPServer) {
        let q = DispatchQueue(label: "axon.stdio", attributes: .concurrent)
        let lock = NSLock()
        while let line = readLine(strippingNewline: true) {
            guard !line.isEmpty else { continue }
            q.async {
                guard var out = server.handle(Data(line.utf8), scope: "stdio") else { return }
                out.append(0x0A)
                lock.lock(); defer { lock.unlock() }
                try? FileHandle.standardOutput.write(contentsOf: out)
            }
        }
    }
}
