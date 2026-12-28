import AxonDaemonCore
import Foundation
import Testing

@testable import AxonEngine

/// Answers find_step and do_step from a list of labels that are on the "screen".
private final class SkillTarget: ToolClient {
    var calls: [String] = [], missing: Set<String> = [], dead: Set<String> = [], recorded: [SkillStep] = []
    private var current = ""
    func listTools() async throws -> [Tool] { ["record", "find_step", "do_step", "get_ui_tree", "click"].map { Tool(name: $0, description: "", schema: [:]) } }
    func call(_ name: String, _ args: JSON) async throws -> ToolOutput {
        switch name {
        case "record":
            calls.append("record \(args["action"]!)")
            return ToolOutput("", structured: ["count": 1, "recording": true, "steps": recorded.map(\.json), "language": "en"])
        case "find_step":
            let s = SkillStep(json: args["step"])!
            current = s.kind == .type ? "\(s.label!)=\(s.text!)" : s.path?.last ?? s.label ?? s.keys ?? ""
            if missing.contains(current) { return ToolOutput("In Mail, there is no \(current).", isError: true) }
            return ToolOutput("", structured: ["id": 1, "role": s.role ?? "Window", "label": s.label ?? ""])
        case "do_step":
            calls.append(current)
            return ToolOutput("ok", structured: ["acted": true], isError: dead.contains(current))
        case "get_ui_tree":
            return ToolOutput("[1] Button \"Send\"", structured: ["app": ["name": "Pages", "bundle_id": "x.pages"], "elements": [["id": 1, "role": "Button", "label": "Send"]]])
        case "guard": return ToolOutput("Allowed.", structured: ["asking": false])
        default: calls.append("\(name) \(json(args))"); return ToolOutput("ok")
        }
    }
    func close() async {}
}

@MainActor @Suite struct SkillTests {
    let app = SkillStep.App(name: "Pages", bundle: "x.pages")
    let store = SkillStore(FileManager.default.temporaryDirectory.appendingPathComponent("axon-skills-\(UUID().uuidString)"))
    func click(_ l: String) -> SkillStep { var s = SkillStep(.click, app: app); s.role = "Button"; s.label = l; return s }
    func type(_ t: String) -> SkillStep { var s = SkillStep(.type, app: app); s.role = "TextField"; s.label = "Name"; s.text = t; return s }
    private func rig(_ steps: [Step] = [], _ mode: Mode = .hostCurrent) -> (Engine, SkillTarget, Script) {
        let t = SkillTarget(), b = Script(steps)
        return (Engine(mode: mode, sandbox: FakeSandbox(), linux: FakeSandbox(), brain: b, settings: .temporary(), speaker: SilentSpeaker(), skills: store) { _, _ in t }, t, b)
    }
    let day = ISO8601DateFormatter().date(from: "2026-12-24T12:00:00Z")!, later = ISO8601DateFormatter().date(from: "2026-12-31T12:00:00Z")!

    @Test func theDateOfTheRecordingBecomesTheDateOfTheReplay() {
        for (text, next) in [("Report – 24 Dec", "Report – 31 Dec"), ("report-2026-12-24.pdf", "report-2026-12-31.pdf"), ("December 24, 2026", "December 31, 2026")] {
            let g = Skill.generalize(text, on: day, "en")
            #expect(g.contains("{date:") && Skill.fill(g, [:], on: later, "en") == next, "\(g)")
        }
        #expect(Skill.generalize("24 December tasks, 124 Dec", on: day, "en") == "{date:d MMMM} tasks, 124 Dec")
        #expect(Skill.fill(Skill.generalize("a {b} c", on: day, "en"), ["b": "x"], on: later, "en") == "a {b} c") // braces the person typed
    }
    @Test func documentNamesCountersAndQuotedNamesMayVary() {
        func loose(_ w: SkillStep.Window) -> SkillStep.Window { Skill.loosen(w, on: day, "en") }
        #expect(loose(.init(kind: "", title: "Budget — Edited", document: "Budget.numbers")) == .init(kind: "", title: "* — Edited"))
        #expect(loose(.init(kind: "", title: "Report 24 Dec", document: "Report 24 Dec.pages")).title == "Report {date:d MMM}")
        #expect(loose(.init(kind: "", title: "notes.txt", document: "notes.txt")).title == "*")
        #expect(loose(.init(kind: "", title: "Inbox (3)")).title == "Inbox (*)")
        #expect(loose(.init(kind: "", title: "", says: "Delete “Plan” and 3 others?")).says == "Delete * and * others?")
    }
    @Test func commands() {
        #expect(SkillCommand.parse("learn how I export weekly reports.") == .learn("export weekly reports"))
        #expect(SkillCommand.parse("Watch me export weekly reports") == .learn("export weekly reports"))
        #expect(SkillCommand.parse("list my skills") == .list && SkillCommand.parse("What have you learned?") == .list)
        #expect(SkillCommand.parse("forget how to export weekly reports") == .forget("export weekly reports"))
        for t in ["delete the file on my desktop", "remember the milk", "open Notes", "learn Spanish words with me"] { #expect(SkillCommand.parse(t) == nil, "\(t)") }
        #expect(SkillCommand.ends("Done.") && SkillCommand.ends("I'm finished") && SkillCommand.ends("stop recording") && !SkillCommand.ends("done with that, open Notes"))
    }
    @Test func skillsAreFoundByNameAndPrivateOnDisk() throws {
        try store.save(Skill(name: "Export weekly reports", steps: [click("A")]))
        #expect(store.find("export my weekly report")?.name == "Export weekly reports")
        #expect(store.find("export monthly reports") == nil && store.find("weekly reports") == nil && store.find("") == nil)
        let f = store.folder.appendingPathComponent("export-weekly-report.json").path
        #expect(try FileManager.default.attributesOfItem(atPath: f)[.posixPermissions] as? Int == 0o600)
        try store.save(Skill(name: "../../escape", steps: [click("A")]))
        #expect(FileManager.default.fileExists(atPath: store.folder.appendingPathComponent("escape.json").path))
        try? FileManager.default.removeItem(at: store.folder)
    }
    @Test func recordsShowsAndSavesOnlyAfterAYes() async throws {
        let (e, t, b) = rig()
        t.recorded = [click("Export"), type("weekly 7")]
        #expect(try await e.run("learn how I export reports").hasPrefix("Recording"))
        #expect(e.snapshot.status == .recording && e.snapshot.recording?.name == "export reports")
        #expect(try await e.run("open Notes").contains("I am recording"))
        #expect(try await e.run("done").contains("2 steps"))
        #expect(e.snapshot.draft?.steps.count == 2 && store.all().isEmpty)
        _ = try await e.run("save it")
        #expect(store.all().map(\.name) == ["export reports"] && e.snapshot.draft == nil)
        #expect(try await e.run("export reports").hasPrefix("Done: export reports, 2 steps"))
        #expect(t.calls == ["record start", "record stop", "Export", "Name=weekly 7"])
        #expect(b.seen.isEmpty) // the model was never asked
    }
    @Test func theStopShortcutEndsARecordingAndKeepsItForReview() async throws {
        let (e, t, _) = rig()
        t.recorded = [click("Export")]
        _ = try await e.run("learn how I export reports")
        await e.panic()
        #expect(t.calls == ["record start", "record stop"] && e.snapshot.draft != nil && e.snapshot.recording == nil && store.all().isEmpty)
    }
    @Test func aStepThatDoesNotFitGoesToTheModelWithWhatWasDone() async throws {
        let (e, t, b) = rig([.say("Finished it")])
        t.missing = ["Next"]
        try store.save(Skill(name: "export", steps: [click("Export"), click("Next"), click("Finish")]))
        #expect(try await e.run("export") == "Finished it")
        #expect(t.calls == ["Export"])
        let told = try #require(b.seen.first?.last?.content)
        for part in ["Finish this task: export", "1. Click “Export”", "failed: Click “Next”", "there is no Next", "1. Click “Finish”", "[1] Button \"Send\""] {
            #expect(told.contains(part), "\(part)")
        }
    }
    @Test func nothingIsPressedTwiceWhenItHadNoVisibleEffect() async throws {
        let (e, t, _) = rig([.call("click", ["id": 1])], .vmMacOS)
        t.dead = ["Send"]
        var asked: [String] = []
        e.ask = {
            asked.append($0); return false
        }
        try store.save(Skill(name: "mail it", steps: [click("Send"), click("Close")]))
        _ = try await e.run("mail it")
        #expect(t.calls == ["Send"]) // not again by the replay, and the model had to ask, in a sandbox too
        #expect(asked == ["Click \"Send\" again. The skill already did"])
    }
    @Test func theRulesAskOnEveryReplay() async throws {
        let (e, t, _) = rig()
        var asked: [String] = [], reply = true
        e.ask = {
            asked.append($0); return reply
        }
        var menu = SkillStep(.menu, app: app); menu.path = ["File", "Delete All"]
        try store.save(Skill(name: "clean", steps: [click("Send"), menu]))
        _ = try await e.run("clean")
        #expect(asked == ["Click Button \"Send\" in Pages", "Click MenuItem \"Delete All\" in Pages"] && t.calls == ["Send", "Delete All"])
        reply = false
        #expect(try await e.run("clean").hasPrefix("Stopped at step 1"))
        #expect(asked.count == 3 && t.calls.count == 2)
    }
    @Test func aBlankIsAskedForEachTime() async throws {
        let (e, t, _) = rig()
        try store.save(Skill(name: "export", steps: [type("{file name}.pdf"), type("{file name}")]))
        let run = Task { try await e.run("export") }
        while e.snapshot.question == nil { try await Task.sleep(for: .milliseconds(5)) }
        let q = try #require(e.snapshot.question)
        #expect(q.wantsText && q.text == "export: file name?")
        #expect(!e.fill("other", "x") && e.fill(q.id, "Q4"))
        _ = try await run.value
        #expect(t.calls == ["Name=Q4.pdf", "Name=Q4"])
    }
    @Test func aPasswordIsLeftToThePerson() async throws {
        let (e, t, _) = rig()
        var asked: [String] = []
        e.ask = {
            asked.append($0); return true
        }
        var p = SkillStep(.password, app: app); p.role = "SecureTextField"; p.label = "Password"
        try store.save(Skill(name: "sign in", steps: [p, click("Continue")]))
        _ = try await e.run("sign in")
        #expect(asked.count == 1 && asked[0].contains("password") && t.calls == ["Continue"])
    }
    @Test func linuxAndTheHiddenDisplayAreRefused() async throws {
        let (e, _, _) = rig([], .vmLinux)
        await #expect(throws: AxonError.self) { try await e.run("learn how I export reports") }
    }
}
