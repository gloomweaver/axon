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
    /// The same model for a question with a one-line answer.
    func brief() -> Brain
}
extension Brain { public func brief() -> Brain { self } }

/// The runtime for a model name, which is read before each step, because the settings can change it.
public func makeBrain(_ model: @autoclosure @escaping () -> String = Config.model) -> Brain {
    Ollama(model: model())
}

/// The model that writes programs. They are longer than a step, and need room for pictures.
public func makeCoder(_ model: @autoclosure @escaping () -> String = Config.codeModel) -> Brain {
    var o = Ollama(model: model())
    o.think = Config.codeThink; o.context = 65_536; o.limit = Config.codeThink ? 30_000 : 6000
    // Without thinking a model tends to go on after its program with the next one. It should see what the first one did instead.
    // With thinking the model's own settings stay, because others make it think in circles.
    o.options = Config.codeThink ? ["temperature": NSNull()] : ["temperature": 0.6, "stop": ["\n```\n"]]
    return o
}

public struct Ollama: Brain {
    var url = Config.ollama, model: () -> String, context = 16_384, limit = 4096, options: JSON = [:]
    /// Nil follows the setting.
    var think: Bool?
    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 1200; c.connectionProxyDictionary = [:]
        return URLSession(configuration: c)
    }()
    public init(model: @autoclosure @escaping () -> String = Config.model) { self.model = model }
    public func brief() -> Brain {
        var o = self
        o.think = false; o.limit = 200; o.options = [:]
        return o
    }

    /// The message, and the whole reply around it.
    private func post(_ body: JSON) async throws -> (JSON, JSON) {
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
        return (m, j ?? [:])
    }
    static func encode(_ m: Message) -> JSON {
        var j: JSON = ["role": m.role, "content": m.content]
        if !m.calls.isEmpty { j["tool_calls"] = m.calls.map { ["function": ["name": $0.name, "arguments": $0.args] as JSON] } }
        if let t = m.toolName { j["tool_name"] = t }
        if !m.images.isEmpty { j["images"] = m.images }
        return j
    }
    public func chat(_ messages: [Message], tools: [Tool]) async throws -> Message {
        let name = ModelRecord.load().model(model(), for: .thinking), asked = Date()
        let (m, j) = try await post([
            "model": name, "messages": messages.map(Self.encode), "think": think ?? Config.think,
            "options": (["temperature": 0, "num_ctx": context, "num_predict": limit].merging(options) { $1 }.filter { !($0.value is NSNull) }) as JSON,
            "tools": tools.map { ["type": "function", "function": ["name": $0.name, "description": $0.description, "parameters": $0.schema] as JSON] as JSON },
        ])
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
        let (m, _) = try await post(["model": name, "options": ["temperature": 0], "messages": [["role": "user", "content": question, "images": [image]] as JSON]])
        let seen = m["content"] as? String ?? ""
        Trace.note(.model, "\(name), looking at a picture", seen, took: -asked.timeIntervalSinceNow, picture: image)
        return seen
    }
}
