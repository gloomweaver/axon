import AxonDaemonCore
import Foundation

/// Works in apps through cua-driver, on a hidden display of this Mac or on the desktop of a Linux VM.
/// On the hidden display the pointer, the focus and the person's own windows stay as they are.
public final class CuaDesktop: ToolClient {
    struct Window { let id: Int, pid: Int, title: String, frame: CGRect }
    struct App { let pid: Int, name: String, bundleID: String }
    struct Item { let token: String, role: String, label: String, pid: Int, window: Int }

    private let cua: ToolClient, session: String, own: ToolClient, display: (id: Int, area: CGRect)?
    private var apps: [App] = [], current: App?
    private var linux: LinuxApps?
    private var items: [Int: Item] = [:]
    private var ids = StableIDs()

    /// Without a hidden display this is Linux.
    private init(cua: ToolClient, session: String, own: ToolClient, display: (id: Int, area: CGRect)?) { self.cua = cua; self.session = session; self.own = own; self.display = display }
    private var place: String { display == nil ? "in the sandbox" : "on the hidden display" }
    private static func label() -> String { "axon-\(UUID().uuidString.prefix(8).lowercased())" } // the driver ties a label to one connection
    static func linux(cua: ToolClient, shell: ToolClient) -> CuaDesktop { CuaDesktop(cua: cua, session: label(), own: shell, display: nil) }

    /// `own` runs shell commands and moves windows of a fixed size.
    public static func hidden(cua: ToolClient, own: ToolClient) async throws -> CuaDesktop {
        let session = label()
        do {
            let d = try await cua.call("agent_display", ["session": session, "action": "create", "width": 1440, "height": 900, "name": "Axon"])
            guard !d.isError, let s = d.structured, let id = s["display_id"] as? Int else { throw AxonError("cua-driver could not create a display: \(d.text)") }
            return CuaDesktop(cua: cua, session: session, own: own, display: (id, Self.rect(s)))
        } catch { await cua.close(); throw error }
    }
    static func rect(_ j: JSON) -> CGRect { func n(_ k: String) -> Double { (j[k] as? NSNumber)?.doubleValue ?? 0 }; return CGRect(x: n("x"), y: n("y"), width: n("width"), height: n("height")) }

    static let texts: Set<String> = ["TextField", "TextArea", "ComboBox", "SearchField", "SecureTextField", "DateField", "TimeField"]
    static let noise: Set<String> = ["AXRuler", "AXRulerMarker", "AXScrollBar", "AXSplitter", "AXGrowArea", "AXMenuBar", "AXMenuBarItem"]
    static let special = [
        "AXSearchField": "SearchField", "AXSecureTextField": "SecureTextField", "AXTabButton": "Tab", "AXSwitch": "Switch", "AXToggle": "Switch",
        "AXCloseButton": "CloseButton", "AXMinimizeButton": "MinimizeButton", "AXFullScreenButton": "ZoomButton", "AXZoomButton": "ZoomButton",
    ]
    /// One bounded line, so text on screen cannot forge extra lines.
    static func clean(_ s: String) -> String { let one = s.split(whereSeparator: \.isWhitespace).joined(separator: " "); return one.count > 120 ? one.prefix(120) + "…" : one }
    static func quote(_ s: String) -> String { "\"\(clean(s).replacingOccurrences(of: "\"", with: "'"))\"" }

    typealias Assign = (_ row: JSON, _ role: String, _ label: String) -> Int
    /// The same screen format for Linux, whose tree has other roles. GTK repeats most controls as a nameless inner part.
    static func formatLinux(_: String, _ rows: [JSON], assign: Assign) -> [String] {
        let roles = [
            "text box": "TextField", "entry": "TextField", "text": "TextArea", "password text": "SecureTextField", "toggle button": "Button", "button": "Button", "push button": "Button",
            "check box": "CheckBox",
            "radio button": "RadioButton", "link": "Link", "menu item": "MenuItem", "list item": "Row", "combo box": "ComboBox", "switch": "Switch", "tab": "Tab", "slider": "Slider",
        ]
        var out: [String] = []
        for r in rows {
            guard let role = roles[r["role"] as? String ?? ""] else { continue }
            let actions = r["actions"] as? [String] ?? [], value = r["value"] as? String ?? "", given = r["label"] as? String ?? ""
            let text = texts.contains(role)
            if !text, actions.isEmpty { continue } // the outer half of a menu button
            let hint = r["description"] as? String ?? "", label = text && given == value ? "" : given
            var line = "#\(assign(r, role, clean(label.isEmpty ? hint : label))) \(role)"
            if !label.isEmpty { line += " \(quote(label))" }
            if !hint.isEmpty, hint != label { line += " (\(clean(hint)))" }
            if role == "SecureTextField" { line += " (secure)" } else if !value.isEmpty, value != label { line += " value=\(quote(value))" }
            if r["enabled"] as? Bool == false { line += " (disabled)" }
            out.append(line)
        }
        return out
    }

    /// Turns cua-driver's tree into the format axon-daemon uses, so the model sees one kind of screen.
    static func format(_ markdown: String, _ rows: [JSON], assign: Assign) -> [String] {
        let byIndex = Dictionary(rows.compactMap { r in (r["element_index"] as? Int).map { ($0, r) } }) { a, _ in a }
        var out: [String] = [], skip = Int.max // children of a dropped line go with it
        for line in markdown.components(separatedBy: "\n") {
            guard let m = line.match(#"^(\s*)- (?:\[(\d+)\] )?(AX\w+)(.*)$"#), let space = m[1], let kind = m[3], let rest = m[4] else { continue }
            if space.count > skip { continue }
            skip = .max
            if noise.contains(kind) { skip = space.count; continue }
            guard let r = m[2].flatMap({ Int($0) }).flatMap({ byIndex[$0] }) else {
                let value = rest.match(#"^ = "((?:[^"\\]|\\.)*)""#)?[1], label = rest.match(#" \(([^)]*)\)"#)?[1] ?? rest.match(#"^ "((?:[^"\\]|\\.)*)""#)?[1]
                if kind == "AXStaticText" {
                    if let t = label ?? value { out.append("\(space)Text \(quote(t))" + (label != nil && value != nil && label != value ? " value=\(quote(value!))" : "")) }
                } else if let label, kind != "AXGroup" {
                    out.append("\(space)\(kind.dropFirst(2)) \(quote(label)):")
                }
                continue
            }
            let role = special[r["subrole"] as? String ?? ""] ?? String((r["role"] as? String ?? "").dropFirst(2))
            let value = r["value"] as? String ?? "", given = r["label"] as? String ?? ""
            // Without a real label the driver repeats a text box's contents, or gives its internal name.
            let label = texts.contains(role) && (given == value || given == r["automation_id"] as? String) ? "" : given
            if ["Window", "Toolbar", "ScrollArea"].contains(role) { if !label.isEmpty, role != "ScrollArea" { out.append("\(space)\(role) \(quote(label)):") }; continue }
            var text = "\(space)#\(assign(r, role, clean(label))) \(role)" + (label.isEmpty ? "" : " \(quote(label))")
            if role == "SecureTextField" { text += " (secure)" } else if !value.isEmpty, value != label, !["Button", "Row", "Link"].contains(role) { text += " value=\(quote(value))" }
            if r["enabled"] as? Bool == false { text += " (disabled)" }
            if r["focused"] as? Bool == true { text += " (focused)" }
            if r["selected"] as? Bool == true { text += " (selected)" }
            out.append(text)
        }
        return out
    }

    @discardableResult
    private func drive(_ name: String, _ args: JSON) async throws -> ToolOutput {
        let r = try await cua.call(name, args.merging(["session": session]) { a, _ in a })
        if r.isError { throw AxonError(String(r.text.prefix { !$0.isNewline }.prefix(400))) }
        return r
    }
    public func listTools() async throws -> [Tool] {
        var names: Set = ["get_ui_tree", "click", "click_at", "type", "hotkey", "screenshot", "open_app", "list_apps", "run_shell", "frontmost_app"]
        if display != nil { names.insert("sound") }
        let browser = display == nil ? try? await linuxApps().browser : nil
        return try await own.listTools().filter { names.contains($0.name) }.map { t in
            if t.name == "open_app", display == nil {
                return Tool(
                    name: t.name, description: "Open an app by name. A short name is enough. With url, a browser opens that web page.\(browser.map { " The browser here is \($0.name)." } ?? "")", schema: t.schema)
            }
            if t.name == "open_app" { return Tool(name: t.name, description: "Open an app by name. A short name is enough.", schema: ["type": "object", "properties": ["name": ["type": "string"]], "required": ["name"]]) }
            // Key presses without an element would need the real keyboard focus.
            guard t.name == "type" else { return t }
            var fields = t.schema["properties"] as? JSON ?? [:]
            fields["enter"] = nil
            return Tool(
                name: t.name, description: "Type text into the element with this id. Text goes in at the cursor unless replace is true.",
                schema: t.schema.merging(["properties": fields, "required": ["id", "text"]]) { $1 })
        }
    }
    public func call(_ name: String, _ args: JSON) async throws -> ToolOutput {
        do { return try await perform(name, args) } catch {
            try Task.checkCancellation()
            return ToolOutput((error as? ToolError)?.description ?? error.localizedDescription, isError: true)
        }
    }

    /// cua-driver does not know Axon's rules, so the daemon on the same machine is asked first. Linux has no such apps.
    private func allow(_ args: JSON) async throws {
        guard display != nil else { return }
        let r = try await own.call("guard", args)
        if r.isError { throw AxonError(r.text) }
    }
    private static func refusePassword(_ e: Item) throws {
        if e.role == "SecureTextField" { throw AxonError("This is a password field. Axon never types or clicks there. Ask the user to fill it in.") }
    }

    private func perform(_ name: String, _ args: JSON) async throws -> ToolOutput {
        let named = args["app_name"] as? String
        switch name {
        case "run_shell": return try await own.call(name, args)
        case "guard" where display != nil: return try await own.call(name, args)
        case "sound" where display != nil: return try await own.call(name, args) // the hidden display has the sound of this Mac
        case "list_apps":
            guard display == nil else { return try await own.call(name, args) }
            let all = try await linuxApps(fresh: true)
            return ToolOutput(AxonTools.describe(all.apps, browser: all.browser?.name))
        case "open_app" where display == nil: return try await openLinuxApp(args["name"] as? String ?? "browser", url: try (args["url"] as? String).flatMap { $0.isEmpty ? nil : try AxonTools.webAddress($0) })
        case "open_app" where args["url"] != nil: throw AxonError("Open the browser without url, then type the address into its address field.")
        case "open_app": return try await openApp("\(args["name"] ?? "")")
        case "frontmost_app": let a = try app(nil); return ToolOutput(a.name, structured: ["name": a.name, "bundle_id": a.bundleID])
        case "get_ui_tree": return try await tree(named)
        case "screenshot":
            let w = try await window(try app(named))
            try await allow(["pid": w.pid])
            var r = try await drive("get_window_state", ["pid": w.pid, "window_id": w.id, "include_accessibility_tree": false])
            guard !r.images.isEmpty else {
                throw AxonError(display == nil ? "The window could not be captured." : "macOS has not allowed CuaDriver to capture the screen. Run: cua-driver permissions grant")
            }
            r.text = w.title
            return r
        case "click":
            let e = try item(args["id"])
            try Self.refusePassword(e)
            try await allow(["pid": e.pid, "input": true])
            try await drive("click", ["pid": e.pid, "window_id": e.window, "element_token": e.token])
            if display == nil { try await Task.sleep(for: .milliseconds(350)) } // GTK shows the press before it acts on it
            return ToolOutput("Clicked \(e.role) \"\(e.label)\".")
        case "type" where args["enter"] as? Bool == true: throw AxonError("Type the text without enter, then press return with hotkey.")
        case "click_at":
            let w = try await window(try app(named))
            guard let x = args["x"] as? Double, let y = args["y"] as? Double else { throw AxonError("\"x\" and \"y\" must be numbers.") }
            try await allow(["pid": w.pid, "input": true])
            // The driver counts in pixels of its own picture of the window.
            let shot = try await drive("get_window_state", ["pid": w.pid, "window_id": w.id, "include_accessibility_tree": false])
            guard let p = shot.images.first.flatMap({ Data(base64Encoded: $0) }).flatMap(Picture.init) else { throw AxonError("The window could not be captured.") }
            try await drive("click", ["pid": w.pid, "window_id": w.id, "x": x / 1000 * Double(p.width), "y": y / 1000 * Double(p.height)])
            if display == nil { try await Task.sleep(for: .milliseconds(350)) }
            return ToolOutput("Clicked in \(w.title).")
        case "type":
            let e = try item(args["id"]), text = "\(args["text"] ?? "")"
            guard Self.texts.contains(e.role) else { throw AxonError("Element \(elementID(args["id"])) is a \(e.role), not a text field. Click it instead.") }
            try Self.refusePassword(e)
            try await allow(["pid": e.pid, "input": true])
            if args["replace"] as? Bool == true {
                try await drive("set_value", ["element_token": e.token, "value": text])
            } else {
                try await drive("type_text", ["pid": e.pid, "window_id": e.window, "element_token": e.token, "text": text, "literal": true])
            }
            return ToolOutput("Typed into \(e.role) \"\(e.label)\".")
        case "hotkey":
            let names = ["esc": "escape", "enter": "return", "backspace": "delete", "command": "cmd", "control": "ctrl", "opt": "option"]
            var parts = "\(args["keys"] ?? "")".lowercased().split(separator: "+").map {
                let k = $0.trimmingCharacters(in: .whitespaces); return names[k] ?? k
            }
            guard let key = parts.popLast() else { throw AxonError("\"keys\" is empty.") }
            let w = try await window(try app(nil))
            try await allow(["pid": w.pid, "input": true, "keys": "\(args["keys"] ?? "")"])
            // The Linux desktop has one keyboard focus, and it belongs to the agent.
            try await drive("press_key", ["pid": w.pid, "window_id": w.id, "key": key, "modifiers": parts].merging(display == nil ? ["delivery_mode": "foreground"] : [:]) { $1 })
            return ToolOutput("Pressed \(args["keys"] ?? "").")
        default: return ToolOutput("There is no tool named \(name).", isError: true)
        }
    }

    private func known(_ name: String) -> App? {
        if let a = apps.first(where: { $0.name.lowercased() == name.lowercased() || $0.bundleID == name }) { return a }
        guard case .one(let app) = AppNames.match(name, in: apps.map { InstalledApp($0.name) }) else { return nil }
        return apps.first { $0.name == app.name }
    }
    private func app(_ name: String?) throws -> App {
        guard let name else { if let current { return current }; throw AxonError("No app is open \(place). Use open_app first.") }
        guard let a = known(name) else { throw AxonError("\(name) is not open \(place). Use open_app first.") }
        return a
    }
    private func item(_ id: Any?) throws -> Item {
        guard let e = items[elementID(id)] else { throw AxonError("Element \(id ?? "") is not on the newest screen. Read it again with get_ui_tree.") }
        return e
    }

    private func linuxApps(fresh: Bool = false) async throws -> LinuxApps {
        if let linux, !fresh { return linux }
        let r = try await own.call("run_shell", ["cmd": LinuxApps.command])
        if r.isError { throw AxonError(r.text) }
        let found = LinuxApps(r.structured?["stdout"] as? String ?? r.text)
        linux = found
        return found
    }
    /// The app that is meant. Without the browser that was named, the one that is there has to do.
    private func linuxApp(_ said: String, forPage: Bool) async throws -> (app: InstalledApp, instead: Bool) {
        var all = try await linuxApps(), match = AppNames.match(said, in: all.apps, browser: all.browser, forPage: forPage)
        if case .none = match { // it may be new
            all = try await linuxApps(fresh: true)
            match = AppNames.match(said, in: all.apps, browser: all.browser, forPage: forPage)
        }
        switch match {
        case .one(let app): return (app, false)
        case .several(let names): throw ToolError.several(said, names)
        case .none:
            if AppNames.isBrowser(said), let browser = all.browser { return (browser, true) }
            throw ToolError.noApp(said, in: all.apps, browser: nil)
        }
    }

    /// In the sandbox every window is the agent's, so an open app is simply used.
    private func openLinuxApp(_ said: String, url: URL?) async throws -> ToolOutput {
        let (app, instead) = try await linuxApp(said, forPage: url != nil), name = app.name
        let program = app.opens.split(separator: " ").first.map { ($0 as NSString).lastPathComponent.lowercased() } ?? "", want = name.lowercased()
        func named(_ w: JSON) -> Bool {
            let n = (w["app_name"] as? String ?? "").lowercased(), t = (w["title"] as? String ?? "").lowercased()
            return n == want || n == program || t == want || t.hasSuffix("- " + want)
        }
        func windows() async throws -> [JSON] { try await drive("list_windows", [:]).structured?["windows"] as? [JSON] ?? [] }
        func use(_ w: JSON) -> ToolOutput {
            let a = App(pid: w["pid"] as? Int ?? 0, name: name, bundleID: w["app_name"] as? String ?? "")
            apps.removeAll { $0.pid == a.pid || $0.name == name }; apps.append(a); current = a
            return ToolOutput((instead ? "\(said) is not installed, so \(name)" : name) + " is open \(place)." + (url.map { " It is opening \($0.absoluteString)" } ?? ""))
        }
        let open = try await windows()
        if url == nil, let w = open.last(where: named) { return use(w) }
        let before = Set(open.compactMap { $0["window_id"] as? Int })
        let r = try await cua.call("launch_app", ["launch_path": app.opens, "additional_arguments": url.map { [$0.absoluteString] } ?? [], "session": session])
        if r.isError, r.structured?["code"] as? String != "launch_handoff_timeout" { throw AxonError(String(r.text.prefix(300))) }
        let end = Date(timeIntervalSinceNow: 15), soon = Date(timeIntervalSinceNow: 2)
        while Date() < end {
            let now = try await windows()
            if let w = now.last(where: { !before.contains($0["window_id"] as? Int ?? 0) }) { return use(w) }
            // A browser that runs may open the page in a tab.
            if Date() > soon, let w = now.last(where: named) { return use(w) }
            try await Task.sleep(for: .milliseconds(200))
        }
        throw AxonError("\(name) did not open a window.")
    }
    private func openApp(_ name: String) async throws -> ToolOutput {
        let isBundle = name.has(#"^[\w-]+(\.[\w-]+){2,}$"#)
        let name = isBundle ? name : try Apps.resolve(name)?.name ?? name
        if let k = known(name) {
            if (try? await window(k)) != nil { current = k; return ToolOutput("\(k.name) is open \(place).") }
            apps.removeAll { $0.pid == k.pid }
        }
        try await allow(["name": name])
        let before = Set((try await drive("list_apps", [:]).structured?["apps"] as? [JSON] ?? []).compactMap { $0["pid"] as? Int })
        // Always a separate copy, so a window the person has open is never taken away. It starts without their
        // unsaved documents, which macOS would otherwise reopen in it.
        let s =
            try await drive("launch_app", [isBundle ? "bundle_id" : "name": name, "creates_new_application_instance": true, "additional_arguments": ["-ApplePersistenceIgnoreState", "YES"]]).structured
            ?? [:]
        let app = App(pid: s["pid"] as? Int ?? 0, name: s["name"] as? String ?? name, bundleID: s["bundle_id"] as? String ?? "")
        if before.contains(app.pid) { throw AxonError("\(app.name) is already open on the person's screen and does not allow a second copy, so it cannot run \(place).") }
        try await allow(["pid": app.pid])
        _ = try await window(app)
        apps.append(app)
        current = app
        return ToolOutput("\(app.name) is open \(place).")
    }

    /// The app's top window. New windows, such as dialogs, are moved to the hidden display first.
    private func window(_ app: App) async throws -> Window {
        let end = Date(timeIntervalSinceNow: 5)
        while true {
            let all = try await drive("list_windows", ["pid": app.pid]).structured?["windows"] as? [JSON] ?? []
            let open = all.filter { $0["z_index"] is Int && (display == nil || [0, 8].contains($0["layer"] as? Int)) }.sorted { ($0["z_index"] as! Int) > ($1["z_index"] as! Int) }
                .map { Window(id: $0["window_id"] as? Int ?? 0, pid: app.pid, title: $0["title"] as? String ?? "", frame: Self.rect($0["bounds"] as? JSON ?? [:])) }
            for w in open { try await park(w) }
            if let w = open.first { return w }
            if Date() > end { throw AxonError("\(app.name) has no open window.") }
            try await Task.sleep(for: .milliseconds(150))
        }
    }
    private func park(_ w: Window) async throws {
        guard let area = display?.area, !area.contains(w.frame.origin) else { return }
        let f = w.frame, x = area.minX + 40, y = area.minY + 40
        let r = try await cua.call(
            "set_window_frame", ["session": session, "pid": w.pid, "window_id": w.id, "x": x, "y": y, "width": min(f.width, area.width - 80), "height": min(f.height, area.height - 80)])
        if !r.isError { return }
        // The driver cannot move windows of a fixed size.
        let m = try await own.call("move_window", ["pid": w.pid, "from": [f.minX, f.minY, f.width, f.height], "to": [x, y]])
        if m.isError { throw AxonError("\(w.title.isEmpty ? "A window" : w.title) could not be moved to the hidden display: \(m.text)") }
    }

    private func tree(_ name: String?) async throws -> ToolOutput {
        let app = try app(name), w = try await window(app)
        try await allow(["pid": app.pid])
        current = app
        var s: JSON = [:]
        // A Linux app shows its window a moment before it describes it.
        for attempt in 0..<8 {
            if attempt > 0 { try await Task.sleep(for: .milliseconds(250)) }
            s = try await drive("get_window_state", ["pid": w.pid, "window_id": w.id, "include_screenshot": false, "full_output": true]).structured ?? [:]
            if display != nil || !Self.formatLinux("", s["elements"] as? [JSON] ?? [], assign: { _, _, _ in 0 }).isEmpty { break }
        }
        let format = display == nil ? Self.formatLinux : Self.format, markdown = s["tree_markdown"] as? String ?? "", rows = s["elements"] as? [JSON] ?? []
        // The driver numbers elements anew in every reading, so the first pass collects them and the second one writes their lasting ids.
        var found: [(Item, StableIDs.Seen)] = []
        _ = format(markdown, rows) { r, role, label in
            let item = Item(token: r["element_token"] as? String ?? "", role: role, label: label, pid: w.pid, window: w.id)
            found.append((item, .init(window: w.id, role: role, label: label, name: r["automation_id"] as? String ?? "", frame: json(r["frame"] as? JSON ?? [:]))))
            return 0
        }
        let assigned = ids.assign(found.map(\.1))
        items = Dictionary(uniqueKeysWithValues: zip(assigned, found.map(\.0)))
        var at = 0
        let lines = format(markdown, rows) { _, _, _ in
            defer { at += 1 }; return assigned[at]
        }
        let elements: [JSON] = items.sorted { $0.key < $1.key }.map { ["id": $0.key, "role": $0.value.role, "label": $0.value.label] }
        let useful = items.values.contains { !["CloseButton", "MinimizeButton", "ZoomButton"].contains($0.role) } || lines.contains { $0.trimmed.hasPrefix("Text ") }
        return ToolOutput(
            (["App: \(app.name) (\(app.bundleID))"] + lines).joined(separator: "\n"),
            structured: ["app": ["name": app.name, "bundle_id": app.bundleID], "window": w.id, "elements": elements, "empty": !useful])
    }

    public func close() async {
        // Removing the display makes macOS bring its windows back to the main screen, so no work is lost.
        if let display { _ = try? await cua.call("agent_display", ["session": session, "action": "remove", "display_id": display.id]) }
        await cua.close()
        await own.close()
    }
}
