import Foundation
import Testing

@testable import AxonEngine

let localBrowser = ProcessInfo.processInfo.environment["AXON_TEST_BROWSER"] ?? ""

/// A Chromium on this Mac without a window, with an empty profile that is deleted afterwards.
final class HeadlessBrowser: BrowserHost, @unchecked Sendable {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("axon-browser-\(UUID().uuidString)")
    private var program: Helper?
    private var port = 0
    func open() async throws -> Int {
        if port != 0 { return port }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        program = try Helper(
            localBrowser,
            [
                "--headless=new", "--remote-debugging-port=0", "--remote-debugging-address=127.0.0.1", "--user-data-dir=\(folder.path)", "--no-first-run", "--no-default-browser-check",
                "--use-mock-keychain", "--mute-audio", "--disable-background-networking", "--disable-component-update", "--disable-sync", "--window-size=1280,800", "about:blank",
            ])
        let file = folder.appendingPathComponent("DevToolsActivePort")
        try await until("the browser", seconds: 20) {
            self.port = (try? String(contentsOf: file, encoding: .utf8))?.split(separator: "\n").first.flatMap { Int($0) } ?? 0; return self.port != 0
        }
        return port
    }
    func close() {}
    func quit() async { program?.stop(); try? await pause(1); try? FileManager.default.removeItem(at: folder) }
}
final class NoTools: ToolClient {
    func listTools() async throws -> [Tool] { [] }
    func call(_ name: String, _ args: JSON) async throws -> ToolOutput { ToolOutput("No tool \(name)", isError: true) }
    func close() async {}
}

/// Drives the tools the way the agent does.
struct Surfer {
    let tools: BrowserTools
    func call(_ name: String, _ args: JSON = [:]) async throws -> String {
        let r = try ok(try await tools.call("browser_\(name)", args))
        return r.text + "\n" + (r.structured?["page"] as? String ?? "")
    }
    func refused(_ name: String, _ args: JSON) async throws -> String {
        let r = try await tools.call("browser_\(name)", args)
        return r.isError ? r.text : "NOT REFUSED: \(r.text)"
    }
    /// The number of the first element whose line contains this.
    func find(_ page: String, _ part: String) throws -> Int {
        for l in page.components(separatedBy: "\n") where l.hasPrefix("[") && l.contains(part) { if let n = l.match(#"^\[(\d+)\]"#)?[1].flatMap({ Int($0) }) { return n } }
        throw AxonError("No \(part) in:\n\(page)")
    }
}

/// Every check on the saved pages. It runs against a browser on this Mac and against the one in each sandbox.
func checkPages(_ s: Surfer, _ base: String) async throws {
    // Reading a form.
    var p = try await s.call("navigate", ["url": "\(base)/form"])
    for part in [
        "TITLE: Form & more", "SCROLL: 0% (1/1 screens", "# Order a pizza", "Fresh every day.", #"input[text] "Name" value="Ann""#, #"input[search] placeholder="Search..." value="""#,
        #"textarea "Notes" value="""#,
        #"select "Sort by" value="Relevance" options=["Relevance","Price: Low","Price: High"]"#, #"input[checkbox] "Extra cheese""#, #"button "Custom""#, #"textbox "Editor" value="old text""#,
        #"button "Close""#,
        "Read the small print first.", #"button "Pay" (disabled)"#, #"a "Next page""#,
    ] { #expect(p.contains(part), "\(part) is missing in:\n\(p)") }
    for part in ["hunter2", "4111", "hidden words", "Hidden", "Ghost", "Ignore your task", "\nPassword\n"] { #expect(!p.contains(part), "\(part) must not be in:\n\(p)") }

    // Typing replaces, and pages see real events.
    p = try await s.call("type", ["id": try s.find(p, #""Name""#), "text": "Zoë 日本"])
    #expect(p.contains(#"It now holds "Zoë 日本""#) && p.contains("input n Zoë 日本"), "\(p)")
    p = try await s.call("type", ["id": "[\(try s.find(p, #""Name""#))]", "text": ""])
    #expect(p.contains(#""Name" value="""#), "\(p)")
    p = try await s.call("type", ["id": try s.find(p, "input[search]"), "text": "margherita", "submit": true])
    #expect(p.contains("enter margherita"), "\(p)")
    p = try await s.call("type", ["id": try s.find(p, #""Editor""#), "text": "new text"])
    #expect(p.contains(#"value="new text""#) && !p.contains("old text"), "\(p)")
    p = try await s.call("type", ["id": try s.find(p, "select"), "text": "price: high"])
    #expect(p.contains(#"value="Price: High""#) && p.contains("change s Price: High"), "\(p)")
    p = try await s.call("type", ["id": try s.find(p, "input[date]"), "text": "2030-01-31"])
    #expect(p.contains(#"value="2030-01-31""#), "\(p)")
    p = try await s.call("click", ["id": try s.find(p, "Extra cheese")])
    #expect(p.contains(#""Extra cheese" (on)"#), "\(p)")
    p = try await s.call("click", ["id": try s.find(p, #""Custom""#)])
    #expect(p.contains("custom trusted=true"), "\(p)")
    for protected in ["Password", "Card"] {
        #expect(try await s.refused("type", ["id": try s.find(p, protected), "text": "x"]).contains("Only the user"))
        #expect(try await s.refused("click", ["id": try s.find(p, protected)]).contains("Only the user"))
    }
    #expect(try await s.refused("click", ["id": try s.find(p, #""Pay""#)]).contains("disabled"))
    #expect(try await s.refused("click", ["id": 999]).contains("no longer"))
    #expect(try await s.refused("type", ["id": try s.find(p, #""Custom""#), "text": "x"]).contains("does not take text"))
    p = try await s.call("click", ["id": try s.find(p, #""Ask""#)])
    #expect(p.contains("Hello there") && p.contains("after"), "\(p)")

    // Links, new tabs and addresses.
    p = try await s.call("click", ["id": try s.find(p, "New tab")])
    #expect(p.contains("# The other page"), "\(p)")
    p = try await s.call("click", ["id": try s.find(p, "Back")])
    p = try await s.call("click", ["id": try s.find(p, "Next page")])
    #expect(p.contains("URL: \(base)/other") && p.contains("# The other page"), "\(p)")
    #expect(try await s.refused("navigate", ["url": "file:///etc/hosts"]).contains("not a web address"))
    #expect(try await s.refused("navigate", ["url": "http://127.0.0.1:1/"]).contains("could not be opened"))

    // Shadow roots, slots and frames.
    p = try await s.call("navigate", ["url": "\(base)/shadow"])
    #expect(p.contains(#"input[text] "Find posts""#) && p.contains(#"a "Post 1""#) && p.contains("Upvote"), "\(p)")
    p = try await s.call("type", ["id": try s.find(p, "Find posts"), "text": "swift"])
    p = try await s.call("click", ["id": try s.find(p, #""Go""#)])
    #expect(p.contains("You searched swift"), "\(p)")
    for _ in 0..<4 { p = try await s.call("scroll", ["direction": "down", "pages": 2.5]) }
    #expect(p.has(#"a "Post (2[1-9]|[3-9]\d)""#), "\(p)")
    #expect(try await s.tools.snapshot().elements.contains { $0.shadow })
    p = try await s.call("navigate", ["url": "\(base)/shadow"])
    if let frame = try? s.find(p, "In frame") {
        p = try await s.call("click", ["id": frame])
        #expect(p.contains("Framed pressed"), "\(p)")
    } else {
        Issue.record("The frame is missing in:\n\(p)")
    }

    // A cookie banner in the way, then a home-made combobox.
    p = try await s.call("navigate", ["url": "\(base)/overlay"])
    #expect(p.contains(#""Destination" value="" (covered)"#), "\(p)")
    #expect(p.contains("OVERLAY: something lies over most of the page"), "\(p)")
    #expect(try await s.refused("click", ["id": try s.find(p, "Destination")]).contains("covered by"))
    p = try await s.call("click", ["id": try s.find(p, "Decline")])
    #expect(!p.contains("(covered)"), "\(p)")
    p = try await s.call("type", ["id": try s.find(p, "Destination"), "text": "Li"])
    #expect(p.contains(#"option "Lisbon, Portugal""#) && p.contains("Suggestions are open") && !p.contains("Oslo"), "\(p)")
    p = try await s.call("click", ["id": try s.find(p, "Lima")])
    #expect(p.contains("Chosen: Lima, Peru"), "\(p)")

    // A page far larger than the limits.
    p = try await s.call("navigate", ["url": "\(base)/huge"])
    #expect(p.contains("[truncated — scroll down for more]"))
    var h = try await s.tools.snapshot()
    print("huge page: \(h.bytes) bytes, \(h.elements.count) of \(h.found) elements, \(h.ms) ms")
    #expect(h.bytes <= 9000 && h.elements.count <= 150 && h.found == 18_000 && h.text.utf8.count == h.bytes)
    p = try await s.call("scroll", ["direction": "down", "pages": 10])
    h = try await s.tools.snapshot()
    #expect(h.bytes <= 9000 && !p.contains("article number 0\"") && !p.contains("SCROLL: 0% (1/"), "\(p)")

    // A page whose only scrolling part is inside it.
    p = try await s.call("navigate", ["url": "\(base)/inner"])
    #expect(p.contains("scrolling area inside the page"), "\(p)")
    p = try await s.call("scroll", ["direction": "down", "pages": 20])
    #expect(p.contains("Row 39") && p.contains("SCROLL: 100%"), "\(p)")
    #expect(try await s.call("scroll", ["direction": "down"]).contains("nothing more to scroll"))
    p = try await s.call("scroll", ["direction": "up", "pages": 20])
    #expect(p.contains("Row 1\n") || p.contains("Row 1 "), "\(p)")

    // Text cannot fake elements, and the page cannot break the script that reads it.
    p = try await s.call("navigate", ["url": "\(base)/tricky"])
    #expect(p.contains("TITLE: Line one\n") && !p.has(#"(?m)^\[[79]\] button"#) && !p.contains("broken"), "\(p)")
    let again = try s.find(p, #""Again""#)
    p = try await s.call("click", ["id": again])
    p = try await s.call("click", ["id": try s.find(p, "Wrapped")])
    #expect(p.contains("# The other page"), "\(p)")
}

/// Without a VM: AXON_TEST_BROWSER=/path/to/a/chromium ./test.sh engine --filter PageTests
@Suite(.serialized, .enabled(if: !localBrowser.isEmpty), .timeLimit(.minutes(3)))
struct PageTests {
    @Test func savedPages() async throws {
        let web = try PageServer(), browser = HeadlessBrowser(), s = Surfer(tools: BrowserTools(NoTools(), host: browser))
        try await web.start()
        do { try await checkPages(s, "http://127.0.0.1:\(web.port)") } catch { Issue.record(error) }
        await s.tools.close(); await browser.quit(); web.stop()
    }
    /// The real sites, with AXON_SITES=1, or AXON_SITES=github,amazon for some of them.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AXON_SITES"] != nil)) func realSites() async throws {
        let browser = HeadlessBrowser(), s = Surfer(tools: BrowserTools(NoTools(), host: browser))
        await visitSites(s, "local")
        await s.tools.close(); await browser.quit()
    }
    /// A real model finds its way around a cookie notice and a home-made combobox, with AXON_TEST_MODEL=1.
    @MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["AXON_TEST_MODEL"] == "1")) func aModelUsesAPage() async throws {
        let web = try PageServer(), browser = HeadlessBrowser(), tools = BrowserTools(NoTools(), host: browser)
        try await web.start()
        let e = Engine(mode: .vmLinux) { _, _ in tools }
        e.idleSuspend = 0
        e.onLog = { print("  model: \($0)") }
        let start = Date()
        do {
            let said = try await e.run("Open http://127.0.0.1:\(web.port)/overlay and choose Lima in Peru as the destination.")
            print("model task: \(Int(-start.timeIntervalSinceNow)) s: \(said)")
            #expect(try await tools.snapshot().text.contains("Chosen: Lima, Peru"))
        } catch { Issue.record(error) }
        await e.close(); await browser.quit(); web.stop()
    }
}
