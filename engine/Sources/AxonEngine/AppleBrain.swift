import CoreGraphics
import Foundation
import FoundationModels
import ImageIO

/// The model built into macOS. It needs no download, but Apple Intelligence must be on.
@available(macOS 27, *)
struct AppleBrain: Brain {
    /// Kept free for the answer.
    private static let reserve = 900
    /// Tools run in the agent, after its safety questions. The session only reports which call the model wants.
    private struct Handoff: Error {}
    private struct Relay: FoundationModels.Tool {
        let name: String, description: String, parameters: GenerationSchema
        func call(arguments: GeneratedContent) async throws -> String { throw Handoff() }
    }

    private func model() throws -> SystemLanguageModel {
        let m = SystemLanguageModel.default
        switch m.availability {
        case .available: return m
        case .unavailable(.appleIntelligenceNotEnabled): throw AxonError("Apple's model needs Apple Intelligence. Switch it on in System Settings, Apple Intelligence & Siri.")
        case .unavailable(.modelNotReady): throw AxonError("Apple's model is still downloading. Try again later.")
        case .unavailable(.deviceNotEligible): throw AxonError("This Mac cannot run Apple's model. Set AXON_MODEL to an Ollama model instead.")
        case .unavailable: throw AxonError("Apple's model is not available. Set AXON_MODEL to an Ollama model instead.")
        }
    }

    func chat(_ messages: [Message], tools: [Tool]) async throws -> Message {
        let model = try model(), relays = try tools.map { Relay(name: $0.name, description: $0.description, parameters: try Self.schema($0)) }
        let fitted = try await Self.fit(messages, limit: model.contextSize - Self.reserve) { try await model.tokenCount(for: try Self.entries($0, relays)) }
        // The newest request is the prompt. After a tool result there is none, and the model just goes on.
        let asks = fitted.last?.role == "user"
        let session = LanguageModelSession(model: model, tools: relays, transcript: Transcript(entries: try Self.entries(asks ? fitted.dropLast() : fitted, relays)))
        session.transcriptErrorHandlingPolicy = .preserveTranscript
        let before = session.transcript.count
        do {
            let r = try await session.respond(to: asks ? fitted.last!.content : "", options: GenerationOptions(samplingMode: .greedy, maximumResponseTokens: Self.reserve))
            return Message(role: "assistant", content: r.content)
        } catch let e as LanguageModelSession.ToolCallError where e.underlyingError is Handoff {
            var calls: [ToolCall] = []
            for case .toolCalls(let c) in session.transcript.dropFirst(before) { calls += c.map { ToolCall($0.toolName, Self.arguments($0.arguments)) } }
            return Message(role: "assistant", content: "", calls: calls)
        } catch { throw Self.explain(error) }
    }

    func look(_ image: String, _ question: String) async throws -> String {
        guard let d = Data(base64Encoded: image), let s = CGImageSourceCreateWithData(d as CFData, nil), let i = CGImageSourceCreateImageAtIndex(s, 0, nil) else {
            throw AxonError("The screenshot could not be read.")
        }
        do {
            return try await LanguageModelSession(model: try model()).respond(options: GenerationOptions(samplingMode: .greedy, maximumResponseTokens: Self.reserve)) {
                question
                Attachment(i)
            }.content
        } catch { throw Self.explain(error) }
    }

    private static func explain(_ e: Error) -> Error {
        switch e as? LanguageModelError {
        case .guardrailViolation, .refusal: AxonError("Apple's model declined this request. Its safety filter cannot be switched off.")
        case .unsupportedLanguageOrLocale: AxonError("Apple's model does not support this language.")
        case .contextSizeExceeded: AxonError("This is too much text for Apple's model.")
        default: e
        }
    }

    private static func arguments(_ c: GeneratedContent) -> JSON { (try? JSONSerialization.jsonObject(with: Data(c.jsonString.utf8))) as? JSON ?? [:] }

    private static func entries(_ messages: some Sequence<Message>, _ tools: [Relay]) throws -> [Transcript.Entry] {
        func text(_ s: String) -> [Transcript.Segment] { [.text(.init(content: s))] }
        var out: [Transcript.Entry] = [], open: [String] = [], n = 0
        for m in messages {
            switch m.role {
            case "system": out.append(.instructions(.init(segments: text(m.content), toolDefinitions: tools.map { .init(tool: $0) })))
            case "user": out.append(.prompt(.init(segments: text(m.content))))
            case "tool":
                // A result belongs to the oldest call that has none yet.
                out.append(.toolOutput(.init(id: open.isEmpty ? "none" : open.removeFirst(), toolName: m.toolName ?? "", segments: text(m.content))))
            default:
                if m.calls.isEmpty { out.append(.response(.init(assetIDs: [], segments: text(m.content)))); continue }
                open = []
                out.append(
                    .toolCalls(
                        .init(
                            try m.calls.map {
                                n += 1
                                open.append("call\(n)")
                                return Transcript.ToolCall(id: "call\(n)", toolName: $0.name, arguments: try GeneratedContent(json: json($0.args)))
                            })))
            }
        }
        return out
    }

    private static func schema(_ t: Tool) throws -> GenerationSchema {
        let required = t.schema["required"] as? [String] ?? []
        // Sorted, so that the same tools always give the same prompt and the model can reuse its work.
        let props = (t.schema["properties"] as? JSON ?? [:]).sorted { $0.key < $1.key }.map { name, v in
            let p = v as? JSON ?? [:]
            return DynamicGenerationSchema.Property(name: name, description: p["description"] as? String, schema: type(p, "\(t.name)_\(name)"), isOptional: !required.contains(name))
        }
        return try GenerationSchema(root: DynamicGenerationSchema(name: t.name, properties: props), dependencies: [])
    }
    private static func type(_ p: JSON, _ name: String) -> DynamicGenerationSchema {
        if let choices = p["enum"] as? [String] { return DynamicGenerationSchema(name: name, anyOf: choices) }
        switch p["type"] as? String {
        case "integer": return DynamicGenerationSchema(type: Int.self)
        case "number": return DynamicGenerationSchema(type: Double.self)
        case "boolean": return DynamicGenerationSchema(type: Bool.self)
        case "array": return DynamicGenerationSchema(arrayOf: type(p["items"] as? JSON ?? [:], "\(name)_item"))
        default: return DynamicGenerationSchema(type: String.self)
        }
    }
}

/// Shortens a conversation until `count` is within the limit: first the oldest steps go, then the end of the longest message.
/// The system prompt and the newest request always stay.
extension Brain {
    static func fit(_ messages: [Message], limit: Int, count: ([Message]) async throws -> Int) async throws -> [Message] {
        var m = messages
        while case let size = try await count(m), size > limit {
            let ask = m.lastIndex { $0.role == "user" } ?? 0
            // The oldest removable step: an earlier exchange, or a call with its results that is not the newest one.
            let newest = m.lastIndex { !$0.calls.isEmpty } ?? m.count
            if ask > 1 {
                m.removeSubrange(1..<ask)
            } else if ask + 1 < newest {
                let next = m[(ask + 2)...].firstIndex { $0.role != "tool" } ?? newest
                m.removeSubrange((ask + 1)..<min(next, newest))
            } else {
                guard let i = m.indices.dropFirst().max(by: { m[$0].content.count < m[$1].content.count }), m[i].content.count > 400 else { throw AxonError("This is too much text for the model.") }
                m[i].content = String(m[i].content.prefix(m[i].content.count * min(limit * 9 / 10, size * 3 / 4) / size)) + "\n(cut, too long)"
            }
        }
        return m
    }
}
