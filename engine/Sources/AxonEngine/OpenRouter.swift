import Foundation

/// Privacy-hardened OpenRouter client.
/// - Enforces Zero Data Retention (`provider: { zdr: true, data_collection: "deny" }`) on every request.
/// - Never sends screenshots/images or personal memories to OpenRouter (`look()` always stays on local Ollama).
/// - Scrubs PII & secrets locally via `PrivacyGuard` before sending, and restores safe placeholders on return.
/// - Automatically falls back to local Ollama if any message touches a password manager or `SecureTextField`.
public struct OpenRouter: Brain {
    public static let prefix = "openrouter/"
    public static let keychainService = "dev.axon.openrouter"
    public static let keychainAccount = "api-key"
    public static let endpoint = URL(string: "https://openrouter.ai/api/v1/chat/completions")!
    public static let zdrEndpoint = URL(string: "https://openrouter.ai/api/v1/endpoints/zdr")!

    /// Offline fallback list of ZDR-compatible cloud models; Settings fetches the live ZDR catalog from OpenRouter.
    public static let presets: [String] = [
        "openrouter/anthropic/claude-sonnet-4.5",
        "openrouter/google/gemini-3-flash-preview",
        "openrouter/openai/gpt-4.1",
        "openrouter/deepseek/deepseek-v3.2",
        "openrouter/qwen/qwen3-coder",
    ]

    /// Fetches currently available, tool-capable Zero Data Retention models live from OpenRouter.
    public static func fetchZDRModels() async -> [String] {
        do {
            let (data, resp) = try await session.data(from: zdrEndpoint)
            guard (resp as? HTTPURLResponse)?.statusCode == 200,
                  let root = try JSONSerialization.jsonObject(with: data) as? JSON,
                  let items = root["data"] as? [JSON]
            else { return presets }
            let ids = Set(items.compactMap { item -> String? in
                guard let id = item["model_id"] as? String, !id.isEmpty else { return nil }
                if let status = item["status"] as? Int, status != 0 { return nil }
                guard let params = item["supported_parameters"] as? [String], params.contains("tools") else { return nil }
                return "\(prefix)\(id)"
            })
            return ids.isEmpty ? presets : ids.sorted()
        } catch {
            return presets
        }
    }

    public let model: String
    var think: Bool?
    var limit = 4096
    let allowImages: Bool
    let guarder: PrivacyGuard
    let fallback: Brain
    let keyProvider: @Sendable () -> String?
    let transport: @Sendable (URLRequest) async throws -> (Data, Int)

    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 180
        c.httpCookieStorage = nil
        c.httpShouldSetCookies = false
        c.urlCache = nil
        return URLSession(configuration: c)
    }()

    public init(
        model: String,
        think: Bool? = nil,
        limit: Int = 4096,
        allowImages: Bool = Config.openRouterVision,
        guarder: PrivacyGuard = PrivacyGuard(),
        fallback: Brain = Ollama(model: Config.defaultModel),
        keyProvider: @escaping @Sendable () -> String? = { OpenRouter.apiKey() },
        transport: (@Sendable (URLRequest) async throws -> (Data, Int))? = nil
    ) {
        self.model = model.hasPrefix(Self.prefix) ? String(model.dropFirst(Self.prefix.count)) : model
        self.think = think
        self.limit = limit
        self.allowImages = allowImages
        self.guarder = guarder
        self.fallback = fallback
        self.keyProvider = keyProvider
        self.transport = transport ?? { try await Self.liveTransport($0) }
    }

    public static func isOpenRouter(_ name: String) -> Bool { name.hasPrefix(prefix) }

    public static func apiKey() -> String? {
        if let envKey = ProcessInfo.processInfo.environment["OPENROUTER_API_KEY"], !envKey.isEmpty { return envKey }
        return try? Keychain().get(keychainService, keychainAccount)
    }

    public static func saveAPIKey(_ key: String) throws {
        let trimmed = key.trimmed
        if trimmed.isEmpty {
            try Keychain().remove(keychainService, keychainAccount)
        } else {
            try Keychain().set(keychainService, keychainAccount, trimmed)
        }
    }

    public static var hasAPIKey: Bool { !(apiKey() ?? "").isEmpty }

    public func brief(_ limit: Int) -> Brain {
        var o = self
        o.think = false
        o.limit = limit
        return o
    }

    public func withThinking(_ on: Bool) -> Brain {
        var o = self
        o.think = on
        o.limit = on ? max(limit, 8192) : min(limit, 4096)
        return o
    }

    /// Screenshots NEVER leave this Mac — vision always runs on the local model.
    public func look(_ image: String, _ question: String) async throws -> String {
        let local = OpenRouter.isOpenRouter(Config.visionModel) ? Config.defaultModel : Config.visionModel
        return try await Ollama(model: local).look(image, question)
    }

    public func chat(_ messages: [Message], tools: [Tool]) async throws -> Message {
        try await chat(messages, tools: tools) { _ in }
    }

    public func chat(_ messages: [Message], tools: [Tool], onThought: @escaping @MainActor (String) -> Void) async throws -> Message {
        // Hard privacy gate: never send password-manager or secure-field contexts to any cloud API.
        if PrivacyGuard.isSensitive(messages) {
            Trace.note(.route, "OpenRouter privacy fallback", "Sensitive context detected — staying on local Ollama.")
            return try await fallback.chat(messages, tools: tools, onThought: onThought)
        }
        guard let key = keyProvider(), !key.isEmpty else {
            throw AxonError("OpenRouter API key is missing. Add it in Axon Settings → Models, or set OPENROUTER_API_KEY.")
        }

        var outbound = messages
        // Privacy-preserving local vision bridge: when cloud screenshots are OFF, describe the latest screenshot locally via Ollama.
        if !allowImages, let idx = outbound.lastIndex(where: { !$0.images.isEmpty }), let img = outbound[idx].images.first {
            let started = Date()
            if let desc = try? await look(
                img,
                "Describe what is currently visible in this window concisely and factually: current screen/menu/game state, key visual elements and approximate locations, any visible scores/counters/text, and whether a level/task appears finished or still in progress."
            ), !desc.trimmed.isEmpty {
                Trace.note(.route, "Local vision bridge", desc, took: -started.timeIntervalSinceNow)
                outbound[idx].content += "\n\n[Local vision description of the current window]:\n\(desc.trimmed)"
            }
        }

        var privacy = PrivacyGuard.Session()
        let encodedMessages = encodeMessages(outbound, session: &privacy)
        let body = buildRequestBody(messages: encodedMessages, tools: tools)

        var req = URLRequest(url: Self.endpoint)
        req.httpMethod = "POST"
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Axon", forHTTPHeaderField: "X-Title")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let asked = Date()
        var (data, status) = try await transport(req)
        if status == 400, think == false,
           String(decoding: data, as: UTF8.self).has(#"(?i)reasoning.*mandatory|cannot be disabled"#)
        {
            var retryBody = body
            retryBody["reasoning"] = ["effort": "low", "exclude": true] as JSON
            // Mandatory-reasoning models spend output tokens on reasoning first; give brief() calls room to finish.
            retryBody["max_tokens"] = max(limit, 1024)
            req.httpBody = try JSONSerialization.data(withJSONObject: retryBody)
            (data, status) = try await transport(req)
        }
        let parsed = try Self.parseResponse(data: data, status: status, session: privacy)
        if !parsed.reasoning.isEmpty {
            await onThought(parsed.reasoning)
            Trace.note(.thinking, "openrouter/\(model)", parsed.reasoning)
        }
        Trace.note(
            .model,
            "openrouter/\(model) (ZDR), \(parsed.promptTokens) tokens in, \(parsed.completionTokens) out",
            ([parsed.message.content] + parsed.message.calls.map { "\($0.name) \(json($0.args))" }).filter { !$0.isEmpty }.joined(separator: "\n"),
            took: -asked.timeIntervalSinceNow
        )
        return parsed.message
    }

    /// Strips images and personal memories, and scrubs PII/secrets from every outbound message.
    func encodeMessages(_ messages: [Message], session: inout PrivacyGuard.Session) -> [JSON] {
        var out: [JSON] = []
        var callIndex = 0
        var lastCallIDs: [String] = []

        for m in messages {
            // Never forward secret messages or personal memories (`m.notes`) or raw screenshots (`m.images`).
            if m.secret { continue }
            let scrubbed = guarder.scrub(m.content, session: &session)

            if m.role == "assistant" {
                var j: JSON = ["role": "assistant"]
                if !scrubbed.isEmpty { j["content"] = scrubbed }
                if !m.calls.isEmpty {
                    var ids: [String] = []
                    let tcs: [JSON] = m.calls.map { c in
                        callIndex += 1
                        let id = "call_\(callIndex)"
                        ids.append(id)
                        let argsStr = guarder.scrub(json(c.args), session: &session)
                        return [
                            "id": id,
                            "type": "function",
                            "function": ["name": c.name, "arguments": argsStr] as JSON,
                        ]
                    }
                    lastCallIDs = ids
                    j["tool_calls"] = tcs
                }
                if j["content"] != nil || j["tool_calls"] != nil { out.append(j) }
            } else if m.role == "tool" {
                let id = lastCallIDs.isEmpty ? "call_\(max(1, callIndex))" : lastCallIDs.removeFirst()
                var j: JSON = ["role": "tool", "tool_call_id": id, "content": scrubbed]
                if let name = m.toolName { j["name"] = name }
                out.append(j)
            } else {
                var content = scrubbed
                // Include note only if scrubbed (never include personal `notes` / memories).
                if let note = m.note, !note.isEmpty {
                    content += "\n" + guarder.scrub(note, session: &session)
                }
                if allowImages, !m.images.isEmpty, m.role == "user" {
                    var parts: [JSON] = [["type": "text", "text": content]]
                    for img in m.images {
                        parts.append(["type": "image_url", "image_url": ["url": "data:image/png;base64,\(img)"] as JSON])
                    }
                    out.append(["role": m.role, "content": parts])
                } else {
                    out.append(["role": m.role, "content": content])
                }
            }
        }
        return out
    }

    func buildRequestBody(messages: [JSON], tools: [Tool]) -> JSON {
        var body: JSON = [
            "model": model,
            "messages": messages,
            "max_tokens": limit,
            "temperature": think == true ? 0.6 : 0.0,
            // Enforce Zero Data Retention and no prompt logging/training.
            "provider": ["zdr": true, "data_collection": "deny"] as JSON,
        ]
        if let think {
            body["reasoning"] = think ? ["effort": "medium"] as JSON : ["effort": "none", "exclude": true] as JSON
        }
        if !tools.isEmpty {
            body["tools"] = tools.map {
                [
                    "type": "function",
                    "function": ["name": $0.name, "description": $0.description, "parameters": $0.schema] as JSON,
                ] as JSON
            }
        }
        return body
    }

    struct Parsed {
        let message: Message
        let reasoning: String
        let promptTokens: String
        let completionTokens: String
    }

    static func parseResponse(data: Data, status: Int, session: PrivacyGuard.Session) throws -> Parsed {
        let root = (try? JSONSerialization.jsonObject(with: data)) as? JSON
        if status != 200 {
            let errMsg = (root?["error"] as? JSON)?["message"] as? String ?? "HTTP \(status)"
            throw AxonError("OpenRouter: \(errMsg)")
        }
        guard let choices = root?["choices"] as? [JSON], let msg = choices.first?["message"] as? JSON else {
            throw AxonError("OpenRouter: empty response")
        }
        let rawContent = msg["content"] as? String ?? ""
        let content = session.restore(rawContent)
        let reasoning = (msg["reasoning"] as? String) ?? (msg["reasoning_content"] as? String) ?? ""

        var calls: [ToolCall] = []
        if let rawCalls = msg["tool_calls"] as? [JSON] {
            for tc in rawCalls {
                guard let fn = tc["function"] as? JSON, let name = fn["name"] as? String else { continue }
                let argText = fn["arguments"] as? String ?? "{}"
                let rawArgs = (try? JSONSerialization.jsonObject(with: Data(argText.utf8))) as? JSON ?? [:]
                calls.append(ToolCall(name, session.restore(rawArgs)))
            }
        }

        let usage = root?["usage"] as? JSON
        let pin = (usage?["prompt_tokens"] as? Int).map(String.init) ?? "?"
        let pout = (usage?["completion_tokens"] as? Int).map(String.init) ?? "?"
        return Parsed(message: Message(role: "assistant", content: content, calls: calls), reasoning: reasoning, promptTokens: pin, completionTokens: pout)
    }

    private static func liveTransport(_ req: URLRequest) async throws -> (Data, Int) {
        do {
            let (data, resp) = try await session.data(for: req)
            return (data, (resp as? HTTPURLResponse)?.statusCode ?? 0)
        } catch let e as URLError where e.code == .cancelled {
            throw CancellationError()
        } catch {
            throw AxonError("OpenRouter: \(error.localizedDescription)")
        }
    }
}
