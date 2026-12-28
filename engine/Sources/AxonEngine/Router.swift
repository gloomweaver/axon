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
    func route(_ task: String, app: String?) async -> RouteDecision?
}

/// Fast on-device routing layer powered by Apple Intelligence (`SystemLanguageModel`).
/// Runs on the Neural Engine in ~0.1–0.3 s without touching Ollama; returns nil when Apple Intelligence is unavailable.
public struct AppleRouter: TaskRouter {
    public init() {}

    public func route(_ task: String, app: String?) async -> RouteDecision? {
        if #available(macOS 27, *) {
            return await Self.classify(task, app: app)
        }
        return nil
    }

    @available(macOS 27, *)
    private static func classify(_ task: String, app: String?) async -> RouteDecision? {
        let model = SystemLanguageModel.default
        guard case .available = model.availability else { return nil }
        let asked = Date()
        do {
            let schema = try Self.schema()
            var prompt = "User request: \"\(task)\""
            if let app, !app.isEmpty { prompt += "\nFrontmost app: \(app)" }
            let r = try await LanguageModelSession(model: model, instructions: Self.instructions)
                .respond(to: prompt, schema: schema, options: GenerationOptions(samplingMode: .greedy, maximumResponseTokens: 120))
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
                    description: "True ONLY for games, aim/reaction/memory tests, drawing, dragging, repeating an action for each of many items in a list/table/album, or waiting for an event then acting. False for opening/navigating to a page, tab, section or app, closing tabs, searching, reading, summarizing, or a few simple clicks/edits.",
                    schema: bool),
                .init(
                    name: "think",
                    description: "True ONLY when step-by-step execution needs multi-step planning, comparison, debugging, or nuanced writing. False for simple direct actions (open, close, click, search, go to, toggle, play/pause, read).",
                    schema: bool),
                .init(
                    name: "code_think",
                    description: "True ONLY when writing a program requires complex logic, puzzles, or state machines. False for straightforward target-clicking, waiting, or list-filtering programs.",
                    schema: bool),
                .init(name: "reason", description: "One very short phrase explaining the choice.", schema: text),
            ])
        return try GenerationSchema(root: root, dependencies: [])
    }

    private static let instructions = """
        You are a fast routing classifier for a macOS computer-use agent.
        Given the user's request and frontmost app, decide:
        1. needs_program: true for interactive games/tests (aim trainer, chimp test, reaction time), drawing/dragging, batch actions on many items, or waiting for a timed event. False for simple navigation ("go to my subscriptions", "open X", "close tab"), searching, or single/few-step tasks.
        2. think: false for simple/direct tasks (keeps the agent fast); true only for complex reasoning, comparison, debugging, or careful multi-step work.
        3. code_think: false for standard visual/click/batch programs; true only for hard puzzles or tricky algorithms.
        Be conservative: default to false unless clearly needed.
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
