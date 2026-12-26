import Foundation

public struct ToolCall { public var name: String, args: JSON; public init(_ name: String, _ args: JSON) { self.name = name; self.args = args } }
public struct Message {
    public var role: String, content: String, calls: [ToolCall] = [], toolName: String?
    /// Screen contents after the call. Only the newest one is sent to the model.
    public var tree: String?
    /// Base64 pictures the model sees with the text.
    public var images: [String] = []
    public init(role: String, content: String, calls: [ToolCall] = [], toolName: String? = nil, tree: String? = nil) {
        self.role = role; self.content = content; self.calls = calls; self.toolName = toolName; self.tree = tree
    }
}
/// A model runtime. The agent keeps the history and runs the tools, so a brain only answers one step.
public protocol Brain {
    /// One step: the calls to make next, or text without calls when the task is over. The first message is the system prompt.
    /// A brain with a small context shortens the messages itself.
    func chat(_ messages: [Message], tools: [Tool]) async throws -> Message
    /// Describes a base64 image.
    func look(_ image: String, _ question: String) async throws -> String
    /// The same model for a question with a short answer, of at most so many tokens.
    func brief(_ limit: Int) -> Brain
}
extension Brain {
    public func brief(_: Int) -> Brain { self }
    public func brief() -> Brain { brief(200) }
}

/// The runtime for a model name. AXON_MODEL picks it.
public func makeBrain(_ model: String = Config.model) -> Brain {
    Ollama(model: model)
}

/// The model that writes programs. They are longer than a step, and need room for pictures.
public func makeCoder(_ model: String = Config.codeModel) -> Brain {
    var o = Ollama(model: model)
    o.think = Config.codeThink; o.context = 65_536; o.limit = o.think ? 30_000 : 6000
    // Without thinking a model tends to go on after its program with the next one. It should see what the first one did instead.
    // With thinking the model's own settings stay, because others make it think in circles.
    o.options = o.think ? ["temperature": NSNull()] : ["temperature": 0.6, "stop": ["\n```\n"]]
    return o
}

public struct Ollama: Brain {
    var url = Config.ollama, model: String, vision = Config.visionModel, think = Config.think, context = 16_384, limit = 4096, options: JSON = [:]
    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 1200; c.connectionProxyDictionary = [:]
        return URLSession(configuration: c)
    }()
    public init(model: String = Config.model) { self.model = model }
    public func brief(_ limit: Int) -> Brain {
        var o = self
        o.think = false; o.limit = limit; o.options = [:]
        return o
    }

    private func post(_ body: JSON) async throws -> JSON {
        var r = URLRequest(url: url.appendingPathComponent("api/chat"))
        r.httpMethod = "POST"
        r.httpBody = try JSONSerialization.data(withJSONObject: body.merging(["stream": false, "keep_alive": "15m"]) { a, _ in a })
        let data: Data, reply: URLResponse
        do { (data, reply) = try await Self.session.data(for: r) } catch let e as URLError where e.code == .cancelled { throw CancellationError() } catch let e as URLError
            where e.code == .cannotConnectToHost
        { throw AxonError("Ollama is not running. Start it with: ollama serve") }
        let j = try? JSONSerialization.jsonObject(with: data) as? JSON
        guard (reply as? HTTPURLResponse)?.statusCode == 200, let m = j?["message"] as? JSON else { throw AxonError("Ollama: \(j?["error"] as? String ?? "no answer")") }
        return m
    }
    static func encode(_ m: Message) -> JSON {
        // The model would take such marks on a page for the end of the message, and what follows for the person's words.
        var j: JSON = ["role": m.role, "content": m.content.replacing(#"(?i)<(?=\||/?(think|tool_call|tool_response)\b)"#, with: "‹")]
        if !m.calls.isEmpty { j["tool_calls"] = m.calls.map { ["function": ["name": $0.name, "arguments": $0.args] as JSON] } }
        if let t = m.toolName { j["tool_name"] = t }
        if !m.images.isEmpty { j["images"] = m.images }
        return j
    }
    public func chat(_ messages: [Message], tools: [Tool]) async throws -> Message {
        let m = try await post([
            "model": model, "messages": messages.map(Self.encode), "think": think, "options": (["temperature": 0, "num_ctx": context, "num_predict": limit].merging(options) { $1 }.filter { !($0.value is NSNull) }) as JSON,
            "tools": tools.map { ["type": "function", "function": ["name": $0.name, "description": $0.description, "parameters": $0.schema] as JSON] as JSON },
        ])
        let calls = (m["tool_calls"] as? [JSON] ?? []).compactMap { $0["function"] as? JSON }.map { ToolCall($0["name"] as? String ?? "", $0["arguments"] as? JSON ?? [:]) }
        return Message(role: "assistant", content: m["content"] as? String ?? "", calls: calls)
    }
    public func look(_ image: String, _ question: String) async throws -> String {
        try await post(["model": vision, "options": ["temperature": 0], "messages": [["role": "user", "content": question, "images": [image]] as JSON]])["content"] as? String ?? ""
    }
}
