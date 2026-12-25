import AxonDaemonCore
import Foundation
import Testing

@testable import AxonEngine

@MainActor
struct TraceTests {
    final class Switch: @unchecked Sendable { var on = true }
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("axon-traces-\(UUID().uuidString)"), power = Switch()
    var store: TraceStore { TraceStore(folder, isOn: { [power] in power.on }) }

    /// Has a password field with the id 3.
    final class Form: ToolClient {
        var app: JSON = ["name": "Notes", "bundle_id": "com.apple.Notes"], during: () -> Void = {}
        func listTools() async throws -> [Tool] { ["get_ui_tree", "click", "type"].map { Tool(name: $0, description: "", schema: [:]) } }
        func call(_ name: String, _ args: JSON) async throws -> ToolOutput {
            if name != "get_ui_tree" { during() }
            return name == "frontmost_app"
                ? ToolOutput("", structured: app)
                : ToolOutput(
                    name == "get_ui_tree" ? "the screen" : "ok",
                    structured: ["app": app, "elements": [["id": 2, "role": "Button", "label": "Bold"], ["id": 3, "role": "SecureTextField", "label": "Password"]] as [JSON]])
        }
        func close() async {}
    }
    @discardableResult
    func run(_ text: String, _ steps: [Step], _ form: Form = Form()) async throws -> [Trace.Step] {
        let e = Engine(sandbox: FakeSandbox(), linux: FakeSandbox(), brain: Script(steps)) { _, _ in form }
        e.ask = { _ in true }
        e.traces = store
        _ = try await e.run(text)
        return try store.list().first.flatMap { try store.load($0.id) }?.steps ?? []
    }
    func clean() { try? FileManager.default.removeItem(at: folder) }

    @Test func aRequestIsRecordedFromStartToEnd() async throws {
        defer { clean() }
        let s = try await run("make it bold", [.call("get_ui_tree", [:]), .call("click", ["id": 2]), .say("It is bold.")])
        #expect(s.map(\.kind) == [.request, .route, .action, .screen, .action, .screen, .result, .end] || s.map(\.kind) == [.request, .route, .action, .screen, .action, .result, .screen, .end])
        #expect(s.first?.text == "make it bold" && s.last?.title == "Done" && s.last?.text == "It is bold.")
        #expect(s.contains { $0.title == "click Button \"Bold\" in Notes" })
        #expect(try store.list().first?.end?.title == "Done")
        let mode = { (p: String) in try FileManager.default.attributesOfItem(atPath: p)[.posixPermissions] as? Int }
        #expect(try mode(folder.path) == 0o700)
        for f in try FileManager.default.contentsOfDirectory(atPath: folder.path) { #expect(try mode(folder.path + "/" + f) == 0o600) }
    }
    @Test func nothingIsRecordedWhileItIsOff() async throws {
        defer { clean() }
        power.on = false
        try await run("a secret plan", [.call("click", ["id": 2])])
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        // Not even the text of a step is put together.
        power.on = true
        let r = Recorder(store)
        var built = 0
        func text() -> String { built += 1; return "x" }
        Trace.$current.withValue(r) {
            Trace.note(.code, text()); #expect(built == 1)
            power.on = false
            Trace.note(.code, text(), text()); #expect(built == 1)
        }
        Trace.note(.code, text()); #expect(built == 1) // no request
    }
    @Test func switchingItOffDuringARequestThrowsItsRecordAway() async throws {
        defer { clean() }
        let form = Form()
        form.during = { [power] in power.on = false }
        try await run("go", [.call("click", ["id": 2]), .say("later")], form)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        let r = Recorder(store)
        power.on = true
        r.add(.request, "x", "x", nil)
        power.on = false; _ = r.on; power.on = true // off and on again
        await r.finish()
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }
    @Test func nothingIsOnTheDiskBeforeTheEnd() async throws {
        defer { clean() }
        let form = Form(), folder = folder
        var early = false
        form.during = { early = early || FileManager.default.fileExists(atPath: folder.path) }
        #expect(try await run("sign in with hunter22", [.call("get_ui_tree", [:]), .call("type", ["id": 3, "text": "hunter22"])], form).count > 4)
        #expect(!early)
    }
    @Test func aTypedPasswordIsTakenOutEverywhere() async throws {
        defer { clean() }
        let word = "h\"unter/2"
        try await run("sign in with \(word)", [.call("get_ui_tree", [:]), .call("type", ["id": 3, "text": word]), .say("Typed \(word).")])
        try await run("the password is swordfish9 and the key sk-abcdefghijklmnop", [.say("ok")])
        for t in try store.list() {
            let all = try #require(try store.load(t.id)).plain
            #expect(all.contains("•••") && !all.contains("unter/2") && !all.contains("unter\\/2") && !all.contains("swordfish9") && !all.contains("sk-abc"))
        }
        for w in ["unter/2", "swordfish9", "sk-abc"] { #expect(try !onDisk(w)) }
    }
    /// Whether any file in the folder contains the text.
    func onDisk(_ text: String) throws -> Bool {
        try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).contains { try Data(contentsOf: $0).range(of: Data(text.utf8)) != nil }
    }
    @Test func aPasswordManagerCoversTheRest() async throws {
        defer { clean() }
        let form = Form()
        form.app = ["name": "1Password", "bundle_id": "com.1password.1password"]
        let s = try await run("go", [.call("get_ui_tree", [:]), .say("It is swordfish.")], form)
        #expect(s.count > 3 && !s.contains { $0.text.contains("the screen") || $0.text.contains("swordfish") })
    }
    func step(_ text: String) -> Trace.Step { .init(kind: .screen, title: "", text: text, at: 0, took: nil) }
    @Test func oldAndLargeOnesGo() throws {
        defer { clean() }
        let s = TraceStore(folder, days: 1, bytes: 250, isOn: { true }), text = String(repeating: "A", count: 100)
        for age in [90_000.0, 3, 2, 1] { try s.save([step(text + "\(Int(age))")], Date(timeIntervalSinceNow: -age)) }
        #expect(try s.list().map(\.steps[0].text) == [text + "1", text + "2"])
        // Without a new request, the old ones go too.
        try TraceStore(folder, days: 1.5 / 86400, isOn: { true }).prune()
        #expect(try s.list().map(\.steps[0].text) == [text + "1"])
        try s.deleteAll()
        #expect(try s.list().isEmpty)
    }
    @Test func whatIsDeletedIsGoneFromTheDisk() throws {
        defer { clean() }
        let s = store
        // Small and large steps, so that pages are shared, split and joined.
        for i in 0..<60 { try s.save((0..<8).map { step("mark-\(i)-\($0)." + String(repeating: "x\($0)", count: [3, 40, 700, 9000][$0 % 4])) }, Date(timeIntervalSinceNow: Double(i))) }
        let ids = try s.list().map(\.id)
        #expect(ids.count == 60)
        #expect(try onDisk("mark-7-3."))
        let size = try Data(contentsOf: s.file).count
        for (n, id) in ids.enumerated() where n % 3 != 0 { try s.delete(id) }
        // The list is newest first.
        for (n, _) in ids.enumerated() { for k in 0..<8 { #expect(try onDisk("mark-\(59 - n)-\(k).") == (n % 3 == 0)) } }
        #expect(try Data(contentsOf: s.file).count < size / 2)
        #expect(try s.load(ids[0])?.steps.count == 8)
        try s.deleteAll()
        #expect(try !onDisk("mark-"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["requests.sqlite"])
    }
    @Test func aDamagedDatabaseCanBeDeleted() throws {
        defer { clean() }
        try store.save([step("x")], Date())
        try Data(repeating: 65, count: 5000).write(to: store.file)
        #expect(throws: Database.Failure.self) { try store.list() }
        try store.deleteAll()
        #expect(try store.list().isEmpty)
        try store.save([step("x")], Date())
        #expect(try store.list().count == 1)
    }
    @Test func severalCanWriteAtOnce() async throws {
        defer { clean() }
        // Each has its own store, like the app and the command line tool.
        try await withThrowingTaskGroup(of: Void.self) { g in
            for i in 0..<20 { g.addTask { [folder] in try TraceStore(folder, isOn: { true }).save([.init(kind: .request, title: "", text: "\(i)", at: 0, took: nil)], Date()) } }
            try await g.waitForAll()
        }
        #expect(try store.list().count == 20)
    }
    @Test func recordingCostsNextToNothing() async throws {
        defer { clean() }
        let r = Recorder(store), tree = String(repeating: "[1] Button \"Save\"\n", count: 1000),
            t = ContinuousClock().measure { Trace.$current.withValue(r) { for _ in 0..<50 { Trace.note(.screen, "Notes", tree) } } }
        try await Task.sleep(for: .seconds(1)) // a real request takes seconds between two screens
        let w = await ContinuousClock().measure { await r.finish() }
        print("TRACE \(t / 50) for each step, \(w) at the end")
        #expect(t / 50 < .milliseconds(5))
    }
}
