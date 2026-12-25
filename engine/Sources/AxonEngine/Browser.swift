import Foundation

/// What a page looks like to the model.
struct PageSnapshot: Decodable {
    struct Item: Decodable { let id: Int, role: String, label: String, shadow: Bool }
    let text: String, ms: Double, bytes: Int, truncated: Bool, found: Int, elements: [Item]
}

/// Reads and operates web pages through the browser's debugging port.
actor Browser {
    private let host: BrowserHost
    private var client: CDPClient?, activity = PageActivity(), target = "", known: Set<String> = []
    private var world: Int?, worldGeneration = -1
    init(_ host: BrowserHost) { self.host = host }

    private static let web: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.connectionProxyDictionary = [:]
        return URLSession(configuration: c)
    }()
    static func http(_ port: Int, _ path: String, method: String = "GET", timeout: Double = 10) async throws -> Data {
        var r = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!, timeoutInterval: timeout)
        r.httpMethod = method
        let (d, reply) = try await web.data(for: r)
        guard (reply as? HTTPURLResponse)?.statusCode == 200 else { throw AxonError("The browser did not answer \(path).") }
        return d
    }

    // MARK: Tabs

    private func pages(_ port: Int) async throws -> [CDPTarget] { try JSONDecoder().decode([CDPTarget].self, from: try await Self.http(port, "/json/list")).filter(\.isPage) }

    /// The tab to work in: a new one if one has opened, else the same as before, else the one used last.
    static func pick(_ pages: [CDPTarget], current: String, known: Set<String>) -> CDPTarget? {
        if !known.isEmpty, let new = pages.first(where: { !known.contains($0.id) }) { return new }
        return pages.first { $0.id == current } ?? pages.first
    }
    private func page() async throws -> CDPClient {
        let port = try await host.open()
        var all = try await pages(port)
        if all.isEmpty { _ = try await Self.http(port, "/json/new?about:blank", method: "PUT"); all = try await pages(port) }
        guard let t = Self.pick(all, current: target, known: known) else { throw AxonError("The browser has no open tab.") }
        known = Set(all.map(\.id))
        if t.id == target, let client, client.isOpen { return client }
        guard let path = t.webSocketDebuggerUrl.flatMap(URL.init(string:))?.path, let url = URL(string: "ws://127.0.0.1:\(port)\(path)") else {
            throw AxonError("Another program is debugging this tab.")
        }
        client?.close()
        let a = PageActivity(), hold = Hold()
        let c = CDPClient(WebSocket(url)) { method, params in
            a.event(method, params)
            // A dialog stops the whole page until someone answers. Only a plain message is accepted, and leaving a page.
            if method == "Page.javascriptDialogOpening" {
                let yes = ["alert", "beforeunload"].contains(params["type"] as? String)
                Task { try? await hold.client?.send(method: "Page.handleJavaScriptDialog", params: ["accept": yes]) }
            }
        }
        hold.client = c
        client = c; activity = a; target = t.id; world = nil
        try await c.send(method: "Page.enable")
        a.main(((try await c.ask("Page.getFrameTree")["frameTree"] as? JSON)?["frame"] as? JSON)?["id"] as? String ?? "")
        try await c.send(method: "Network.enable")
        // The window need not be in front for the page to behave as if it were.
        _ = try? await c.send(method: "Emulation.setFocusEmulationEnabled", params: ["enabled": true])
        return c
    }
    private final class Hold: @unchecked Sendable { weak var client: CDPClient? }

    // MARK: Scripts

    private static let script = String(decoding: PackageResources.distill_js, as: UTF8.self)

    /// Runs one expression next to distill.js, out of reach of the page's own scripts.
    private func evaluate(_ c: CDPClient, _ expression: String, fresh: Bool = false) async throws -> Any? {
        for attempt in 0... {
            do {
                if world == nil || worldGeneration != activity.generation {
                    if !fresh, attempt == 0, world != nil { throw AxonError("The page has changed. Use browser_snapshot to see it.") }
                    let generation = activity.generation
                    let frame = ((try await c.ask("Page.getFrameTree")["frameTree"] as? JSON)?["frame"] as? JSON)?["id"] as? String ?? ""
                    world = try await c.ask("Page.createIsolatedWorld", ["frameId": frame, "worldName": "axon"])["executionContextId"] as? Int
                    worldGeneration = generation
                    _ = try await run(c, Self.script)
                }
                return try await run(c, expression)
            } catch let e as CDPError where attempt < 4 {
                // The page went on to another document in the middle of this.
                guard e.message.has("(?i)context|navigat|frame") else { throw e }
                world = nil
                if !fresh { throw AxonError("The page has changed. Use browser_snapshot to see it.") }
                try await Task.sleep(for: .milliseconds(150))
            }
        }
        return nil
    }
    private func run(_ c: CDPClient, _ expression: String) async throws -> Any? {
        var p: JSON = ["expression": expression, "returnByValue": true, "awaitPromise": true, "userGesture": true]
        p["contextId"] = world
        let r = try await c.ask("Runtime.evaluate", p)
        if let x = r["exceptionDetails"] as? JSON {
            throw AxonError("The page could not be read: \((x["exception"] as? JSON)?["description"] as? String ?? x["text"] as? String ?? "")".prefix(300).description)
        }
        return (r["result"] as? JSON)?["value"]
    }
    private static func literal(_ s: String) -> String { String(decoding: (try? JSONSerialization.data(withJSONObject: s, options: .fragmentsAllowed)) ?? Data("\"\"".utf8), as: UTF8.self) }
    /// A script's answer, where "error" says why something could not be done.
    private func ask(_ c: CDPClient, _ expression: String) async throws -> JSON? {
        let r = try await evaluate(c, expression) as? JSON
        if let e = r?["error"] as? String { throw AxonError(e) }
        return r
    }

    /// Waits until the page has loaded and gone quiet. Search fields wait a moment before they even ask for suggestions.
    private func settle(_ limit: Double, atLeast: Double = 0.15) async throws {
        let start = Date()
        try await Task.sleep(for: .seconds(atLeast))
        while !activity.rests(quiet: 0.3), !activity.tooLate(since: start, limit: limit) { try await Task.sleep(for: .milliseconds(50)) }
    }

    // MARK: What the tools do

    func snapshot() async throws -> PageSnapshot {
        let v = try await evaluate(try await page(), "axon.snapshot()", fresh: true)
        guard let v = v as? JSON else { throw AxonError("The page could not be read.") }
        return try JSONDecoder().decode(PageSnapshot.self, from: try JSONSerialization.data(withJSONObject: v))
    }
    /// What dialogs the page showed since the last look, and how they were answered.
    func questions() -> String {
        activity.takeQuestions().map {
            "\nThe page showed a dialog, \(["alert", "beforeunload"].contains($0.type) ? "now closed" : "answered with Cancel"): \(Self.literal(String($0.text.prefix(200))))"
        }.joined()
    }

    /// Only websites: other schemes reach the guest's files or the browser's own pages.
    static func address(_ s: String) throws -> URL {
        let t = s.trimmed, full = t.has(#"^[A-Za-z][A-Za-z0-9+.-]*:(?!\d+(/|$))"#) ? t : "https://" + t
        guard let u = URL(string: full), ["http", "https"].contains(u.scheme?.lowercased()), u.host?.isEmpty == false else { throw AxonError("\"\(t.prefix(200))\" is not a web address.") }
        return u
    }
    func navigate(_ to: String) async throws {
        let u = try Self.address(to), c = try await page()
        activity.expectLoad()
        let r: JSON
        do { r = try await c.ask("Page.navigate", ["url": u.absoluteString], timeout: 30) } catch { activity.expectNothing(); throw error }
        if let e = r["errorText"] as? String, !e.isEmpty { activity.expectNothing(); throw AxonError("\(u.host ?? "The page") could not be opened: \(e)") }
        if r["loaderId"] == nil { activity.expectNothing() } // only moved within the same page
        try await settle(5)
    }

    private func press(_ c: CDPClient, _ x: Double, _ y: Double) async throws {
        func mouse(_ type: String, _ buttons: Int) async throws {
            try await c.send(
                method: "Input.dispatchMouseEvent",
                params: ["type": type, "x": x, "y": y, "button": type == "mouseMoved" ? "none" : "left", "buttons": buttons, "clickCount": type == "mouseMoved" ? 0 : 1])
        }
        try await mouse("mouseMoved", 0)
        try await mouse("mousePressed", 1)
        // The press itself can close the tab or leave the page, and then nobody answers this one.
        do { try await mouse("mouseReleased", 0) } catch { try Task.checkCancellation(); if c.isOpen { throw error } }
    }
    private func aim(_ c: CDPClient, _ id: Int) async throws -> (x: Double, y: Double, name: String, select: Bool) {
        guard let p = try await ask(c, "axon.aim(\(id))"), let x = (p["x"] as? NSNumber)?.doubleValue, let y = (p["y"] as? NSNumber)?.doubleValue else {
            throw AxonError("Element \(id) could not be found.")
        }
        return (x, y, p["name"] as? String ?? "", p["select"] as? Bool == true)
    }
    func click(_ id: Int) async throws -> String {
        let c = try await page(), p = try await aim(c, id)
        // Its list of choices is drawn outside the page, where a click cannot follow.
        if p.select { throw AxonError("Element \(id) is a list of choices. Use browser_type with the text of the option you want.") }
        try await press(c, p.x, p.y)
        try await settle(2.5)
        return "Clicked \(p.name)."
    }

    private func key(_ c: CDPClient, _ key: String, _ code: String, _ number: Int, _ text: String) async throws {
        var p: JSON = ["type": text.isEmpty ? "rawKeyDown" : "keyDown", "key": key, "code": code, "windowsVirtualKeyCode": number]
        if !text.isEmpty { p["text"] = text }
        try await c.send(method: "Input.dispatchKeyEvent", params: p)
        p["type"] = "keyUp"; p["text"] = nil
        do { try await c.send(method: "Input.dispatchKeyEvent", params: p) } catch { try Task.checkCancellation(); if c.isOpen { throw error } }
    }
    func type(_ id: Int, _ text: String, submit: Bool) async throws -> String {
        let c = try await page()
        var said: String
        if let set = try await ask(c, "axon.assign(\(id), \(Self.literal(text)))") {
            said = "Set \(set["name"] as? String ?? "the field") to \(Self.literal(set["value"] as? String ?? ""))."
        } else {
            let p = try await aim(c, id)
            try await press(c, p.x, p.y)
            try await Task.sleep(for: .milliseconds(120)) // some pages answer the click with another field
            let r = try await ask(c, "axon.ready(\(id))")
            if text.isEmpty {
                if r?["had"] as? Bool == true { try await key(c, "Backspace", "Backspace", 8, "") }
            } else {
                // The last character comes from a key, because some search fields only listen for keys.
                let last = text.last.map(String.init) ?? "", byKey = last.utf16.count == 1 && !last.has(#"\s"#)
                let first = byKey ? String(text.dropLast()) : text
                if !first.isEmpty { try await c.send(method: "Input.insertText", params: ["text": first]) }
                if byKey { try await key(c, last, "", 0, last) }
            }
            let holds = try await ask(c, "axon.holds()")?["value"] as? String
            said = "Typed into \(r?["name"] as? String ?? p.name)." + (holds.map { " It now holds \(Self.literal($0))." } ?? "")
        }
        if submit {
            try await key(c, "Enter", "Enter", 13, "\r")
            said += " Pressed Enter."
        }
        try await settle(2.5, atLeast: 0.5)
        return said
    }
    func scroll(_ direction: String, _ pages: Double) async throws -> String {
        guard ["up", "down"].contains(direction) else { throw AxonError("\"direction\" must be up or down.") }
        let by = min(20, max(0.1, abs(pages))) * (direction == "up" ? -1 : 1)
        let moved = try await ask(try await page(), "axon.scroll(\(by))")?["moved"] as? Bool == true
        try await settle(1.5)
        return moved ? "Scrolled \(direction)." : "There is nothing more to scroll \(direction)."
    }
    func close() { client?.close(); client = nil; target = ""; known = []; world = nil; host.close() }
}

/// Puts the browser tools in front of a sandbox's own tools, which stay for everything outside web pages.
final class BrowserTools: ToolClient {
    private let inner: ToolClient, browser: Browser, state: State
    private var introduced = false
    /// Belongs to the VM and not to one connection, because the browser stays open while nobody is connected.
    final class State: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var active: Bool {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }
    init(_ inner: ToolClient, host: BrowserHost, state: State = State()) { self.inner = inner; browser = Browser(host); self.state = state }

    static let definitions: [Tool] = {
        func tool(_ n: String, _ d: String, _ p: JSON = [:], _ required: [String] = []) -> Tool { Tool(name: n, description: d, schema: ["type": "object", "properties": p, "required": required]) }
        let id: JSON = ["type": "integer", "description": "The number in [ ] in the newest page"]
        return [
            tool("browser_navigate", "Open a web address in the browser and read the page. Use this for anything on a website.", ["url": ["type": "string"] as JSON], ["url"]),
            tool("browser_snapshot", "Read the open web page again: its text and its numbered elements."),
            tool("browser_click", "Click an element of the web page by its number. Returns the page after it.", ["id": id], ["id"]),
            tool(
                "browser_type", "Replace the text of a field on the web page, or choose an option of a select by its text. Returns the page after it.",
                ["id": id, "text": ["type": "string"] as JSON, "submit": ["type": "boolean", "description": "Press Enter afterwards", "default": false] as JSON], ["id", "text"]),
            tool(
                "browser_scroll", "Scroll the web page and read what is there.",
                ["direction": ["type": "string", "enum": ["up", "down"]] as JSON, "pages": ["type": "number", "description": "Screens to scroll", "default": 0.8] as JSON], ["direction"]),
        ]
    }()
    func listTools() async throws -> [Tool] {
        // The others mean nothing before a page is open.
        (state.active ? Self.definitions : Array(Self.definitions.prefix(1))) + (try await inner.listTools())
    }

    func call(_ name: String, _ args: JSON) async throws -> ToolOutput {
        // Opened any other way, the browser would have no debugging port.
        if name == "open_app", "\(args["name"] ?? "")".has(#"(?i)^(google )?chrom(e|ium)( browser)?$|^(web )?browser$"#) { return try await page("The browser is open.") }
        guard name.hasPrefix("browser_") else { return try await inner.call(name, args) }
        let id = elementID(args["id"])
        do {
            switch name {
            case "browser_navigate": try await browser.navigate("\(args["url"] ?? "")"); return try await page("Opened the page.")
            case "browser_snapshot": return try await page("")
            case "browser_click": return try await page(try await browser.click(id))
            case "browser_type": return try await page(try await browser.type(id, "\(args["text"] ?? "")", submit: args["submit"] as? Bool == true || "\(args["submit"] ?? "")" == "true"))
            case "browser_scroll":
                let pages = (args["pages"] as? NSNumber)?.doubleValue ?? Double("\(args["pages"] ?? "")") ?? 0.8
                return try await page(try await browser.scroll("\(args["direction"] ?? "")".lowercased(), pages))
            default: return ToolOutput("There is no tool named \(name).", isError: true)
            }
        } catch let e as AxonError { return ToolOutput(e.description + (await browser.questions()), isError: true) } catch let e as CDPError {
            return ToolOutput(e.localizedDescription, isError: true)
        }
    }
    /// The page goes into "page", apart from the text, so the agent can drop it once a newer one arrives.
    private func page(_ did: String) async throws -> ToolOutput {
        let s = try await browser.snapshot()
        state.active = true
        // The sandbox's own tools only know apps that were opened through them, and are needed for file pickers and the like.
        if !introduced { introduced = true; _ = try? await inner.call("open_app", ["name": "Google Chrome"]) }
        // Small models take the typed text for the choice itself.
        let hint = did.hasPrefix("Typed") && s.elements.contains { $0.role == "option" } ? " Suggestions are open, and nothing is chosen yet. Click the one you want with browser_click." : ""
        return ToolOutput(did + hint + (await browser.questions()), structured: ["page": s.text, "ms": s.ms, "bytes": s.bytes, "truncated": s.truncated])
    }
    func snapshot() async throws -> PageSnapshot { try await browser.snapshot() }
    func close() async { await browser.close(); await inner.close() }
}
