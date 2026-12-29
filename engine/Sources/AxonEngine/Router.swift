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
                    description: "True ONLY if the request or Window is explicitly a game, puzzle, benchmark (aim/reaction/chimp/memory/typing test), canvas drawing/dragging, repeating an action on 10+ items, or watching for a timed visual event. False by default for everything else: clicking a link/video/button, choosing an option ('the first one', 'that one'), navigation, searching, reading, or normal multi-step UI tasks.",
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
        - Default needs_program=false. Set needs_program=true ONLY for interactive games, puzzles, or benchmark tests (Aim Trainer, Chimp Test, Reaction Time, Typing Test, Memory Test, Jigsaw, Doom), canvas drawing/dragging, batch actions on 10+ items, or waiting for a visual event.
        - Short conversational choices ("ok, the first one", "open that", "click it", "yes", "next") and normal browsing/YouTube/docs/chat windows are ALWAYS needs_program=false.
        - If the Request is vague ("solve this", "complete this"), check the Window title: set needs_program=true only if the Window is a game, puzzle, or benchmark test.
        - think=true for solving, analyzing, debugging, comparing, writing, or multi-step tasks; think=false for trivial direct commands or choosing a link/item.
        - code_think=true only when needs_program=true and the task needs careful logic (puzzles, memory/stateful games); otherwise code_think=false.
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
