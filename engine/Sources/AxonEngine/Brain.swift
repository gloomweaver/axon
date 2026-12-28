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
    /// Memories that fit the request. They leave the conversation when the request ends.
    var notes: String?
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
    /// The same, for a model that can pass on its reasoning while it writes it.
    func chat(_ messages: [Message], tools: [Tool], onThought: @escaping @MainActor (String) -> Void) async throws -> Message
    /// Describes a base64 image.
    func look(_ image: String, _ question: String) async throws -> String
    /// The same model for a question with a short answer, of at most so many tokens.
    func brief(_ limit: Int) -> Brain
    /// The same model with thinking explicitly turned on or off for one request.
    func withThinking(_ on: Bool) -> Brain
}
extension Brain {
    public func brief(_: Int) -> Brain { self }
    public func brief() -> Brain { brief(200) }
    public func withThinking(_: Bool) -> Brain { self }
}

extension Brain {
    public func chat(_ messages: [Message], tools: [Tool], onThought _: @escaping @MainActor (String) -> Void) async throws -> Message { try await chat(messages, tools: tools) }
}

/// The runtime for a model name. AXON_MODEL picks it: "apple" for macOS's model, "openrouter/<id>" for privacy-filtered OpenRouter, anything else for Ollama.
public func makeBrain(_ model: String = Config.model) -> Brain {
    if OpenRouter.isOpenRouter(model) { return OpenRouter(model: model, think: Config.think) }
    guard model == "apple" else { return Ollama(model: model) }
    if #available(macOS 27, *) { return AppleBrain() }
    return Missing(reason: "Apple's model needs macOS 27 or later. Set AXON_MODEL to an Ollama model instead.")
}
/// Looks up the model for every step, so a choice in the menu counts at once.
public struct ChosenBrain: Brain {
    private let thinkOverride: Bool?
    public init(think: Bool? = nil) { self.thinkOverride = think }
    private func resolved() -> Brain { let b = makeBrain(); return thinkOverride.map { b.withThinking($0) } ?? b }
    public func chat(_ messages: [Message], tools: [Tool]) async throws -> Message { try await resolved().chat(messages, tools: tools) }
    public func chat(_ messages: [Message], tools: [Tool], onThought: @escaping @MainActor (String) -> Void) async throws -> Message {
        try await resolved().chat(messages, tools: tools, onThought: onThought)
    }
    public func look(_ image: String, _ question: String) async throws -> String { try await resolved().look(image, question) }
    public func brief(_ limit: Int) -> Brain { makeBrain().brief(limit) }
    public func withThinking(_ on: Bool) -> Brain { ChosenBrain(think: on) }
}
private struct Missing: Brain {
    let reason: String
    func chat(_ messages: [Message], tools: [Tool]) async throws -> Message { throw AxonError(reason) }
    func look(_ image: String, _ question: String) async throws -> String { throw AxonError(reason) }
}

/// Looks up the program-writing model and thinking toggle for every step, so a choice in Settings counts at once.
public struct ChosenCoder: Brain {
    private let thinkOverride: Bool?
    public init(think: Bool? = nil) { self.thinkOverride = think }
    private func resolved() -> Brain { makeCoder(think: thinkOverride ?? Config.codeThink) }
    public func chat(_ messages: [Message], tools: [Tool]) async throws -> Message { try await resolved().chat(messages, tools: tools) }
    public func chat(_ messages: [Message], tools: [Tool], onThought: @escaping @MainActor (String) -> Void) async throws -> Message {
        try await resolved().chat(messages, tools: tools, onThought: onThought)
    }
    public func look(_ image: String, _ question: String) async throws -> String { try await resolved().look(image, question) }
    public func brief(_ limit: Int) -> Brain { resolved().brief(limit) }
    public func withThinking(_ on: Bool) -> Brain { ChosenCoder(think: on) }
}

/// The model that writes programs. They are longer than a step, and need room for pictures.
public func makeCoder(_ model: String = Config.codeModel, think: Bool = Config.codeThink) -> Brain {
    if OpenRouter.isOpenRouter(model) { return OpenRouter(model: model, think: think, limit: think ? 16_384 : 6000) }
    var o = Ollama(model: model)
    o.think = think; o.context = 65_536; o.limit = think ? 30_000 : 6000
    // Without thinking a model tends to go on after its program with the next one. It should see what the first one did instead.
    // With thinking the model's own settings stay, because others make it think in circles.
    o.options = think ? ["temperature": NSNull()] : ["temperature": 0.6, "stop": ["\n```\n"]]
    return o
}

public struct Ollama: Brain {
    var url = Config.ollama
    var fixedModel: String?, think: Bool?, context = 16_384, limit = 4096, options: JSON = [:]
    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 1200; c.connectionProxyDictionary = [:]
        return URLSession(configuration: c)
    }()
    private static var options: JSON { ["temperature": 0, "num_ctx": 16_384, "num_predict": 4096] }
    public init(model: String? = nil) { self.fixedModel = model }
    public func brief(_ limit: Int) -> Brain {
        var o = self
        o.think = false; o.limit = limit; o.options = [:]
        return o
    }
    public func withThinking(_ on: Bool) -> Brain {
        var o = self
        o.think = on
        return o
    }

    /// The message (with streamed content/thinking/tool_calls merged), and the final reply chunk around it.
    private func post(_ body: JSON, onThought: (@MainActor (String) -> Void)? = nil) async throws -> (JSON, JSON) {
        var r = URLRequest(url: url.appendingPathComponent("api/chat"))
        r.httpMethod = "POST"
        r.httpBody = try JSONSerialization.data(withJSONObject: body.merging(["stream": onThought != nil, "keep_alive": "15m"]) { a, _ in a })
        var all: JSON?, last: JSON = [:], content = "", thinking = "", calls: [JSON] = []
        do {
            let (bytes, reply) = try await Self.session.bytes(for: r)
            let status = (reply as? HTTPURLResponse)?.statusCode ?? 0
            if status == 404, let name = body["model"] as? String {
                throw AxonError("\(name) is not downloaded yet. \(ModelSpec.list.contains { $0.name == name } ? "Axon's settings show the download." : "Run: ollama pull \(name)")")
            }
            for try await line in bytes.lines {
                let j = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? JSON
                if let j { last = j }
                let m = try Self.message(j, status)
                if m.isEmpty { return ([:], [:]) }
                all = m
                content += m["content"] as? String ?? ""
                calls += m["tool_calls"] as? [JSON] ?? []
                if let t = m["thinking"] as? String, !t.isEmpty {
                    thinking += t
                    await onThought?(t)
                }
            }
        } catch let e as URLError where e.code == .cancelled { throw CancellationError() } catch let e as URLError where e.code == .cannotConnectToHost {
            throw AxonError("Axon can't reach its language model. Open Ollama, then try again.")
        }
        guard var m = all else { throw AxonError("Ollama: no answer") }
        m["content"] = content; m["tool_calls"] = calls
        if !thinking.isEmpty { m["thinking"] = thinking }
        return (m, last)
    }
    /// Now and then a model writes a tool call that Ollama cannot read. That counts as no answer, so the model is asked again and the task goes on.
    static func message(_ j: JSON?, _ status: Int) throws -> JSON {
        if status == 200, j?["error"] == nil, let m = j?["message"] as? JSON { return m }
        let error = j?["error"] as? String ?? "no answer"
        if error.has("(?i)\\bXML syntax error") { return [:] }
        throw AxonError("Ollama: \(error)")
    }
    static func encode(_ m: Message) -> JSON {
        // The model would take such marks on a page for the end of the message, and what follows for the person's words.
        var j: JSON = ["role": m.role, "content": m.content.replacing(#"(?i)<(?=\||/?(think|tool_call|tool_response)\b)"#, with: "‹")]
        if !m.calls.isEmpty { j["tool_calls"] = m.calls.map { ["function": ["name": $0.name, "arguments": $0.args] as JSON] } }
        if let t = m.toolName { j["tool_name"] = t }
        if !m.images.isEmpty { j["images"] = m.images }
        return j
    }
    public func chat(_ messages: [Message], tools: [Tool]) async throws -> Message { try await chat(messages, tools: tools) { _ in } }
    public func chat(_ messages: [Message], tools: [Tool], onThought: @escaping @MainActor (String) -> Void) async throws -> Message {
        let name = ModelRecord.load().model(fixedModel ?? Config.model, for: .thinking), asked = Date()
        let opts: JSON = ["temperature": 0, "num_ctx": context, "num_predict": limit].merging(options) { $1 }.filter { !($0.value is NSNull) }
        let request: JSON = [
            "model": name, "messages": messages.map(Self.encode), "think": think ?? Config.think, "options": opts,
            "tools": tools.map { ["type": "function", "function": ["name": $0.name, "description": $0.description, "parameters": $0.schema] as JSON] as JSON },
        ]
        let (m, j) = try await post(request, onThought: onThought)
        let calls = (m["tool_calls"] as? [JSON] ?? []).compactMap { $0["function"] as? JSON }.map { ToolCall($0["name"] as? String ?? "", $0["arguments"] as? JSON ?? [:]) }
        let content = m["content"] as? String ?? ""
        if let t = m["thinking"] as? String, !t.isEmpty { Trace.note(.thinking, name, t) }
        Trace.note(
            .model, "\(name), \(j["prompt_eval_count"] ?? "?") tokens in, \(j["eval_count"] ?? "?") out", ([content] + calls.map { "\($0.name) \(json($0.args))" }).filter { !$0.isEmpty }.joined(separator: "\n"),
            took: -asked.timeIntervalSinceNow)
        return Message(role: "assistant", content: content, calls: calls)
    }
    public func look(_ image: String, _ question: String) async throws -> String {
        let name = ModelRecord.load().model(Config.visionModel, for: .seeing), asked = Date()
        // With another context size than in chat, Ollama would load the same model again.
        let (m, _) = try await post(["model": name, "think": Config.visionThink, "options": Self.options, "messages": [["role": "user", "content": question, "images": [image]] as JSON]])
        let seen = m["content"] as? String ?? ""
        if let t = m["thinking"] as? String, !t.isEmpty { Trace.note(.thinking, name, t) }
        Trace.note(.model, "\(name), looking at a picture", seen, took: -asked.timeIntervalSinceNow, picture: image)
        return seen
    }
}
