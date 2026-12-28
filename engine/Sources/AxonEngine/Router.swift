import Foundation
import FoundationModels

/// Per-request routing decision made before running the main model.
public struct RouteDecision: Equatable, Sendable {
    /// Whether the task needs a fast JS program (games, rapid clicking, drawing, dragging, batch-editing many items, or waiting for a timed event).
    public let needsProgram: Bool
    /// Whether the step-by-step model should enable extended thinking for this request.
    public let think: Bool
    /// Whether the program-writing model should enable extended thinking if it writes a program.
    public let codeThink: Bool
    /// Short explanation recorded in the trace.
    public let reason: String

    public init(needsProgram: Bool, think: Bool, codeThink: Bool, reason: String = "") {
        self.needsProgram = needsProgram; self.think = think; self.codeThink = codeThink; self.reason = reason
    }
}

/// Classifies a user request before the main model runs. Returning nil falls back to default settings and `needsProgram`.
public protocol TaskRouter: Sendable {
    func route(_ task: String, app: String?, window: String?) async -> RouteDecision?
}

/// Fast on-device routing layer powered by Apple Intelligence (`SystemLanguageModel`).
/// Runs on the Neural Engine without touching Ollama; returns nil when Apple Intelligence is unavailable.
public struct AppleRouter: TaskRouter {
    public init() {}

    public func route(_ task: String, app: String?, window: String? = nil) async -> RouteDecision? {
        if #available(macOS 27, *) {
            return await Self.classify(task, app: app, window: window)
        }
        return nil
    }

    @available(macOS 27, *)
    private static func classify(_ task: String, app: String?, window: String?) async -> RouteDecision? {
        let model = SystemLanguageModel.default
        guard case .available = model.availability else { return nil }
        let asked = Date()
        do {
            let schema = try Self.schema()
            var prompt = "Request: \"\(task)\""
            if let app, !app.isEmpty { prompt += "\nApp: \(app)" }
            if let window, !window.isEmpty { prompt += "\nWindow: \(window)" }
            let r = try await LanguageModelSession(model: model, instructions: Self.instructions)
                .respond(to: prompt, schema: schema, options: GenerationOptions(samplingMode: .greedy, maximumResponseTokens: 70))
            guard let j = Self.json(r.content) else { return nil }
            let needsProgram = j["needs_program"] as? Bool ?? false
            let think = j["think"] as? Bool ?? false
            let codeThink = j["code_think"] as? Bool ?? false
            let reason = (j["reason"] as? String ?? "").trimmed
            let d = RouteDecision(needsProgram: needsProgram, think: think, codeThink: codeThink, reason: reason)
            Trace.note(
                .route, "Apple router",
                "program: \(d.needsProgram ? "yes" : "no"), think: \(d.think ? "on" : "off"), codeThink: \(d.codeThink ? "on" : "off")\(d.reason.isEmpty ? "" : " — \(d.reason)")",
                took: -asked.timeIntervalSinceNow)
            return d
        } catch {
            return nil
        }
    }

    @available(macOS 27, *)
    private static func schema() throws -> GenerationSchema {
        let bool = DynamicGenerationSchema(type: Bool.self)
        let text = DynamicGenerationSchema(type: String.self)
        let root = DynamicGenerationSchema(
            name: "route",
            properties: [
                .init(
                    name: "needs_program",
                    description: "True if the request OR the current Window is a game, benchmark, aim/reaction/memory/typing test, drawing/dragging, repeating an action on many list/table items, or waiting for an event. False for simple navigation (open, close, go to, switch), searching, reading, or a few clicks.",
                    schema: bool),
                .init(
                    name: "think",
                    description: "True for solving problems, puzzles, debugging, comparing options, writing/editing, or multi-step planning. False ONLY for simple one-shot commands (open, close, go to, click, search, mute, play/pause).",
                    schema: bool),
                .init(
                    name: "code_think",
                    description: "True if writing a program needs careful logic (memory/sequence games, puzzles, multi-stage UI). False for simple target-clicking or list filtering.",
                    schema: bool),
                .init(name: "reason", description: "3-6 word summary.", schema: text),
            ])
        return try GenerationSchema(root: root, dependencies: [])
    }

    private static let instructions = """
        Route a macOS agent request using the Request, App, and Window title.
        - If the Request is vague ("solve this", "complete this", "do this"), look at the Window title to see what is on screen!
        - needs_program=true for any interactive game or benchmark test (Aim Trainer, Chimp Test, Reaction Time, Typing Test, Memory Test), drawing/dragging, batch actions on many items, or waiting for an event.
        - needs_program=false for navigation ("go to subscriptions", "open X", "close tab"), searching, reading, or comparing.
        - think=true for solving, analyzing, debugging, comparing, writing, or multi-step tasks; think=false only for trivial direct commands.
        - code_think=true for puzzle/memory/stateful games; code_think=false for fast simple loops.
        """

    @available(macOS 27, *)
    private static func json(_ content: GeneratedContent) -> JSON? {
        guard case .structure(let props, _) = content.kind else { return nil }
        var out: JSON = [:]
        for (k, v) in props {
            switch v.kind {
            case .bool(let b): out[k] = b
            case .string(let s): out[k] = s
            default: break
            }
        }
        return out
    }
}
