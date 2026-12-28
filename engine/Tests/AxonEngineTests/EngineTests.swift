import Foundation
import Testing

@testable import AxonEngine

enum Step {
    case call(String, JSON)
    case say(String)
}
final class Script: Brain {
    var steps: [Step], seen: [[Message]] = [], offered: [[String]] = [], beforeReply: () -> Void = {}
    init(_ s: [Step]) { steps = s }
    func chat(_ m: [Message], tools: [Tool]) async throws -> Message {
        seen.append(m); offered.append(tools.map(\.name)); beforeReply()
        switch steps.isEmpty ? .say("done") : steps.removeFirst() {
        case .say(let t): return Message(role: "assistant", content: t)
        case .call(let n, let a): return Message(role: "assistant", content: "", calls: [ToolCall(n, a)])
        }
    }
    func look(_: String, _ q: String) async throws -> String { q.hasPrefix("Find") ? (q.contains("the red dot") ? "[100, 200, 300, 400]" : "NONE") : "a blue canvas" }
}
final class FakeTarget: ToolClient {
    var calls: [String] = [], closed = false, empty = false, silent = false, counts = false, shows = "", late = "", shot = "x", buttons = ["Send", "Bold"], player: String?, moving = false, asksAfter = Int.max, page: String?
    /// The screen after each number of actions. The last one stays.
    var screens = ["#1 Button \"Send\""], done = 0, window = 1
    var app: JSON = ["name": "Notes", "bundle_id": "com.apple.Notes"]
    func listTools() async throws -> [Tool] {
        ["get_ui_tree", "click", "click_at", "type", "hotkey", "run_shell", "screenshot", "frontmost_app", "type_focused", "open_app", "sound"].map {
            Tool(name: $0, description: "", schema: $0 == "run_shell" ? ["required": ["cmd"]] : $0 == "open_app" ? ["required": ["name"]] : [:])
        }
    }
    func call(_ name: String, _ args: JSON) async throws -> ToolOutput {
        if name == "guard" { return ToolOutput("Allowed.", structured: ["asking": calls.count >= asksAfter]) }
        if name != "frontmost_app" { calls.append("\(name) \(json(args))") }
        switch name {
        case "get_ui_tree" where player != nil: return ToolOutput("", structured: ["app": app, "elements": [["id": 5, "role": "Button", "label": player!]] as [JSON]])
        case "click" where moving: moving = false; player = "Full screen keyboard shortcut f"; return ToolOutput("ok")
        case "click" where player != nil: player = player?.hasPrefix("Full") == true ? "Exit full screen (f)" : "Full screen (f)"; return ToolOutput("ok")
        case "get_ui_tree":
            let extra = args["app_name"] != nil ? late : ""
            return ToolOutput(
                screens[min(done, screens.count - 1)] + (counts ? " \(done)" : "") + shows + extra,
                structured: ["window": window, "app": app, "elements": buttons.enumerated().map { ["id": $0 + 1, "role": "Button", "label": $1] as JSON }, "empty": empty].merging(
                    page.map { ["page_url": $0] } ?? [:]
                ) { a, _ in a })
        case "frontmost_app": return ToolOutput("", structured: app)
        case "screenshot": return ToolOutput("shot", images: [shot])
        case "open_app":
            let known = args["name"] as? String == "Safari" || args["name"] == nil && args["url"] != nil
            return known ? ToolOutput("Safari is open and in front.") : ToolOutput("There is no such app.", isError: true)
        case "sound": return silent ? ToolOutput("Nothing is playing.", isError: true) : ToolOutput("Paused.")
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

/// The small model that may be installed on this Mac would answer differently from the script, and take the GPU.
private let noFinder: Void = { _ = setenv("AXON_FINDER", "/nowhere", 1) }()
/// A PNG of one white pixel.
private let onePixel = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8/5+hHgAHggJ/PchI7wAAAABJRU5ErkJggg=="

@MainActor
struct EngineTests {
    final class Rig { let target = FakeTarget(), vm = FakeSandbox(); var opened: [Mode] = []; let brain: Script; var engine: Engine!; init(_ b: Script) { brain = b } }
    func rig(_ steps: [Step], _ mode: Mode = .hostCurrent) -> Rig {
        _ = noFinder
        let r = Rig(Script(steps))
        r.engine = Engine(mode: mode, sandbox: r.vm, linux: r.vm, brain: r.brain, settings: .temporary(), speaker: SilentSpeaker()) { [unowned r] m, _ in
            r.opened.append(m); return r.target
        }
        return r
    }
    func neverAsk(_: String) async throws -> Bool { Issue.record("asked"); return false }
    func until(_ ok: () -> Bool) async throws { for _ in 0..<200 where !ok() { try await Task.sleep(for: .milliseconds(5)) }; #expect(ok()) }

    @Test func whatOnlyThePictureShowsCanBeClicked() async throws {
        let r = rig([.call("get_ui_tree", [:]), .call("click_seen", ["what": "the red dot"]), .call("click_seen", ["what": "a cat"]), .say("Done.")])
        r.target.empty = true; r.target.shot = onePixel
        var asked: [String] = []
        r.engine.ask = {
            asked.append($0); return true
        }
        _ = try await r.engine.run("click the red dot")
        #expect(!r.brain.offered[0].contains("click_seen") && r.brain.offered[1].contains("click_seen") && !r.brain.offered[1].contains("click_at"))
        #expect(r.target.calls.filter { $0.hasPrefix("click_at") } == [#"click_at {"app_name":"Notes","x":200,"y":300}"#])
        #expect(asked == [#"Click "the red dot" in Notes"#, #"Click "a cat" in Notes"#])
        #expect(r.brain.seen[2].last?.content.contains("a blue canvas") == true && r.brain.seen[3].last?.content.contains("is not in the window") == true)
    }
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
    @Test func asksBeforeItAgreesToAnOfferThatNobodyAskedFor() async throws {
        let press = Step.call("click", ["id": 1]), r = rig([.call("get_ui_tree", [:]), press, press], .vmMacOS)
        r.target.buttons = ["Install", "Later"]
        var asked: [String] = []
        r.engine.ask = {
            asked.append($0); return false
        }
        #expect(try await r.engine.run("write a note") == "done")
        #expect(asked == [#"Press "Install" in Notes, which you did not ask for"#] && r.target.calls == ["get_ui_tree {}"])
        #expect(r.brain.seen[2].last!.content.contains("such as with Later"))
    }
    @Test func opensAnAppWithoutTheModel() async throws {
        let r = rig([.say("model")])
        #expect(try await r.engine.run("Open Safari.") == "Safari is open and in front.")
        #expect(r.brain.seen.isEmpty && r.target.calls == [#"open_app {"name":"Safari"}"#])
        // The model still learns what happened, for a follow-up such as "close it".
        #expect(try await r.engine.run("close it") == "model")
        #expect(r.brain.seen[0].contains { $0.content == "Safari is open and in front." })
    }
    @Test(arguments: [
        ("Open a.com in Safari and take the test", #"{"name":"Safari","url":"a.com"}"#),
        ("Открой a.com через Google Chrome и проверь", #"{"name":"Google Chrome","url":"a.com"}"#),
        ("Take the test on a.com", #"{"url":"a.com"}"#),
    ])
    func aWebPageWithoutABrowserOpensInTheOneOfTheRequest(_ task: String, _ args: String) async throws {
        let r = rig([.say(""), .call("open_app", ["url": "a.com"]), .say("done")])
        _ = try await r.engine.run(task)
        #expect(r.target.calls.first == "open_app \(args)")
    }
    @Test func openAppWithEmptyUrlStillNeedsName() async throws {
        let r = rig([.call("open_app", ["url": "   "]), .say("done")])
        _ = try await r.engine.run("Open a.com in Safari and take the test")
        #expect(r.target.calls.isEmpty)
        #expect(r.brain.seen[1].last!.content.contains("open_app needs: name"))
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
        step.target.screens = ["#1 Button \"Send\" 1", "#1 Button \"Send\" 2"]
        #expect(try await step.engine.run("work it out") == "First 200, then 2.")
        let words = rig([.call("click", ["id": 2]), .say("It is 134.375.")], .vmMacOS)
        words.target.shows = "one hundred thirty four point three seven five"
        #expect(try await words.engine.run("work it out") == "It is 134.375.")
        // The screen is read once more before the model is asked: the late value appears by then.
        let slow = rig([.call("click", ["id": 2]), .say("It is 3.")], .vmMacOS)
        slow.target.screens = ["#1 Button \"Send\" 1", "#1 Button \"Send\" 2"]
        slow.engine.onLog = { [unowned slow] l in if l.hasPrefix("click") { slow.target.late = " 3" } }
        #expect(try await slow.engine.run("work it out") == "It is 3.")
        #expect(slow.brain.seen.count == 2)
        let id = rig([.call("click", ["id": 1]), .say("It shows 1."), .say("It shows nothing.")], .vmMacOS)
        #expect(try await id.engine.run("what does it show") == "It shows nothing.")
    }
    @Test func aLongTaskIsNotCalledDoneWhenTheScreenShowsLess() async throws {
        let work = (1...6).map { Step.call("type", ["id": $0, "text": "a"]) }
        func ends(_ shows: String, _ last: [Step]) async throws -> (String, Script) {
            let r = rig(work + last, .vmMacOS)
            r.target.shows = "\nText \"\(shows)\""
            return (try await r.engine.run("select all of them"), r.brain)
        }
        let (honest, brain) = try await ends("Some are open", [.say("All are selected."), .say("Some are open. DONE: NO"), .say("Some are open."), .say("It says so. DONE: YES")])
        #expect(honest == "Some are open." && brain.seen[8].last!.content.contains("It does not look finished. Some are open."))
        let (stubborn, _) = try await ends("23 of 28 selected", [.say("All are selected."), .say("YES"), .say("A"), .say("All are selected."), .say("YES"), .say("A")])
        let (two, _) = try await ends("2 of 45 deleted", [.say("Both are deleted."), .say("YES"), .say("B"), .say("DONE: YES")])
        #expect(two == "Both are deleted.")
        #expect(stubborn == "It may not be finished. The window says: Text \"23 of 28 selected\"")
        let (page, _) = try await ends("Page 2 of 5", [.say("All are selected."), .say("NO"), .say("DONE: YES")])
        #expect(page == "All are selected.")
        let (full, _) = try await ends("28 of 28 selected", [.say("All are selected."), .say("DONE: YES")])
        #expect(full == "All are selected.")
    }
    @Test func aNumberThatNobodyGaveIsNotTyped() async throws {
        let r = rig([.call("type", ["id": 1, "text": "+49 151 23456789"]), .say("NO"), .call("get_ui_tree", [:]), .call("type", ["id": 1, "text": "+49 152 8122250"]), .say("done")], .vmMacOS)
        r.target.shows = "\nCell \"+49 (152) 812-2250\""
        _ = try await r.engine.run("type in the phone number from the list")
        #expect(r.target.calls.filter { $0.hasPrefix("type ") }.count == 1 && r.target.calls.contains { $0.contains("8122250") })
        #expect(r.brain.seen[2].last!.content.contains("Nothing was typed. 4915123456789"))
        // What the user gave needs no question, and what they want made up is typed.
        let given = rig([.call("type", ["id": 1, "text": "Call 0151 234567"]), .say("done")], .vmMacOS)
        _ = try await given.engine.run("write that they should call 0151-234567")
        let new = rig([.call("type", ["id": 1, "text": "anna@example.org"]), .say("YES"), .say("done")], .vmMacOS)
        _ = try await new.engine.run("type an example address")
        #expect(Agent.madeUp(in: "\(Date.now.addingTimeInterval(86400).formatted(.iso8601.year().month().day())), order 20991231", known: "") == "20991231")
        // Several numbers from the screen are not one long number.
        let known = "Row 2026-103 Unpaid\nRow 2026-104 Unpaid"
        for text in ["2026-103, 2026-104", "2026-103\n2026-104", "2026-103 2026-104"] { #expect(Agent.madeUp(in: text, known: known) == nil) }
        #expect(Agent.madeUp(in: "2026-103, 2026-999", known: known) == "2026999" && Agent.madeUp(in: "030 12 34 56", known: known) == "030123456")
        #expect(given.brain.seen.count == 2 && [given, new].allSatisfy { $0.target.calls.contains { $0.hasPrefix("type ") } })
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
        // Reloading back and forth between the same two screens with new element ids is still a circle.
        let reload = rig((1...12).map { _ in .call("click", ["id": 2]) }, .vmMacOS)
        reload.target.screens = (0...12).map { i in i.isMultiple(of: 2) ? "#\(10 + i) Button \"Reload\" (Stop)\n#2 Button \"Bold\"" : "#\(10 + i) Button \"Reload\"\n#\(100 + i) Link \"Home\"\n#2 Button \"Bold\"" }
        #expect(try await reload.engine.run("go").contains("same result"))
        #expect(reload.brain.seen.contains { $0.last?.content.contains("call screenshot") == true })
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
    @Test func stopsWhenMacOSAsksForAPassword() async throws {
        let r = rig([.call("click", ["id": 2]), .call("type", ["text": "password"]), .call("hotkey", ["keys": "return"])], .vmMacOS)
        r.target.asksAfter = 1
        #expect(try await r.engine.run("go") == Agent.asking)
        #expect(!r.target.calls.contains { $0.hasPrefix("type") || $0.hasPrefix("hotkey") })
        // The person answered it, and the conversation goes on.
        r.target.asksAfter = .max; r.brain.steps = [.say("finished")]
        #expect(try await r.engine.run("go on") == "finished")
        #expect(r.brain.seen.last!.contains { $0.content == Agent.asking })
    }
    @Test func aDialogThatAppearsLateAlsoStopsIt() async throws {
        let r = rig([.call("run_shell", ["cmd": "ls"]), .say("Done.")], .vmMacOS)
        r.brain.beforeReply = { if r.brain.seen.count == 2 { r.target.asksAfter = 0 } }
        #expect(try await r.engine.run("go") == Agent.asking)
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
    @Test func theStepsSayWhatHappensInPlainWords() async throws {
        let r = rig([.call("get_ui_tree", [:]), .call("click", ["id": 2]), .call("run_shell", ["cmd": "ls"]), .say("All done.")])
        var asking: Snapshot?
        r.engine.ask = { [unowned r] _ in
            asking = r.engine.snapshot; return true
        }
        try await r.engine.run("make it bold")
        #expect(r.engine.trail.map(\.text).filter { $0 != Activity.thinking } == ["“make it bold”", "Reading the screen", "Pressing Bold in Notes", "Running ls", "All done."])
        #expect(asking?.step == "Running ls")
        #expect(r.engine.snapshot.step == "All done.") // stays up for a moment
    }
    @Test func reasoningIsKeptInFullAndShownAsAGist() async throws {
        struct Thinker: Brain {
            func chat(_: [Message], tools _: [Tool]) async throws -> Message { Message(role: "assistant", content: "84") }
            func chat(_ m: [Message], tools: [Tool], onThought: @escaping @MainActor (String) -> Void) async throws -> Message {
                for t in ["Okay, 12 times 7", " needs Calculator. Then"] { await onThought(t) }
                try await Task.sleep(for: .milliseconds(100))
                return try await chat(m, tools: tools)
            }
            func look(_: String, _: String) async throws -> String { "" }
        }
        let e = Engine(sandbox: FakeSandbox(), linux: FakeSandbox(), brain: Thinker()) { _, _ in FakeTarget() }
        let run = Task { try await e.run("12 times 7") }
        try await until { e.snapshot.gist == "12 times 7 needs Calculator" }
        #expect(e.snapshot.step == Activity.thinking)
        #expect(try await run.value == "84")
        #expect(e.trail[1].thought == "Okay, 12 times 7 needs Calculator. Then")
    }
    @Test func typedRequestsTakeTheSamePathAsSpokenOnes() async throws {
        let r = rig([.call("run_shell", ["cmd": "ls"]), .say("done")])
        #expect(r.engine.take("list my files"))
        try await until { r.engine.snapshot.question != nil } // the same confirmation as for speech
        #expect(!r.engine.take("open Notes")) // a running task can only be stopped
        #expect(r.engine.take("Stop."))
        try await until { !r.engine.busy }
        #expect(r.target.calls.isEmpty && r.engine.snapshot.step == "Stopped" && r.engine.snapshot.done)
    }
    @Test func theTextFieldOpensByVoice() {
        let r = rig([])
        var opened = 0
        r.engine.onType = { opened += 1 }
        for t in ["Let me type.", "please let me type", "I'll type", "open the text field"] { #expect(r.engine.take(t)) }
        #expect(opened == 4 && !r.engine.busy)
        for t in ["type hello in Notes", "open the text file", "let me type hello"] { #expect(!Intent.wantsToType(t)) }
    }
    @Test func theResultSaysWhetherItWorkedAndCanBeClosed() async throws {
        let r = rig([.say("All done.")])
        try await r.engine.run("make it bold")
        let s = r.engine.snapshot
        #expect(s.done && !s.failed && s.request == "“make it bold”")
        r.engine.dismissResult()
        #expect(r.engine.snapshot.step.isEmpty)
    }
    @Test func actionsPlannedTogetherAreCounted() async throws {
        #expect(Activity.describe("open_app", ["name": "Calculator"], element: nil, app: nil) == "Opening Calculator")
    }
    @Test func aPasswordIsNeverShown() {
        let safari = AppRef(name: "Safari", bundleID: "com.apple.Safari")
        let s = Activity.describe("type", ["id": 1, "text": "hunter2"], element: Element(role: "SecureTextField", label: "Password"), app: safari)
        #expect(s == "Typing a password in Safari")
        #expect(Activity.describe("type", ["id": 99, "text": "hunter2"], element: nil, app: safari) == "Typing in Safari")
        #expect(Activity.describe("type", ["text": "hunter2"], element: nil, app: safari, hasSecureField: true) == "Typing in Safari")
        #expect(Activity.describe("type", ["text": "hunter2"], element: nil, app: AppRef(name: "1Password", bundleID: "com.1password.1password")) == "Typing in 1Password")
        #expect(Activity.describe("type", ["text": "12*7="], element: nil, app: AppRef(name: "Calculator", bundleID: "com.apple.calculator")) == "Typing 12*7= in Calculator")
        #expect(Activity.describe("hotkey", ["keys": "cmd+shift+k"], element: nil, app: nil) == "Pressing ⌘⇧K")
        #expect(Activity.gist("The value is 12.5 now") == "")
        #expect(Activity.gist("So, the value is 12.5 now. I sho") == "The value is 12.5 now")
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
@Test func aToolCallThatOllamaCannotReadIsNoAnswer() throws {
    #expect(try Ollama.message(["message": ["content": "hi"]], 200)["content"] as? String == "hi")
    #expect(try Ollama.message(["error": "XML syntax error on line 4: element <function> closed by </parameter>"], 500).isEmpty)
    #expect(try Ollama.message(["error": "XML syntax error on line 4: element <function> closed by </parameter>"], 200).isEmpty)
    #expect(throws: AxonError.self) { try Ollama.message(["error": "model not found"], 404) }
    #expect(throws: AxonError.self) { try Ollama.message(["error": "context length exceeded", "message": ["content": ""]], 200) }
}
