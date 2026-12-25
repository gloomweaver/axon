import Foundation
import Testing

@testable import AxonEngine

enum Step {
    case call(String, JSON)
    case say(String)
}
final class Script: Brain {
    var steps: [Step], seen: [[Message]] = []
    init(_ s: [Step]) { steps = s }
    func chat(_ m: [Message], tools: [Tool]) async throws -> Message {
        seen.append(m)
        switch steps.isEmpty ? .say("done") : steps.removeFirst() {
        case .say(let t): return Message(role: "assistant", content: t)
        case .call(let n, let a): return Message(role: "assistant", content: "", calls: [ToolCall(n, a)])
        }
    }
    func look(_: String, _: String) async throws -> String { "a blue canvas" }
}
final class FakeTarget: ToolClient {
    var calls: [String] = [], closed = false, empty = false
    /// The screen after each number of actions. The last one stays.
    var screens = ["#1 Button \"Send\""], done = 0, window = 1
    let app: JSON = ["name": "Notes", "bundle_id": "com.apple.Notes"]
    func listTools() async throws -> [Tool] {
        ["get_ui_tree", "click", "type", "hotkey", "run_shell", "screenshot", "frontmost_app", "type_focused"].map {
            Tool(name: $0, description: "", schema: $0 == "run_shell" ? ["required": ["cmd"]] : [:])
        }
    }
    func call(_ name: String, _ args: JSON) async throws -> ToolOutput {
        if name != "frontmost_app" { calls.append("\(name) \(json(args))") }
        switch name {
        case "get_ui_tree":
            return ToolOutput(
                screens[min(done, screens.count - 1)],
                structured: ["window": window, "app": app, "elements": [["id": 1, "role": "Button", "label": "Send"], ["id": 2, "role": "Button", "label": "Bold"]] as [JSON], "empty": empty])
        case "frontmost_app": return ToolOutput("", structured: app)
        case "screenshot": return ToolOutput("shot", images: ["x"])
        case "run_shell" where args["cmd"] as? String == "hang": try await Task.sleep(for: .seconds(60)); return ToolOutput("late")
        default: done += 1; return ToolOutput("ok")
        }
    }
    func close() async { closed = true }
}
final class FakeSandbox: SandboxControl {
    var log: [String] = [], inUse = false
    func connect() async throws -> ToolClient { throw AxonError("unused") }
    func reset() async throws { log.append("reset") }
    func suspend() async throws { log.append("suspend") }
    func peekURL() -> String? { nil }
    func sharedFiles() async throws -> String { "" }
}

@MainActor
struct EngineTests {
    final class Rig { let target = FakeTarget(), vm = FakeSandbox(); var opened: [Mode] = []; let brain: Script; var engine: Engine!; init(_ b: Script) { brain = b } }
    func rig(_ steps: [Step], _ mode: Mode = .hostCurrent) -> Rig {
        let r = Rig(Script(steps))
        r.engine = Engine(mode: mode, sandbox: r.vm, linux: r.vm, brain: r.brain) { [unowned r] m, _ in
            r.opened.append(m); return r.target
        }
        return r
    }
    func neverAsk(_: String) async throws -> Bool { Issue.record("asked"); return false }
    func until(_ ok: () -> Bool) async throws { for _ in 0..<200 where !ok() { try await Task.sleep(for: .milliseconds(5)) }; #expect(ok()) }

    @Test func aDeclinedActionNeverReachesTheTarget() async throws {
        let r = rig([.call("get_ui_tree", [:]), .call("click", ["id": 1]), .call("click", ["id": 2])])
        var asked: [String] = []
        r.engine.ask = {
            asked.append($0); return false
        }
        #expect(try await r.engine.run("go") == "done")
        #expect(asked == ["Click Button \"Send\" in Notes"])
        #expect(r.target.calls.filter { $0 != "get_ui_tree {\"app_name\":\"Notes\"}" } == ["get_ui_tree {}", "click {\"id\":2}"])
    }
    @Test func anIncompleteCallGoesBackToTheModelInsteadOfAsking() async throws {
        let r = rig([.call("run_shell", ["command": "ls"])])
        r.engine.ask = neverAsk
        try await r.engine.run("go")
        #expect(r.target.calls.isEmpty)
        #expect(r.brain.seen[1].last!.content.contains("run_shell needs: cmd"))
    }
    @Test func aSilentModelIsAskedAgainButNotForever() async throws {
        let r = rig([.say(""), .call("run_shell", ["cmd": "ls"]), .say("finished")], .vmMacOS)
        #expect(try await r.engine.run("go") == "finished")
        #expect(r.brain.seen[1].last!.content.contains("You did not answer"))
        let quiet = rig([.say(""), .say(""), .say(""), .say("late")])
        #expect(try await quiet.engine.run("go") == "I stopped without a result.")
    }
    @Test func aVMActsWithoutAsking() async throws {
        let r = rig([.call("run_shell", ["cmd": "ls"])], .vmMacOS)
        r.engine.ask = neverAsk
        try await r.engine.run("go")
        #expect(r.target.calls == ["run_shell {\"cmd\":\"ls\"}"])
    }
    @Test func anIdleVMIsSuspendedEvenAfterASwitchToAnotherTarget() async throws {
        let r = rig([.call("run_shell", ["cmd": "ls"])], .vmLinux)
        r.engine.idleSuspend = 0.1
        r.vm.inUse = true
        try await r.engine.run("go")
        try await Task.sleep(for: .milliseconds(300))
        #expect(r.vm.log.isEmpty) // its windows are open
        await r.engine.setTarget(.hostCurrent)
        r.vm.inUse = false
        try await until { r.vm.log == ["suspend"] }
    }
    @Test func contentInAVMCannotMoveTheAgentToTheHostUnasked() async throws {
        let r = rig([.call("set_target", ["mode": "host_current"])], .vmMacOS)
        r.engine.ask = { _ in false }
        try await r.engine.run("go")
        #expect(r.engine.mode == .vmMacOS)
    }
    @Test func anEmptyTreeBringsInTheVisionModel() async throws {
        let r = rig([.call("get_ui_tree", [:])])
        r.target.empty = true
        try await r.engine.run("go")
        #expect(r.brain.seen[1].last!.content.contains("a blue canvas"))
    }
    // What the model is told about the screen.
    private let form = (0..<20).map { "  #\($0 + 3) Button \"Choice \($0)\"" }.joined(separator: "\n")
    private func texts(_ r: Rig, _ call: Int) -> [String] { r.brain.seen[call].filter { $0.role == "tool" }.map(\.content) }

    @Test func afterTheFirstScreenOnlyChangesAreSentAndThePromptOnlyGrows() async throws {
        let r = rig([.call("get_ui_tree", [:]), .call("click", ["id": 2]), .call("click", ["id": 3])], .vmMacOS)
        r.target.screens = ["#2 CheckBox \"Bold\" value=\"off\"\n\(form)", "#2 CheckBox \"Bold\" value=\"on\"\n\(form)", "#2 CheckBox \"Bold\" value=\"on\"\n\(form)\n#40 Button \"New\""]
        try await r.engine.run("go")
        let t = texts(r, 3)
        #expect(t[0].hasPrefix("The screen now:\n#2 CheckBox \"Bold\" value=\"off\""))
        #expect(t[1] == "ok\naction_sent: true, verified: true\n\nChanges on the screen, everything else is still there:\n~ #2 CheckBox \"Bold\" value=\"on\"")
        #expect(t[2].hasSuffix("Changes on the screen, everything else is still there:\n+ #40 Button \"New\" (after #22)"))
        for i in 1...3 { #expect(r.brain.seen[i].map(\.content).starts(with: r.brain.seen[i - 1].map(\.content))) }
    }
    @Test func anotherWindowBringsAFullScreenAndDropsTheOldOne() async throws {
        let r = rig([.call("get_ui_tree", [:]), .call("get_ui_tree", ["app_name": "Notes"])], .vmMacOS)
        r.engine.onLog = { [unowned r] l in if l.contains("Notes") { r.target.window = 2 } }
        r.target.screens = [form]
        try await r.engine.run("go")
        #expect(texts(r, 2)[0] == "(older screen removed)" && texts(r, 2)[1].hasPrefix("The screen now:"))
    }
    @Test func readingAgainWithoutChangesGivesTheFullScreen() async throws {
        let r = rig([.call("get_ui_tree", [:]), .call("get_ui_tree", [:])], .vmMacOS)
        try await r.engine.run("go")
        #expect(texts(r, 2)[1].hasPrefix("The screen now:"))
    }
    @Test func anActionWithoutAVisibleEffectIsUnknownNotFailed() async throws {
        let r = rig([.call("get_ui_tree", [:]), .call("click", ["id": 2])], .vmMacOS)
        r.target.screens = [form]
        try await r.engine.run("go")
        #expect(texts(r, 2)[1] == "ok\naction_sent: true, verified: unknown (no change seen)\n\nChanges on the screen: none")
    }
    @Test func sendIsNotPressedAgainWhenNothingWasSeen() async throws {
        let r = rig([.call("get_ui_tree", [:]), .call("click", ["id": 1]), .call("click", ["id": 1])], .vmMacOS)
        try await r.engine.run("go")
        #expect(r.target.calls.filter { $0.hasPrefix("click") }.count == 1)
        #expect(texts(r, 3)[2].contains("was already sent once"))
    }
    @Test func focusIsNoProofThatSendWorked() async throws {
        let r = rig([.call("get_ui_tree", [:]), .call("click", ["id": 1]), .call("click", ["id": 1])], .vmMacOS)
        r.target.screens = ["Window:\n  #1 Button \"Send\"\n  #2 TextField \"To\"", "Window:\n  #1 Button \"Send\"\n  #2 TextField \"To\" (focused)\nMenuBar:\n  #3 MenuBarItem \"File\""]
        _ = try await r.engine.run("send it")
        #expect(r.target.calls.filter { $0.hasPrefix("click") }.count == 1)
    }
    @Test func otherClicksDoNotMakeASecondSendANewOne() async throws {
        let r = rig([.call("get_ui_tree", [:]), .call("click", ["id": 1]), .call("click", ["id": 2]), .call("click", ["id": 1])], .vmMacOS)
        r.target.screens = [form, form, form + "\n#9 Text \"Bold\""]
        try await r.engine.run("go")
        #expect(r.target.calls.filter { $0.hasPrefix("click") }.count == 2)
    }
    @Test func onTheHostAPersonDecidesAboutASecondPress() async throws {
        let r = rig([.call("get_ui_tree", [:]), .call("click", ["id": 1]), .call("click", ["id": 1])])
        var asked: [String] = []
        r.engine.ask = {
            asked.append($0); return true
        }
        try await r.engine.run("go")
        #expect(asked.count == 2 && asked[1].contains("again?"))
        #expect(r.target.calls.filter { $0.hasPrefix("click") }.count == 2)
    }
    @Test func aSecondMessageCanBeSentAfterTheFirstOneWorked() async throws {
        let r = rig([.call("get_ui_tree", [:]), .call("click", ["id": 1]), .call("type", ["id": 2, "text": "more"]), .call("click", ["id": 1])], .vmMacOS)
        r.target.screens = (0..<4).map { "#1 Button \"Send\"\n#2 TextField value=\"\($0)\"\n\(form)" }
        try await r.engine.run("go")
        #expect(r.target.calls.filter { $0.hasPrefix("click") }.count == 2)
    }
    @Test func stopsWhenItKeepsRepeatingItself() async throws {
        let r = rig(Array(repeating: .call("click", ["id": 2]), count: 20), .vmMacOS)
        #expect(try await r.engine.run("go").contains("same result"))
    }
    @Test func pressingTheSameButtonWhileItWorksIsNoLoop() async throws {
        let r = rig(Array(repeating: .call("click", ["id": 2]), count: 6), .vmMacOS)
        r.target.screens = (0...6).map { "Text \"Count\" value=\"\($0)\"" }
        #expect(try await r.engine.run("go") == "done")
    }
    @Test func panicStopsARunningCallMutesAndSuspendsTheVM() async throws {
        let r = rig([.call("run_shell", ["cmd": "hang"]), .call("click", ["id": 2])], .vmMacOS)
        let run = Task { try await r.engine.run("go") }
        try await until { r.target.calls.count == 1 }
        await r.engine.panic()
        #expect(try await run.value == "Stopped.")
        #expect(r.engine.muted && r.target.closed)
        #expect(r.vm.log == ["suspend"])
        #expect(r.target.calls.count == 1)
        #expect(r.engine.snapshot.status == .stopped)
    }
    @Test func panicAlsoEndsAWaitingQuestionAndLateAnswersDoNothing() async throws {
        let r = rig([.call("run_shell", ["cmd": "ls"])])
        let run = Task { try await r.engine.run("go") }
        try await until { r.engine.snapshot.status == .confirming }
        let q = try #require(r.engine.snapshot.question)
        await r.engine.panic()
        #expect(try await run.value == "Stopped.")
        #expect(!r.engine.answer(q.id, true))
        #expect(r.target.calls.isEmpty)
    }
    @Test func anAnswerCountsOnlyForItsOwnQuestion() async throws {
        let r = rig([.call("run_shell", ["cmd": "ls"])])
        let run = Task { try await r.engine.run("go") }
        try await until { r.engine.snapshot.question != nil }
        #expect(!r.engine.answer("another", true))
        #expect(r.engine.answer(r.engine.snapshot.question!.id, true))
        #expect(try await run.value == "done")
        #expect(r.target.calls == ["run_shell {\"cmd\":\"ls\"}"])
    }
    @Test func dictationSkipsTheModelAndUsesThisScreenEvenWhileAVMIsTheTarget() async throws {
        let r = rig([], .vmMacOS)
        try await r.engine.dictate("hello\nworld")
        #expect(r.brain.seen.isEmpty && r.opened == [.hostCurrent])
        #expect(r.target.calls == ["type_focused {\"text\":\"hello world\"}"])
    }
    @Test func theControlSocketSurvivesACrashAndRefusesASecondCopy() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("axon-\(UInt32.random(in: 0...(.max)))"), path = dir.appendingPathComponent("c.sock").path
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        // A bound socket that nobody listens on is what a killed process leaves.
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var a = sockaddr_un(); a.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &a.sun_path) { $0.copyBytes(from: Array(path.utf8) + [0]) }
        #expect(withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } } == 0)
        close(fd)
        let r = rig([.say("hi")]), c = try await ControlServer(r.engine, path: path)
        #expect(try JSONDecoder().decode(Snapshot.self, from: try await ControlServer.request("GET", "/status", path: path)) == r.engine.snapshot)
        await #expect(throws: AxonError.self) { try await ControlServer(rig([]).engine, path: path) }
        _ = try await ControlServer.request("POST", "/task", ["text": "go"], path: path)
        try await until { r.engine.snapshot.last == "hi" }
        c.stop()
    }
    @Test func aHelperStopsWithItsOwner() async throws {
        var h: Helper? = try Helper("sleep", ["471.25"])
        func alive() async throws -> Bool { try await Programs.run("pgrep", ["-f", "^/bin/sleep 471.25"]).code == 0 }
        for _ in 0..<50 { if try await alive() { break }; try await Task.sleep(for: .milliseconds(50)) }
        #expect(try await alive())
        withExtendedLifetime(h) {}
        h = nil // a crash closes the same pipe
        for _ in 0..<50 { if try await !alive() { break }; try await Task.sleep(for: .milliseconds(50)) }
        #expect(try await !alive())
    }
}

@Suite struct ScreenTests {
    private func diff(_ a: [String], _ b: [String]) -> ScreenDiff { ScreenDiff(from: a.joined(separator: "\n"), to: b.joined(separator: "\n")) }
    @Test func namesWhatCameWentAndChanged() {
        let d = diff(
            ["Window \"A\":", "  #1 Button \"Save\"", "  #2 TextField \"Name\" value=\"x\"", "  Text \"Total\" value=\"1\""],
            ["Window \"A\":", "  #2 TextField \"Name\" value=\"y\"", "  Sheet:", "    #7 Button \"OK\"", "  Text \"Total\" value=\"2\""])
        #expect(
            d.text == """
                ~ #2 TextField "Name" value="y"
                ~ Text "Total" value="2"
                + Sheet: (after #2)
                + #7 Button "OK"
                - #1 Button "Save"
                """)
        #expect(!d.reordered)
    }
    @Test func aNewTitleIsNoNewWindow() { #expect(diff(["Window:", "#1 Row"], ["Window \"About\":", "#1 Row"]).text == "~ Window \"About\":") }
    @Test func aNewOrderIsNoticed() { #expect(diff(["#1 Row \"a\"", "#2 Row \"b\""], ["#2 Row \"b\"", "#1 Row \"a\""]).reordered) }
    @Test func anIDTwiceIsNoProblem() { #expect(diff(["#1 Row", "#1 Row"], ["#1 Row", "#1 Row", "#2 Row"]).text == "+ #2 Row (after #1)") }
    @Test func sameTextTwiceIsNoProblem() { #expect(diff(["Text \"a\"", "Text \"a\""], ["Text \"a\""]).text == "- Text \"a\"") }
    @Test func aClockProvesNothing() {
        func screen(_ s: String) -> Screen { Screen(ToolOutput(s, structured: ["app": ["name": "A"], "window": 1])) }
        let a = screen("Text \"Clock\" value=\"1\"\n#1 Button \"Go\""), b = screen("Text \"Clock\" value=\"2\"\n#1 Button \"Go\"")
        #expect(b.differs(from: a) && !b.differs(from: a, ignoring: ["Text \"Clock\"|1"]))
    }
    @Test func diffsAddingUpToAScreenBringANewOne() {
        func screen(_ n: Int) -> Screen {
            Screen(ToolOutput("#1 TextField value=\"\(n)\"\n#2 Button \"Pays for two changes only\"", structured: ["app": ["name": "A"], "window": 1]))
        }
        var f = ScreenFeed()
        #expect((0..<6).map { f.changes(to: screen($0)) == nil } == [true, false, false, true, false, false])
    }
    @Test func idsStayAndAreNeverReused() {
        func e(_ label: String, _ frame: String, _ window: Int = 1) -> StableIDs.Seen { .init(window: window, role: "Button", label: label, name: "", frame: frame) }
        var s = StableIDs()
        #expect(s.assign([e("Save", "a"), e("Delete", "b"), e("Delete", "c")]) == [1, 2, 3])
        #expect(s.assign([e("Save", "z"), e("Delete", "b"), e("Delete", "c")]) == [1, 2, 3])
        #expect(s.assign([e("Save", "z"), e("Delete", "b")]) == [1, 4]) // which Delete is left cannot be told
        #expect(s.assign([e("Save", "z", 2)]) == [5])
        #expect(s.assign([e("Save", "z")]) == [6])
    }
}

@Suite struct RencodeTests {
    @Test func matchesBytesFromTheXpraServer() throws {
        // Written by Xpra 7's own encoder.
        let known: [(Any, String)] = [
            (43, "2b"), (44, "3e2c"), (-1, "46"), (-32, "65"), (-33, "3edf"), (200, "3f00c8"), (-200, "3fff38"), (70000, "4000011170"), (8_589_934_592, "410000000200000000"),
            (1.5, "2c3ff8000000000000"), (true, "43"), (false, "44"), ("", "80"), ("é", "82c3a9"), (Data("ab".utf8), "322f6162"), ([1, "a"] as [Any], "c2018161"),
            (["a": 1] as [String: Any], "67816101"),
        ]
        for (v, hex) in known { #expect(try Rencode.encode(v).map { String(format: "%02x", $0) }.joined() == hex, "\(v)") }
    }
    @Test func readsBackWhatItWrites() throws {
        let long = (0..<70).map { $0 } as [Any], wide = Dictionary(uniqueKeysWithValues: (0..<30).map { ("k\($0)", $0 as Any) })
        let v: [Any] = ["hello", String(repeating: "x", count: 100), Data(count: 300), long, wide, -5, 1.25, true]
        #expect((try Rencode.decode(Rencode.encode(v)) as? NSArray) == v as NSArray)
    }
    @Test func refusesBrokenPackets() {
        for bytes: [UInt8] in [[], [0x82, 0x61], [0x39, 0x39, 0x2F], [0xC2, 1], [0x3B, 1], [0x7F], [UInt8](repeating: 0xC1, count: 100)] {
            #expect(throws: (any Error).self) { try Rencode.decode(Data(bytes)) }
        }
    }
}
