import CoreGraphics
import Foundation
import Testing

@testable import AxonEngine

/// Stands in for the Mac's windows and remembers what Linux asked for.
@MainActor private final class Seen: XpraWindows {
    struct Window { var frame: CGRect, title = "", popup: Bool, info: [String: Any], updates = 0 }
    var all: [Int: Window] = [:], clipboard = "", why = "", raised: [Int] = []
    var client: XpraClient!
    func open(_ id: Int, _ frame: CGRect, _ info: [String: Any], popup: Bool) -> CGRect? {
        all[id] = Window(frame: popup ? frame : CGRect(origin: CGPoint(x: 100, y: 80), size: frame.size), title: info["title"] as? String ?? "", popup: popup, info: info)
        return popup ? nil : all[id]!.frame
    }
    func update(_ id: Int, _ info: [String: Any]) { if let t = info["title"] as? String { all[id]?.title = t }; all[id]?.info.merge(info) { $1 } }
    func draw(_ id: Int, _ picture: CGImage, _ at: CGRect) { if picture.width == Int(at.width), picture.height == Int(at.height) { all[id]?.updates += 1 } }
    func move(_ id: Int, _ frame: CGRect) { all[id]?.frame = frame }
    func resize(_ id: Int, _ size: CGSize) { all[id]?.frame.size = size }
    func raise(_ id: Int) { raised.append(id) }
    func drag(_ id: Int, _ direction: Int) {}
    func close(_ id: Int) { all[id] = nil }
    func copied(_ text: String) { clipboard = text }
    func ended(_ why: String) { self.why = why; all = [:] }
    func find(_ title: String) -> (id: Int, w: Window)? { all.first { $0.value.title.contains(title) }.map { ($0.key, $0.value) } }
}
@MainActor private var seen = Seen()
private let box = LinuxSandbox(base: nil, session: "axon-linux-test", workspace: Config.state.appendingPathComponent("axon-linux-test-workspace"))
@MainActor private var tools: ToolClient!

/// The Linux sandbox: its tools, its windows over the Xpra protocol, and a real model using it.
@MainActor @Suite(.serialized, .enabled(if: guestTests), .timeLimit(.minutes(6)))
struct LinuxTests {
    func sh(_ c: String) async throws -> String { try ok(try await tools.call("run_shell", ["cmd": c])).text }
    func call(_ t: String, _ a: JSON = [:]) async throws -> ToolOutput { try ok(try await tools.call(t, a)) }
    /// Types through the window protocol, like a person at the Mac.
    func press(_ w: Int, _ name: String, _ mods: [String] = [], _ text: String = "") {
        for down in [true, false] { seen.client.key(w, name, code: 1, down: down, modifiers: mods, text: text) }
    }
    func click(_ w: Int, _ at: CGPoint) {
        let o = seen.all[w]!.frame.origin, p = CGPoint(x: o.x + at.x, y: o.y + at.y)
        seen.client.pointer(w, at: p, in: at)
        for down in [true, false] { seen.client.button(w, 1, down: down, at: p, in: at, modifiers: []) }
    }

    @Test func a_boots() async throws {
        if !keep { try await box.destroy() }
        box.windows = seen; box.onAttach = { seen.client = $0 }
        let t = Date()
        tools = try await box.connect()
        print("linux: \(Int(-t.timeIntervalSinceNow * 1000)) ms from nothing to a connected desktop")
        #expect(try await sh("uname -s; whoami").contains("Linux"))
    }
    @Test func shellSharesTheWorkspaceAndReportsFailures() async throws {
        _ = try await sh("echo from-linux > /mnt/shared/workspace/proof")
        #expect(try String(contentsOf: box.workspace.appendingPathComponent("proof"), encoding: .utf8).contains("from-linux"))
        #expect(try await box.sharedFiles().contains("proof"))
        #expect(try await tools.call("run_shell", ["cmd": "exit 3"]).text.contains("3"))
    }
    @Test func theCalculatorOpensAsOneWindowAndCalculates() async throws {
        _ = try await call("open_app", ["name": "Calculator"])
        try await until("its window") { seen.find("Calculator").map { $0.w.updates > 0 } ?? false }
        var t = try await call("get_ui_tree")
        for k in ["7", "8"] { _ = try await call("click", ["id": try id(t, k, "Button")]) }
        t = try await call("get_ui_tree")
        #expect(t.text.contains("78"), "\(t.text)")
        let image = try #require(try await call("screenshot").images.first)
        try #require(Data(base64Encoded: image)).write(to: shots.appendingPathComponent("linux-calculator.png"))
    }
    @Test func keysFromTheMacReachTheFocusedWindow() async throws {
        _ = try await call("open_app", ["name": "Text Editor"])
        try await until("its window") { seen.find("Text Editor") != nil }
        let w = seen.find("Text Editor")!.id
        seen.client.focus(w)
        click(w, CGPoint(x: 400, y: 400))
        try await pause(0.4)
        for (n, m, s) in [("H", ["shift"], "H"), ("i", [], "i"), ("exclam", ["shift"], "!"), ("space", [], " "), ("U0444", [], "ф"), ("U10D0", [], "ა")] { press(w, n, m, s); try await pause(0.05) }
        try await until("the text") { try await call("get_ui_tree").text.contains("Hi! фა") }
    }
    @Test func theClipboardGoesBothWays() async throws {
        let w = try #require(seen.find("Text Editor")).id
        press(w, "a", ["control"]); press(w, "c", ["control"])
        try await until("the copied text") { seen.clipboard.contains("Hi! ф") }
        seen.client.copy("from the Mac ☕️")
        try await pause(0.3)
        press(w, "a", ["control"]); press(w, "v", ["control"])
        try await until("the pasted text") { try await call("get_ui_tree").text.contains("from the Mac ☕️") }
    }
    @Test func resizingAWindowResizesTheLinuxApp() async throws {
        let (w, old) = try #require(seen.find("Text Editor"))
        let before = old.updates
        var f = old.frame; f.size = CGSize(width: 1500, height: 1100)
        seen.all[w]!.frame = f
        seen.client.configure(w, f)
        try await until("the new size") { try await sh("xwininfo -display :100 -root -tree | grep -i 'text editor'").contains("1500x1100") }
        try await until("a new picture") { (seen.all[w]?.updates ?? 0) > before }
    }
    @Test func theConnectionSurvivesMinutesOfMouseMovement() async throws {
        let (id, w) = try #require(seen.all.first { !$0.value.popup }.map { ($0.key, $0.value) })
        for i in 0..<1500 {
            let p = CGPoint(x: 100 + i % 300, y: 200 + i % 200)
            seen.client.pointer(id, at: CGPoint(x: w.frame.minX + p.x, y: w.frame.minY + p.y), in: p)
            try await Task.sleep(for: .milliseconds(3))
        }
        try await Task.sleep(for: .milliseconds(500))
        #expect(seen.why == "" && seen.all[id] != nil)
        // The agent's own link has to last as well.
        for _ in 0..<250 { _ = try await call("get_ui_tree") }
    }
    @Test func menusOpenAsTheirOwnWindows() async throws {
        let t = try await call("get_ui_tree"), before = seen.all.values.filter(\.popup).count
        _ = try await call("click", ["id": try id(t, "Main menu")])
        try await until("the menu") { seen.all.values.filter(\.popup).count > before }
        press(seen.find("Text Editor")!.id, "Escape")
        try await until("the menu closing") { seen.all.values.filter(\.popup).count == before }
    }
    @Test func closingAWindowClosesTheApp() async throws {
        seen.client.requestClose(try #require(seen.find("Calculator")).id)
        try await until("the window closing") { seen.find("Calculator") == nil }
    }
    @Test func aBrowserOpensUnderAnyName() async throws {
        let start = Date(), apps = try await call("list_apps").text
        print("linux apps in \(Int(-start.timeIntervalSinceNow * 1000)) ms:\n\(apps)")
        let browser = try #require(apps.match("Default browser: (.+)")?[1])
        #expect(apps.contains("Calculator") && !apps.contains("Portal"))
        for said in ["browser", "Firefox", browser] {
            let t = Date(), answer = try await call("open_app", ["name": said]).text
            print("linux: \(said) in \(Int(-t.timeIntervalSinceNow * 1000)) ms: \(answer)")
            #expect(answer.contains("\(browser) is open"))
        }
        #expect(try await call("open_app", ["name": "the browser", "url": "example.com"]).text.contains("It is opening https://example.com"))
        try await until("the page", seconds: 40) { try await call("get_ui_tree").text.contains("example.com") }
        #expect(try await tools.call("open_app", ["name": "No Such App 123"]).isError)
    }
    @Test func aRealModelUsesTheLinuxDesktop() async throws {
        let e = Engine(mode: .vmLinux, sandbox: box, linux: box)
        e.onLog = { print("  linux: \($0)") }
        let a = Int.random(in: 12...98), b = Int.random(in: 3...9), t = Date()
        let said = try await e.run("Use the Calculator app to work out \(a) times \(b) and tell me the result.")
        print("linux task: \(Int(-t.timeIntervalSinceNow)) s: \(said)")
        #expect(said.contains("\(a * b)"))
        tools = try await box.connect()
        _ = try await call("open_app", ["name": "Calculator"])
        #expect(try await call("get_ui_tree").text.has("\\b\(a * b)\\b"))
    }
    @Test func y_stoppingKeepsFilesAndResetWipesThem() async throws {
        _ = try await sh("echo kept > ~/kept && sync")
        await tools.close()
        try await box.suspend()
        #expect(await !box.running() && seen.all.isEmpty)
        tools = try await box.connect()
        #expect(try await sh("cat ~/kept").contains("kept"))
        await tools.close()
        try await box.reset()
        tools = try await box.connect()
        #expect(try await sh("ls ~/kept 2>/dev/null || echo gone").contains("gone"))
    }
    @Test func z_cleansUp() async throws {
        await tools.close()
        if !keep { try await box.destroy() }
    }
}
