import AxonDaemonCore
import Foundation
import Testing

@testable import AxonEngine

@MainActor
struct VisitorTests {
    final class Rig { let target = FakeTarget(), vm = FakeSandbox(); var opened: [Mode] = [], asked: [String] = [], yes = true; let brain = Script([]); var engine: Engine! }
    func rig(_ home: Mode = .hostCurrent) -> Rig {
        let r = Rig()
        r.engine = Engine(mode: home, sandbox: r.vm, linux: r.vm, brain: r.brain) { [unowned r] m, _ in
            r.opened.append(m); return r.target
        }
        r.engine.ask = { [unowned r] in
            r.asked.append($0); return r.yes
        }
        return r
    }
    func call(_ r: Rig, _ tool: String, _ args: JSON = [:], as id: String = "a", start: Mode = .vmMacOS) async -> ToolOutput {
        await r.engine.visitors.call(session: id, client: "claude-code", start: start, tool: tool, args: args)
    }
    func until(_ ok: () -> Bool) async throws { for _ in 0..<200 where !ok() { try await Task.sleep(for: .milliseconds(5)) }; #expect(ok()) }

    @Test func startsInTheSandboxWithoutAskingAndWithoutAModel() async throws {
        let r = rig()
        _ = await call(r, "get_ui_tree")
        let out = await call(r, "click", ["id": 1])
        #expect(!out.isError && out.text.contains("The screen now:\n[1] Button"))
        #expect(r.opened == [.vmMacOS] && r.asked.isEmpty && r.brain.seen.isEmpty)
    }
    @Test func onlyThePersonLetsItOutOfTheSandbox() async throws {
        let r = rig()
        r.yes = false
        #expect(await call(r, "set_target", ["mode": "host_current"]).isError)
        #expect(await call(r, "get_ui_tree", as: "a").isError == false)
        #expect(r.opened == [.vmMacOS])
        #expect(r.asked == ["Use this Mac's screen, mouse and keyboard (asked by claude-code)"])
        // Starting there is no way around the question.
        await r.engine.visitors.end("a")
        #expect(await call(r, "get_ui_tree", as: "b", start: .hostCurrent).isError)
        #expect(r.opened == [.vmMacOS] && r.asked.count == 2)
    }
    @Test func riskyStepsOnThisMacAskEachTimeAndTheShellStaysInTheSandbox() async throws {
        let r = rig()
        _ = await call(r, "set_target", ["mode": "host_current"])
        _ = await call(r, "get_ui_tree")
        r.yes = false
        #expect(await call(r, "click", ["id": 1]).text.contains("declined"))
        #expect(r.asked.last == "Click Button \"Send\" in Notes (asked by claude-code)")
        #expect(await call(r, "run_shell", ["cmd": "ls"]).text.contains("only in a sandbox"))
        #expect(!r.target.calls.contains { $0.hasPrefix("click") || $0.hasPrefix("run_shell") })
        // Going back to the sandbox ends the permission.
        _ = await call(r, "set_target", ["mode": "vm_macos"])
        #expect(await call(r, "set_target", ["mode": "host_virtual"]).isError)
    }
    @Test func aPictureComesOnlyOnRequest() async throws {
        let r = rig()
        r.target.empty = true
        let tree = await call(r, "get_ui_tree")
        #expect(tree.images.isEmpty && tree.text.contains("Use screenshot"))
        #expect(await call(r, "screenshot").images == ["x"])
    }
    @Test func hiddenAndUnknownToolsAreRefused() async throws {
        let r = rig()
        for t in ["type_focused", "move_window", "frontmost_app", "nope"] { #expect(await call(r, t).isError) }
        #expect(r.opened.isEmpty)
    }
    @Test func oneAgentAtATime() async throws {
        let r = rig()
        _ = await call(r, "get_ui_tree")
        #expect(await call(r, "get_ui_tree", as: "b").text.contains("claude-code is using Axon"))
        r.engine.visitors.turn = 0
        #expect(await call(r, "get_ui_tree", as: "b").isError == false)
    }
    @Test func thePersonsRequestTakesAxonBack() async throws {
        let r = rig()
        async let long = call(r, "run_shell", ["cmd": "hang"])
        try await until { r.target.calls.count == 1 }
        #expect(try await r.engine.run("go") == "done")
        #expect(await long.text.contains("took Axon back"))
        #expect(r.engine.mode == .hostCurrent) // the person's own target, not the agent's
        #expect(await call(r, "get_ui_tree").isError == false)
        #expect(r.engine.mode == .vmMacOS)
        await r.engine.visitors.end("a")
        #expect(r.engine.mode == .hostCurrent)
    }
    @Test func waitsForThePersonsRunningTask() async throws {
        let r = rig()
        r.brain.steps = [.call("run_shell", ["cmd": "hang"])]
        let task = Task { try await r.engine.run("go") }
        try await until { r.target.calls.count == 1 }
        #expect(await call(r, "get_ui_tree").text.contains("the user's own request"))
        r.engine.cancel()
        _ = try await task.value
    }
    @Test func afterAStopThePersonDecidesWhetherItGoesOn() async throws {
        let r = rig()
        async let long = call(r, "run_shell", ["cmd": "hang"])
        try await until { r.target.calls.count == 1 }
        await r.engine.panic()
        #expect(await long.text.contains("stopped Axon"))
        r.yes = false
        #expect(await call(r, "get_ui_tree").isError)
        #expect(await call(r, "get_ui_tree").isError)
        #expect(r.asked.count == 1) // a no is not asked again
        r.yes = true
        #expect(await call(r, "get_ui_tree", as: "b").text.contains("is using Axon"))
        r.engine.visitors.turn = 0
        #expect(await call(r, "get_ui_tree", as: "b").isError == false)
        #expect(r.asked.count == 2)
    }
    @Test func aQuietSessionStartsOverInTheSandbox() async throws {
        let r = rig()
        _ = await call(r, "set_target", ["mode": "host_current"])
        r.engine.visitors.session = 0
        #expect(await call(r, "get_ui_tree").text.contains("starts over on vm_macos"))
    }
    @Test func aQuestionNobodyAnswersEnds() async throws {
        let r = rig()
        r.engine.ask = nil; r.engine.visitors.patience = 0.05
        #expect(await call(r, "set_target", ["mode": "host_current"]).text.contains("did not answer"))
        #expect(r.engine.snapshot.question == nil)
    }

    /// The whole way of a call: JSON lines in, the control socket, and back.
    @Test func theBridgeOpensAxonPassesCallsAndHangsUp() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("axon-\(UInt32.random(in: 0...(.max)))"), path = dir.appendingPathComponent("c.sock").path
        defer { try? FileManager.default.removeItem(at: dir) }
        let r = rig()
        nonisolated(unsafe) var control: ControlServer?
        let engine = r.engine!
        let bridge = AxonMCP(start: .vmLinux, path: path) {
            let up = DispatchSemaphore(value: 0)
            Task {
                control = try await ControlServer(engine, path: path); up.signal()
            }
            up.wait()
        }
        func ask(_ tool: String, _ args: JSON, _ cancel: Cancellation = Cancellation()) async throws -> ToolResult? {
            try await withCheckedThrowingContinuation { k in DispatchQueue.global().async { k.resume(with: Result { try bridge.call(tool, args, cancel: cancel) }) } }
        }
        #expect(try await ask("get_ui_tree", [:])?.isError == false)
        #expect(r.opened == [.vmLinux] && control != nil)
        #expect(try await ask("screenshot", [:])?.content.first?["data"] as? String == "x")
        let cancel = Cancellation()
        async let long = ask("run_shell", ["cmd": "hang"], cancel)
        try await until { r.target.calls.last?.contains("hang") == true }
        cancel.cancel()
        #expect(try await long?.isError == true)
        try await until { !engine.busy }
        // A client with a shell reaches the socket too, but not the person's answer.
        await #expect(throws: AxonError.self) { try await ControlServer.request("POST", "/answer", ["id": "x", "yes": true], path: path) }
        await Task.detached { bridge.end() }.value
        #expect(engine.mode == .hostCurrent)
        control?.stop()
    }
    @Test func theToolListIsSmallAndNamesEveryTarget() {
        let all = AxonMCP(start: .vmMacOS).definitions
        #expect(Set(all.compactMap { $0["name"] as? String }) == AxonMCP.names && all.count == AxonMCP.names.count)
        #expect(JSONSerialization.isValidJSONObject(all))
    }
}
