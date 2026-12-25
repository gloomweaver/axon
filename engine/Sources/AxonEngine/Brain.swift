import Foundation

public struct ToolCall { public var name: String, args: JSON; public init(_ name: String, _ args: JSON) { self.name = name; self.args = args } }
public struct Message {
    public var role: String, content: String, calls: [ToolCall] = [], toolName: String?
    /// Screen contents after the call. Only the newest one is sent to the model.
    public var tree: String?
    public init(role: String, content: String, calls: [ToolCall] = [], toolName: String? = nil, tree: String? = nil) {
        self.role = role; self.content = content; self.calls = calls; self.toolName = toolName; self.tree = tree
    }
}
public protocol Brain {
    func chat(_ messages: [Message], tools: [Tool]) async throws -> Message
    /// Describes a base64 image.
    func look(_ image: String, _ question: String) async throws -> String
}

public struct Ollama: Brain {
    var url = Config.ollama, model = Config.model, vision = Config.visionModel, think = Config.think
    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 300; c.connectionProxyDictionary = [:]
        return URLSession(configuration: c)
    }()
    public init() {}

    private func post(_ body: JSON) async throws -> JSON {
        var r = URLRequest(url: url.appendingPathComponent("api/chat"))
        r.httpMethod = "POST"
        r.httpBody = try JSONSerialization.data(withJSONObject: body.merging(["stream": false, "keep_alive": "15m"]) { a, _ in a })
        let data: Data, reply: URLResponse
        do { (data, reply) = try await Self.session.data(for: r) } catch let e as URLError where e.code == .cancelled { throw CancellationError() } catch let e as URLError
            where e.code == .cannotConnectToHost
        { throw AxonError("Ollama is not running. Start it with: ollama serve") }
        let j = try? JSONSerialization.jsonObject(with: data) as? JSON
        if (reply as? HTTPURLResponse)?.statusCode == 404, let name = body["model"] as? String {
            throw AxonError("\(name) is not downloaded yet. \(ModelSpec.list.contains { $0.name == name } ? "Axon's menu shows the download." : "Run: ollama pull \(name)")")
        }
        guard (reply as? HTTPURLResponse)?.statusCode == 200, let m = j?["message"] as? JSON else { throw AxonError("Ollama: \(j?["error"] as? String ?? "no answer")") }
        return m
    }
    static func encode(_ m: Message) -> JSON {
        var j: JSON = ["role": m.role, "content": m.content]
        if !m.calls.isEmpty { j["tool_calls"] = m.calls.map { ["function": ["name": $0.name, "arguments": $0.args] as JSON] } }
        if let t = m.toolName { j["tool_name"] = t }
        return j
    }
    public func chat(_ messages: [Message], tools: [Tool]) async throws -> Message {
        let m = try await post([
            "model": ModelRecord.load().model(model, for: .thinking), "messages": messages.map(Self.encode), "think": think,
            "options": ["temperature": 0, "num_ctx": 16_384, "num_predict": 4096] as JSON,
            "tools": tools.map { ["type": "function", "function": ["name": $0.name, "description": $0.description, "parameters": $0.schema] as JSON] as JSON },
        ])
        let calls = (m["tool_calls"] as? [JSON] ?? []).compactMap { $0["function"] as? JSON }.map { ToolCall($0["name"] as? String ?? "", $0["arguments"] as? JSON ?? [:]) }
        return Message(role: "assistant", content: m["content"] as? String ?? "", calls: calls)
    }
    public func look(_ image: String, _ question: String) async throws -> String {
        try await post(["model": ModelRecord.load().model(vision, for: .seeing), "options": ["temperature": 0], "messages": [["role": "user", "content": question, "images": [image]] as JSON]])[
            "content"] as? String ?? ""
    }
}
