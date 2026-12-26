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
    var calls: [String] = [], closed = false, empty = false, silent = false, counts = false, shows = "", player: String?, moving = false
    let app: JSON = ["name": "Notes", "bundle_id": "com.apple.Notes"]
    func listTools() async throws -> [Tool] {
        ["get_ui_tree", "click", "type", "hotkey", "run_shell", "screenshot", "frontmost_app", "type_focused", "open_app", "sound"].map {
            Tool(name: $0, description: "", schema: $0 == "run_shell" ? ["required": ["cmd"]] : [:])
        }
    }
    func call(_ name: String, _ args: JSON) async throws -> ToolOutput {
        if name != "frontmost_app" { calls.append("\(name) \(json(args))") }
        switch name {
        case "get_ui_tree" where player != nil: return ToolOutput("", structured: ["app": app, "elements": [["id": 5, "role": "Button", "label": player!]] as [JSON]])
        case "click" where moving: moving = false; player = "Full screen keyboard shortcut f"; return ToolOutput("ok")
        case "click" where player != nil: player = player?.hasPrefix("Full") == true ? "Exit full screen (f)" : "Full screen (f)"; return ToolOutput("ok")
        case "get_ui_tree":
            return ToolOutput(
                "[1] Button \"Send\"" + (counts ? " \(calls.count)" : "") + shows,
                structured: ["app": app, "elements": [["id": 1, "role": "Button", "label": "Send"], ["id": 2, "role": "Button", "label": "Bold"]] as [JSON], "empty": empty])
        case "frontmost_app": return ToolOutput("", structured: app)
        case "screenshot": return ToolOutput("shot", images: ["x"])
        case "open_app":
            let known = args["name"] as? String == "Safari" || args["name"] == nil && args["url"] != nil
            return known ? ToolOutput("Safari is open and in front.") : ToolOutput("There is no such app.", isError: true)
        case "sound": return silent ? ToolOutput("Nothing is playing.", isError: true) : ToolOutput("Paused.")
        case "run_shell" where args["cmd"] as? String == "hang": try await Task.sleep(for: .seconds(60)); return ToolOutput("late")
        default: return ToolOutput("ok")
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
        #expect(r.target.calls == ["get_ui_tree {}", "click {\"id\":2}", "get_ui_tree {\"app_name\":\"Notes\"}"])
    }
    @Test func opensAnAppWithoutTheModel() async throws {
        let r = rig([.say("model")])
        #expect(try await r.engine.run("Open Safari.") == "Safari is open and in front.")
        #expect(r.brain.seen.isEmpty && r.target.calls == [#"open_app {"name":"Safari"}"#])
        // The model still learns what happened, for a follow-up such as "close it".
        #expect(try await r.engine.run("close it") == "model")
        #expect(r.brain.seen[0].contains { $0.content == "Safari is open and in front." })
    }
    @Test func asksTheModelWhenThereIsNoSuchApp() async throws {
        let r = rig([.say("model")])
        #expect(try await r.engine.run("open the pod bay doors") == "model")
        #expect(r.brain.seen[0].map(\.role) == ["system", "user"])
    }
    @Test(arguments: [
        ("Open Safari.", "Safari"), ("please open the Calculator app", "Calculator"), ("launch Visual Studio Code", "Visual Studio Code"), ("Открой Заметки", "Заметки"),
        ("Open Calculator and work out 12 times 7.", nil),
        ("open TextEdit, write buy milk", nil), ("open a new tab", nil), ("open example.com", nil),
        ("open my notes", nil), ("start in the background", nil),
    ])
    func onlyAPlainRequestSkipsTheModel(_ said: String, _ app: String?) { #expect(Shortcut.appToOpen(said) == app) }
    @Test(arguments: [
        ("Open youtube.com in Safari", ["name": "Safari", "url": "youtube.com"]), ("go to https://example.com/a?b=1.", ["url": "https://example.com/a?b=1"]),
        ("Открой пример.рф в Google Chrome", ["name": "Google Chrome", "url": "пример.рф"]), ("please open news.bbc.co.uk", ["url": "news.bbc.co.uk"]),
        ("open report.pdf", nil), ("open notes.md in TextEdit", nil), ("open Safari.app", nil), ("open youtube.com and search for cats", nil),
        ("open youtube.com in Safari and search for cats", nil), ("open youtube.com in a new tab", nil), ("open Safari", nil),
    ])
    func onlyAPlainWebAddressSkipsTheModel(_ said: String, _ args: [String: String]?) { #expect(Shortcut.pageToOpen(said) == args) }
    @Test func opensAWebPageWithoutTheModel() async throws {
        let r = rig([.say("model")])
        #expect(try await r.engine.run("Open youtube.com in Safari") == "Safari is open and in front.")
        #expect(r.brain.seen.isEmpty && r.target.calls == [#"open_app {"name":"Safari","url":"youtube.com"}"#])
    }
    @Test func goesOnWhenTheModelDoesNotSayThatAllIsDone() async throws {
        let r = rig([.call("find_online", ["kind": "pictures", "query": "red pandas"]), .call("open_app", ["name": "Safari"]), .say("Done.")])
        r.engine.ask = neverAsk
        #expect(try await r.engine.run("Show me red pandas and then bring Safari to the front") == "Done.")
        #expect(r.target.calls.contains(#"open_app {"name":"Safari"}"#))
    }
    @Test func looksOnTheWebWhenNoAppHasThatName() async throws {
        let r = rig([.call("find_online", ["kind": "pictures", "query": "red pandas", "only_wish": false]), .say("Here they are.")])
        var steps: [String] = []
        r.engine.onLog = { steps.append($0) }
        r.engine.ask = neverAsk
        #expect(try await r.engine.run("Open red panda pictures") == "Here they are.")
        #expect(r.target.calls.prefix(2) == [#"open_app {"name":"red panda pictures"}"#, #"open_app {"url":"https://www.google.com/search?udm=2&q=red%20pandas"}"#])
        #expect(!steps.contains { $0.contains("open_app") }) // nothing was opened under that name
    }
    @Test func pressesThePlayersFullScreenButtonAndChecksIt() async throws {
        let r = rig([.say("model")])
        r.target.player = "Full screen (f)"
        #expect(try await r.engine.run("make it full screen") == "The video is in full screen.")
        #expect(try await r.engine.run("Full screen") == "The video is in full screen." && r.target.calls.filter { $0.hasPrefix("click") }.count == 1)
        #expect(try await r.engine.run("exit full screen") == "The video is no longer in full screen.")
        r.target.moving = true // so the first press is lost
        #expect(try await r.engine.run("make it full screen") == "The video is in full screen." && r.target.calls.filter { $0.hasPrefix("click") }.count == 4)
        r.target.player = nil // no video, so the window
        _ = try await r.engine.run("full screen")
        #expect(r.target.calls.last == #"window_full_screen {"on":true}"# && r.brain.seen.isEmpty)
    }
    @Test func pausesWithoutTheModelUnlessNothingIsPlaying() async throws {
        let r = rig([.say("model"), .say("model")])
        #expect(try await r.engine.run("Pause the music.") == "Paused.")
        #expect(r.brain.seen.isEmpty && r.target.calls == [#"sound {"play":false}"#])
        // The model learns what happened, but not of a tool that it does not have.
        #expect(try await r.engine.run("what did you do?") == "model")
        #expect(r.brain.seen[0].map(\.role) == ["system", "user", "assistant", "tool", "assistant", "user"])
        r.target.silent = true
        #expect(try await r.engine.run("pause") == "model")
    }
    @Test func anIncompleteCallGoesBackToTheModelInsteadOfAsking() async throws {
        let r = rig([.call("run_shell", ["command": "ls"])])
        r.engine.ask = neverAsk
        try await r.engine.run("go")
        #expect(r.target.calls.isEmpty)
        #expect(r.brain.seen[1].last!.content.contains("run_shell needs: cmd"))
    }
    @Test func aNumberThatIsNowhereOnTheScreenIsCheckedOnce() async throws {
        let r = rig([.call("run_shell", ["cmd": "wc"]), .say("There are 20 lines."), .say("There are 21 lines.")], .vmMacOS)
        #expect(try await r.engine.run("count them") == "There are 21 lines.")
        #expect(r.brain.seen.count == 3 && r.brain.seen[2].last!.content.contains("says 20"))
        // Numbers from the request and the screen need no check, and ids do not count as seen.
        let fine = rig([.call("click", ["id": 2]), .say("Clicked 5 times.")], .vmMacOS)
        #expect(try await fine.engine.run("click it 5 times") == "Clicked 5 times.")
        #expect(fine.brain.seen.count == 2)
        let step = rig([.call("click", ["id": 2]), .say("First 200, then 2.")], .vmMacOS)
        step.target.counts = true
        #expect(try await step.engine.run("work it out") == "First 200, then 2.")
        let words = rig([.call("click", ["id": 2]), .say("It is 134.375.")], .vmMacOS)
        words.target.shows = "one hundred thirty four point three seven five"
        #expect(try await words.engine.run("work it out") == "It is 134.375.")
        // The screen is read once more before the model is asked: the counter is at 3 by then.
        let slow = rig([.call("click", ["id": 2]), .say("It is 3.")], .vmMacOS)
        slow.target.counts = true
        #expect(try await slow.engine.run("work it out") == "It is 3.")
        #expect(slow.brain.seen.count == 2)
        let id = rig([.call("click", ["id": 1]), .say("It shows 1."), .say("It shows nothing.")], .vmMacOS)
        #expect(try await id.engine.run("what does it show") == "It shows nothing.")
    }
    @Test func aModelGoingInCirclesIsToldAndThenStopped() async throws {
        let circle = (1...9).flatMap { _ in [Step.call("click", ["id": 2]), .call("get_ui_tree", [:])] }
        let r = rig(circle, .vmMacOS)
        #expect(try await r.engine.run("go").contains("same result"))
        #expect(r.brain.seen.count == 7)
        #expect(!r.brain.seen[2].last!.content.contains("did this before") && r.brain.seen[3].last!.content.contains("did this before"))
        // Pressing one button often is fine as long as the screen changes.
        let busy = rig((1...6).map { _ in .call("click", ["id": 2]) }, .vmMacOS)
        busy.target.counts = true
        #expect(try await busy.engine.run("go") == "done")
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
    @Test func onlyTheNewestTreeStaysInThePrompt() async throws {
        let r = rig([.call("get_ui_tree", [:]), .call("get_ui_tree", ["app_name": "Notes"])])
        try await r.engine.run("go")
        #expect(r.brain.seen[2].filter { $0.toolName == "get_ui_tree" }.map { $0.content.contains("(older") } == [true, false])
    }
    @Test func stopsWhenItKeepsRepeatingItself() async throws {
        let r = rig(Array(repeating: .call("click", ["id": 2]), count: 20), .vmMacOS)
        #expect(try await r.engine.run("go").contains("same result"))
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
