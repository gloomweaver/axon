import Foundation

public struct ToolCall { public var name: String, args: JSON; public init(_ name: String, _ args: JSON) { self.name = name; self.args = args } }
public struct Message {
    public var role: String, content: String, calls: [ToolCall] = [], toolName: String?
    /// The full screen after the call.
    public var tree: String?
    /// What changed since the last screen in the conversation. Nil when the model needs the full one.
    public var diff: String?
    /// What a password manager showed.
    var secret = false
    /// What the person was pointing at. Sent after the content, during this request only.
    var note: String?
    public init(role: String, content: String, calls: [ToolCall] = [], toolName: String? = nil, tree: String? = nil) {
        self.role = role; self.content = content; self.calls = calls; self.toolName = toolName; self.tree = tree
    }
}
/// A model runtime. The agent keeps the history and runs the tools, so a brain only answers one step.
public protocol Brain {
    /// One step: the calls to make next, or text without calls when the task is over. The first message is the system prompt.
    /// A brain with a small context shortens the messages itself.
    func chat(_ messages: [Message], tools: [Tool]) async throws -> Message
    /// The same, for a model that can pass on its reasoning while it writes it.
    func chat(_ messages: [Message], tools: [Tool], onThought: @escaping @MainActor (String) -> Void) async throws -> Message
    /// Describes a base64 image.
    func look(_ image: String, _ question: String) async throws -> String
}

extension Brain {
    public func chat(_ messages: [Message], tools: [Tool], onThought _: @escaping @MainActor (String) -> Void) async throws -> Message { try await chat(messages, tools: tools) }
}

/// The runtime for a model name. AXON_MODEL picks it: "apple" for the model built into macOS, anything else for Ollama.
public func makeBrain(_ model: String = Config.model) -> Brain {
    guard model == "apple" else { return Ollama(model: model) }
    if #available(macOS 27, *) { return AppleBrain() }
    return Missing(reason: "Apple's model needs macOS 27 or later. Set AXON_MODEL to an Ollama model instead.")
}
/// Looks up the model for every step, so a choice in the menu counts at once.
public struct ChosenBrain: Brain {
    public init() {}
    public func chat(_ messages: [Message], tools: [Tool]) async throws -> Message { try await makeBrain().chat(messages, tools: tools) }
    public func chat(_ messages: [Message], tools: [Tool], onThought: @escaping @MainActor (String) -> Void) async throws -> Message {
        try await makeBrain().chat(messages, tools: tools, onThought: onThought)
    }
    public func look(_ image: String, _ question: String) async throws -> String { try await makeBrain().look(image, question) }
}
private struct Missing: Brain {
    let reason: String
    func chat(_ messages: [Message], tools: [Tool]) async throws -> Message { throw AxonError(reason) }
    func look(_ image: String, _ question: String) async throws -> String { throw AxonError(reason) }
}

public struct Ollama: Brain {
    var url = Config.ollama
    var fixedModel: String?, think: Bool?
    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 300; c.connectionProxyDictionary = [:]
        return URLSession(configuration: c)
    }()
    private static var options: JSON { ["temperature": 0, "num_ctx": 16_384, "num_predict": 4096] }
    public init(model: String? = nil) { self.fixedModel = model }

    /// With onThought the answer comes in pieces, and the reasoning is passed on at once.
    private func post(_ body: JSON, onThought: (@MainActor (String) -> Void)? = nil) async throws -> JSON {
        var r = URLRequest(url: url.appendingPathComponent("api/chat"))
        r.httpMethod = "POST"
        r.httpBody = try JSONSerialization.data(withJSONObject: body.merging(["stream": onThought != nil, "keep_alive": "15m"]) { a, _ in a })
        var all: JSON?, content = "", calls: [JSON] = []
        do {
            let (bytes, reply) = try await Self.session.bytes(for: r)
            let status = (reply as? HTTPURLResponse)?.statusCode ?? 0
            if status == 404, let name = body["model"] as? String {
                throw AxonError("\(name) is not downloaded yet. \(ModelSpec.list.contains { $0.name == name } ? "Axon's settings show the download." : "Run: ollama pull \(name)")")
            }
            for try await line in bytes.lines {
                let j = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? JSON
                let m = try Self.message(j, status)
                if m.isEmpty { return [:] }
                all = m
                content += m["content"] as? String ?? ""
                calls += m["tool_calls"] as? [JSON] ?? []
                if let t = m["thinking"] as? String, !t.isEmpty { await onThought?(t) }
            }
        } catch let e as URLError where e.code == .cancelled { throw CancellationError() } catch let e as URLError where e.code == .cannotConnectToHost {
            throw AxonError("Axon can't reach its language model. Open Ollama, then try again.")
        }
        guard var m = all else { throw AxonError("Ollama: no answer") }
        m["content"] = content; m["tool_calls"] = calls
        return m
    }
    /// Now and then a model writes a tool call that Ollama cannot read. That counts as no answer, so the model is asked again and the task goes on.
    static func message(_ j: JSON?, _ status: Int) throws -> JSON {
        if status == 200, j?["error"] == nil, let m = j?["message"] as? JSON { return m }
        let error = j?["error"] as? String ?? "no answer"
        if error.has("(?i)\\bXML syntax error") { return [:] }
        throw AxonError("Ollama: \(error)")
    }
    static func encode(_ m: Message) -> JSON {
        var j: JSON = ["role": m.role, "content": m.content]
        if !m.calls.isEmpty { j["tool_calls"] = m.calls.map { ["function": ["name": $0.name, "arguments": $0.args] as JSON] } }
        if let t = m.toolName { j["tool_name"] = t }
        return j
    }
    public func chat(_ messages: [Message], tools: [Tool]) async throws -> Message { try await chat(messages, tools: tools) { _ in } }
    public func chat(_ messages: [Message], tools: [Tool], onThought: @escaping @MainActor (String) -> Void) async throws -> Message {
        let request: JSON = [
            "model": ModelRecord.load().model(fixedModel ?? Config.model, for: .thinking), "messages": messages.map(Self.encode), "think": think ?? Config.think, "options": Self.options,
            "tools": tools.map { ["type": "function", "function": ["name": $0.name, "description": $0.description, "parameters": $0.schema] as JSON] as JSON },
        ]
        let m = try await post(request, onThought: onThought)
        let calls = (m["tool_calls"] as? [JSON] ?? []).compactMap { $0["function"] as? JSON }.map { ToolCall($0["name"] as? String ?? "", $0["arguments"] as? JSON ?? [:]) }
        return Message(role: "assistant", content: m["content"] as? String ?? "", calls: calls)
    }
    public func look(_ image: String, _ question: String) async throws -> String {
        // With another context size than in chat, Ollama would load the same model again.
        try await post(["model": ModelRecord.load().model(Config.visionModel, for: .seeing), "think": false, "options": Self.options, "messages": [["role": "user", "content": question, "images": [image]] as JSON]])["content"] as? String ?? ""
    }
}
