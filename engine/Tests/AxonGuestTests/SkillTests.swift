import AxonDaemonCore
import Foundation
import Testing

@testable import AxonEngine

private let g = Guest("axon-skills")

/// A model that must not be needed.
private final class Unneeded: Brain {
    var asked: [String] = []
    func chat(_ m: [Message], tools _: [Tool]) async throws -> Message { asked.append(m.last?.content ?? ""); return Message(role: "assistant", content: "The model took over.") }
    func look(_: String, _: String) async throws -> String { "" }
}

/// Records real mouse and key events that arrive over VNC, then replays them. The test app logs what truly happened.
@MainActor @Suite(.serialized, .enabled(if: guestTests), .timeLimit(.minutes(6)))
struct SkillGuestTests {
    static let store = SkillStore(FileManager.default.temporaryDirectory.appendingPathComponent("axon-guest-skills"))
    private func engine() -> (Engine, Unneeded) {
        let b = Unneeded(), e = Engine(mode: .vmMacOS, sandbox: g.box, brain: b, skills: Self.store) { _, _ in try await g.open() }
        e.onLog = { print("  \($0)") }
        return (e, b)
    }
    private func center(_ t: ToolOutput, _ label: String, _ role: String? = nil, nth: Int = 0, x: Double? = nil) throws -> [String] {
        let all = (t.structured?["elements"] as? [JSON] ?? []).filter { $0["label"] as? String == label && (role == nil || $0["role"] as? String == role) }
        guard nth < all.count, let f = all[nth]["frame"] as? [Int] else { throw AxonError("No \(label) in:\n\(t.text)") }
        return ["\(Int((Double(f[0]) + (x ?? Double(f[2]) / 2)) * 2))", "\((f[1] + f[3] / 2) * 2)"]
    }
    private func act(_ steps: [String]) async throws {
        let r = try await Programs.run(root.appendingPathComponent("menubar/.build/release/axon-vnc").path, [g.box.peekURL()!] + steps)
        if r.code != 0 { throw AxonError(r.stderr) }
    }

    @Test func a_boots() async throws {
        try? FileManager.default.removeItem(at: Self.store.folder)
        try FileManager.default.createDirectory(at: g.vm.workspace, withIntermediateDirectories: true)
        if !keep { try await g.box.destroy() }
        _ = try await g.box.start()
        try await VMInit.deploy(g.tart, g.name) // the image may hold an older daemon
        try await until("the daemon", seconds: 20) { (try? await g.connect()) != nil }
        try await g.installTestApp()
    }
    @Test func b_recordsRealInputAndReplaysIt() async throws {
        try await g.launch()
        _ = try ok(try await g.call("open_app", ["name": "axon-testapp"]))
        let (e, b) = engine(), t = try await g.tree(), today = try await g.sh("LC_ALL=en_US date '+%-d %b'").trimmed
        #expect(try await e.run("learn how I test the app").hasPrefix("Recording"))
        let wait = ["wait", "900"]
        try await act(["click"] + center(t, "Increment") + wait)
        try await act(["click"] + center(t, "Name") + ["wait", "300", "keys", "q4 rx", "wait", "100"] + wait)
        try await act(["click"] + center(t, "Secret") + ["wait", "300", "keys", "hunter2"] + wait)
        try await act(["click"] + center(t, "Agree") + wait)
        try await act(["click"] + center(t, "Send", nth: 1) + wait)
        try await act(["click"] + center(t, "Report – \(today)") + wait)
        let report = try center(t, "Report – \(today)") // its context menu opens at the pointer, with one item
        try await act(["rightclick"] + report + wait + ["shot", shots.appendingPathComponent("skill-context.png").path])
        try await act(["click", "\(Double(report[0])! + 30)", "\(Double(report[1])! + 14)"] + wait)
        try await act(["click"] + center(t, "Size") + wait + ["shot", shots.appendingPathComponent("skill-popup.png").path])
        let open = try await g.tree()
        try await act(["click"] + center(open, "Large") + wait)
        try await act(["click"] + center(open, "axon-testapp", "MenuBarItem") + wait)
        try await act(["click"] + center(try await g.tree(), "Ping") + wait)
        try await act(["click"] + center(t, "Ask") + wait)
        try await act(["click"] + center(try await g.tree(), "No") + wait)
        print(try await e.run("done"))
        let draft = try #require(e.snapshot.draft)
        for s in draft.steps { print("   ", json(s.json)) }
        let expected = ["count 1", "agree true", "send Beta", "report", "mark", "size Large", "ping", "answer no"]
        #expect(try await g.events().filter { !$0.hasPrefix("name ") && !$0.hasPrefix("secret ") && $0 != "ready" } == expected)
        #expect(!json(["s": draft.steps.map(\.json)]).contains("hunter2"))
        #expect(draft.steps.map(\.kind) == [.click, .type, .password, .click, .click, .click, .menu, .menu, .menu, .click, .click])
        #expect(draft.steps.contains { $0.label == "Report – {date:d MMM}" })
        _ = try await e.run("save it")
        var asked: [String] = []
        e.ask = {
            asked.append($0); return true
        }
        for _ in 0..<3 {
            try await g.launch()
            let said = try await e.run("test the app")
            print("  \(said)")
            #expect(said.hasPrefix("Done"))
            let now = try await g.events()
            #expect(now.filter { !$0.hasPrefix("name ") && $0 != "ready" } == expected)
            #expect(now.last { $0.hasPrefix("name ") } == "name q4 rx")
        }
        #expect(b.asked.isEmpty && asked.count == 3 && asked.allSatisfy { $0.contains("password") }) // the sandbox asks for nothing else
        await e.close()
    }
    @Test func c_aMissingButtonOrAnotherDialogGoesToTheModel() async throws {
        let (e, b) = engine()
        var s = try #require(Self.store.find("test the app"))
        s.name = "ask it"
        s.steps = Array(s.steps.suffix(2))
        s.steps[1].window?.says = "Delete everything?"
        try Self.store.save(s)
        try await g.launch()
        #expect(try await e.run("ask it") == "The model took over.")
        #expect(b.asked.last?.contains("the dialog now says") == true)
        #expect(try await !g.events().contains { $0.hasPrefix("answer") }) // nobody pressed a button there
        await e.close()
    }
    @Test func d_savesADocumentUnderANewName() async throws {
        try await g.fresh("TextEdit", "com.apple.TextEdit")
        try await g.sh(
            "rm -f ~/Documents/weekly*; defaults write com.apple.TextEdit NSShowAppCentricOpenPanelInsteadOfUntitledFile -bool false; touch /tmp/notes.txt; open -a TextEdit /tmp/notes.txt; sleep 2")
        let (e, b) = engine()
        _ = try await e.run("learn how I write the weekly note")
        let wait = ["wait", "900"]
        try await act(["chord", "cmd+n"] + wait + ["keys", "all good"] + wait + ["chord", "cmd+s"] + wait + wait)
        try await act(["chord", "cmd+a", "keys", "weekly 1"] + wait + ["shot", shots.appendingPathComponent("skill-save.png").path, "chord", "return"] + wait + wait)
        print(try await e.run("done"))
        var s = try #require(e.snapshot.draft)
        for s in s.steps { print("   ", json(s.json)) }
        #expect(try await g.sh("ls ~/Documents").contains("weekly 1"))
        let i = try #require(s.steps.lastIndex { $0.kind == .type })
        s.steps[i].text = "{file name}"
        try e.save(s)
        e.ask = {
            print("  asked: \($0)"); return true
        }
        e.askText = { _ in "weekly 2" }
        try await g.sh("pkill -x TextEdit; sleep 1; open -a TextEdit /tmp/notes.txt; sleep 2")
        let said = try await e.run("write the weekly note")
        print("  \(said) \(b.asked)")
        try await until("the second file") { try await g.sh("ls ~/Documents").contains("weekly 2") }
        #expect(said.hasPrefix("Done") && b.asked.isEmpty)
        await e.close()
    }
    private func api(_ route: String, _ body: JSON? = nil) async throws -> Data {
        Data(try await g.sh("curl -s --unix-socket ~/.axon/control.sock \(body == nil ? "" : "-X POST -d @-") http://axon\(route)", body.map(json)).utf8)
    }
    @discardableResult
    private func sees(_ what: String, _ ok: (Snapshot) -> Bool) async throws -> Snapshot {
        var last: Snapshot?
        do {
            try await until(what, seconds: 20) {
                last = try? JSONDecoder().decode(Snapshot.self, from: try await api("/status")); return last.map(ok) ?? false
            }
        } catch { throw AxonError("\(error). Last: \(String(describing: last))") }
        return last!
    }
    /// The app on its own desktop, with the Accessibility permission and no other.
    @Test func e_theAppRecordsShowsTheStepsAndReplays() async throws {
        _ = try await Programs.run("rm", ["-rf", g.vm.workspace.appendingPathComponent("Axon.app").path])
        let r = try await Programs.run("cp", ["-Rc", root.appendingPathComponent("menubar/dist/Axon.app").path, g.vm.workspace.path])
        try #require(r.code == 0, "\(r.stderr)")
        try await g.sh(
            "pkill -x Axon; pkill -x TextEdit; sudo rm -rf /Applications/Axon.app ~/.axon/skills; cp -R '/Volumes/My Shared Files/workspace/Axon.app' /Applications/ && defaults write dev.axon.app Listen -bool false"
        )
        try await g.sh("bash", VMInit.grant("dev.axon.app", services: ["Accessibility"]))
        try await g.sh("open /Applications/Axon.app")
        try await sees("the app running") { $0.status == .idle }
        try await g.launch()
        _ = try ok(try await g.call("open_app", ["name": "axon-testapp"]))
        let t = try await g.tree()
        _ = try await api("/task", ["text": "learn how I count"])
        try await sees("a recording") { $0.status == .recording }
        try await act(
            ["click"] + center(t, "Increment") + ["wait", "900", "click"] + center(t, "Name") + [
                "wait", "300", "keys", "abc", "wait", "900", "shot", shots.appendingPathComponent("skill-recording.png").path,
            ])
        try await sees("two steps") { ($0.recording?.steps ?? 0) >= 2 }
        _ = try await api("/task", ["text": "done"])
        let d = try #require(try await sees("the steps to check") { $0.draft != nil }.draft)
        #expect(d.steps.map(\.kind) == [.click, .type])
        try await act(["wait", "900", "shot", shots.appendingPathComponent("skill-review.png").path])
        _ = try await api("/task", ["text": "save it"])
        try await sees("it saved") { $0.draft == nil && $0.status == .idle }
        try await g.launch()
        _ = try await api("/task", ["text": "count"])
        print("  \(try await sees("the replay") { $0.last.hasPrefix("Done") }.last)")
        #expect(try await g.events().contains("count 1"))
        #expect(try await g.events().last == "name abc")
        #expect(try await g.sh("stat -f %Lp ~/.axon/skills/count.json").trimmed == "600")
    }
    @Test func z_cleansUp() async throws {
        try? FileManager.default.removeItem(at: Self.store.folder)
        try await g.close()
    }
}
