import Foundation
import Testing

@testable import AxonEngine

private struct StubRouter: TaskRouter {
    let decision: RouteDecision?
    func route(_: String, app _: String?) async -> RouteDecision? { decision }
}

private final class ThinkRecordingBrain: Brain, @unchecked Sendable {
    var seenThinking: [Bool?] = []
    private let think: Bool?
    private let parent: ThinkRecordingBrain?

    init(think: Bool? = nil, parent: ThinkRecordingBrain? = nil) {
        self.think = think; self.parent = parent
    }
    func chat(_: [Message], tools _: [Tool]) async throws -> Message {
        (parent ?? self).seenThinking.append(think)
        return Message(role: "assistant", content: "Done.")
    }
    func look(_: String, _: String) async throws -> String { "" }
    func withThinking(_ on: Bool) -> Brain { ThinkRecordingBrain(think: on, parent: parent ?? self) }
}

private final class DummyTools: ToolClient {
    func listTools() async throws -> [Tool] { [Tool(name: "click", description: "click", schema: [:])] }
    func call(_ name: String, _: JSON) async throws -> ToolOutput {
        if name == "frontmost_app" { return ToolOutput("", structured: ["name": "Brave Browser", "bundle_id": "com.brave.Browser"]) }
        return ToolOutput("")
    }
    func close() async {}
}

@Suite struct RouterTests {
    @MainActor @Test func routerOverridesThinkingPerRequest() async throws {
        let brain = ThinkRecordingBrain()
        let router = StubRouter(decision: RouteDecision(needsProgram: false, think: true, codeThink: false, reason: "complex"))
        let engine = Engine(brain: brain, coder: brain, router: router, open: { _, _ in DummyTools() })
        _ = try await engine.run("compare these three options carefully")
        #expect(brain.seenThinking == [true])
    }

    @Test func appleRouterClassifiesSimpleAndGameRequests() async {
        guard #available(macOS 27, *) else { return }
        let router = AppleRouter()
        // If Apple Intelligence is not enabled on the machine running tests, route() returns nil gracefully.
        guard let simple = await router.route("Go to my subscriptions", app: "Brave Browser") else { return }
        #expect(!simple.needsProgram, "simple navigation should not need a program: \(simple)")

        if let game = await router.route("Complete this aim trainer", app: "Brave Browser") {
            #expect(game.needsProgram, "aim trainer should need a program: \(game)")
        }
    }
}
