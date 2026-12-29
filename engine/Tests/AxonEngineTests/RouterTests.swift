import Foundation
import Testing

@testable import AxonEngine

private struct StubRouter: TaskRouter {
    let decision: RouteDecision?
    func route(_: String, app _: String?, window _: String?) async -> RouteDecision? { decision }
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
        guard let simple = await router.route("Go to my subscriptions", app: "Brave Browser", window: "YouTube - Brave") else { return }
        #expect(!simple.needsProgram && !simple.think, "simple navigation should be fast: \(simple)")

        if let pick = await router.route("Ok, let's go with the first one", app: "Brave Browser", window: "YouTube - Brave") {
            #expect(!pick.needsProgram, "choosing a link/item should not require a program: \(pick)")
        }

        if let vagueGame = await router.route("Please solve this for me", app: "Brave Browser", window: "Human Benchmark - Chimp Test - Brave") {
            #expect(vagueGame.needsProgram, "vague solve on Chimp Test window should need a program: \(vagueGame)")
        }

        if let complex = await router.route("Compare the pricing of these three plans and write a recommendation email", app: "Brave Browser", window: "Pricing") {
            #expect(!complex.needsProgram && complex.think, "comparison/writing should enable think: \(complex)")
        }
    }
}
