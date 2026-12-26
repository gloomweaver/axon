import AppKit
import Foundation

public struct ToolResult {
    public var content: [[String: Any]]
    public var structured: [String: Any]?
    public var isError = false
    public static func text(_ s: String, structured: [String: Any]? = nil, isError: Bool = false) -> ToolResult {
        ToolResult(content: [["type": "text", "text": s]], structured: structured, isError: isError)
    }
}

public protocol ToolProvider: AnyObject {
    var definitions: [[String: Any]] { get }
    /// Returns nil for an unknown tool.
    func call(_ name: String, _ args: [String: Any], cancel: Cancellation) throws -> ToolResult?
}

public final class AxonTools: ToolProvider {
    let ax = Accessibility()
    /// UI work is serialized. Shell commands are not, so a long one does not block the UI.
    private let ui = NSLock()

    public init(highlight: Bool) { if highlight { ax.highlight = Highlighter.flash } }

    static func tool(_ name: String, _ desc: String, _ props: [String: Any] = [:], required: [String] = [], readOnly: Bool = false) -> [String: Any] {
        [
            "name": name, "description": desc,
            "inputSchema": ["type": "object", "properties": props, "required": required] as [String: Any],
            "annotations": ["readOnlyHint": readOnly, "destructiveHint": !readOnly],
        ]
    }

    public let definitions: [[String: Any]] = [
        tool(
            "get_ui_tree",
            "Read the active window of the frontmost app, or of app_name, as an indexed list of elements such as [14] Button \"Save\". Call this before click or type, and again after the screen changes.",
            ["app_name": ["type": "string", "description": "Name of a running app. Omit for the frontmost app."]], readOnly: true),
        tool(
            "click", "Click the element with this id from the latest get_ui_tree.",
            ["id": ["type": "integer"]], required: ["id"]),
        tool(
            "type",
            "Type text into the element with this id. Text goes in at the cursor unless replace is true. Without an id, the text is sent as key presses to the frontmost app. That is the quick way to work apps such as Calculator: 12*7= To go on with a result, press = first: 7+5=/3= adds 7 and 5, then divides by 3.",
            [
                "id": ["type": "integer"], "text": ["type": "string"],
                "replace": ["type": "boolean", "description": "Replace the whole existing text. Default false."],
                "enter": ["type": "boolean", "description": "Press Return afterwards, for example to start a search. Default false."],
            ], required: ["text"]),
        tool(
            "hotkey",
            "Press a keyboard shortcut in the frontmost app, such as cmd+k, cmd+tab, return or escape. The screen shows only the visible part of a page or list: pagedown and pageup scroll it.",
            ["keys": ["type": "string"]], required: ["keys"]),
        tool(
            "screenshot", "Capture the active window as a PNG. Use it only when get_ui_tree has nothing useful or visuals matter.",
            [
                "app_name": ["type": "string", "description": "Name of a running app. Omit for the frontmost app."],
                "window_only": ["type": "boolean", "description": "Default true. False captures the whole main display."],
            ], readOnly: true),
        tool(
            "open_app", "Open an app by name, or bring it to the front if it is running. With url, a browser opens that web page.",
            [
                "name": ["type": "string"],
                "url": ["type": "string", "description": "A web address for the browser to open. Use this instead of typing into its address field."],
            ], required: ["name"]),
        tool(
            "run_shell", "Run a command with zsh in the home folder and return its output and exit code.",
            ["cmd": ["type": "string"], "timeout_s": ["type": "number", "description": "Default 60, at most 600."]], required: ["cmd"]),
        tool(
            "type_focused", "Insert text at the cursor of the focused text field. Used for dictation.",
            ["text": ["type": "string"]], required: ["text"]),
        tool(
            "move_window", "Move the window with this exact frame. Used to park windows of a fixed size on the hidden display.",
            [
                "pid": ["type": "integer"], "from": ["type": "array", "items": ["type": "number"], "description": "x, y, width, height"],
                "to": ["type": "array", "items": ["type": "number"], "description": "x, y"],
            ], required: ["pid", "from", "to"]),
        tool(
            "pixels", "Return an app's window as base64 RGBA, one pixel for each point. Used by programs.",
            ["app_name": ["type": "string"]], required: ["app_name"], readOnly: true),
        tool(
            "watch", "Start a stream of pictures of an app's window, or of an area in it. It replaces the one before. Used by programs.",
            [
                "app_name": ["type": "string"], "fps": ["type": "integer", "description": "Frames a second, 1 to \(FrameStream.topRate). 0 stops the stream."],
                "area": ["type": "array", "items": ["type": "number"], "description": "x, y, width, height in the window"],
            ], required: ["app_name", "fps"], readOnly: true),
        tool(
            "frame", "Wait for the next change in the stream and return the part that changed as base64 RGBA, packed in runs of equal pixels. Used by programs.",
            ["wait_ms": ["type": "number"]], required: [], readOnly: true),
        tool(
            "mouse", "Click, drag or scroll at points counted from the top left corner of an app's window. Used by programs.",
            [
                "app_name": ["type": "string"], "points": ["type": "array", "items": ["type": "array", "items": ["type": "number"]]],
                "ms": ["type": "number", "description": "How long a drag takes."], "scroll": ["type": "integer", "description": "Scroll down by this much instead of clicking."],
                "probe": ["type": "boolean", "description": "Only return the elements at the first and the last point."],
            ], required: ["app_name", "points"]),
        tool("frontmost_app", "Return the app that keyboard input currently goes to.", readOnly: true),
    ]

    static func string(_ a: [String: Any], _ k: String) throws -> String {
        guard let s = a[k] as? String else { throw ToolError("\"\(k)\" must be a string.") }
        return s
    }
    /// Small models often send numbers as strings.
    static func int(_ a: [String: Any], _ k: String) throws -> Int {
        if let n = a[k] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue == n.doubleValue.rounded(), abs(n.doubleValue) < 1e9 { return n.intValue }
        if let s = a[k] as? String, let n = Int(s.trimmingCharacters(in: CharacterSet(charactersIn: "[] "))) { return n }
        throw ToolError("\"\(k)\" must be an integer.")
    }

    private let streams = NSLock()
    private var stream: FrameStream?
    private func locked<T>(_ body: () throws -> T) rethrows -> T { ui.lock(); defer { ui.unlock() }; return try body() }

    public func call(_ name: String, _ args: [String: Any], cancel: Cancellation) throws -> ToolResult? {
        switch name {
        case "get_ui_tree":
            let r = try locked { try ax.tree(appName: args["app_name"] as? String, whole: args["whole"] as? Bool ?? false) }
            return .text(r.text, structured: r.structured)
        case "click":
            let id = try Self.int(args, "id")
            return .text(try locked { try ax.click(id: id) })
        case "type":
            let text = try Self.string(args, "text"), enter = args["enter"] as? Bool ?? false
            guard args["id"] != nil, !(args["id"] is NSNull) else { return .text(try locked { try ax.pressKeys(enter ? text + "\n" : text) }) }
            let id = try Self.int(args, "id")
            return .text(
                try locked {
                    let typed = try ax.type(id: id, text: text, replace: args["replace"] as? Bool ?? false)
                    return enter ? typed + " " + (try ax.pressReturn(in: id)) : typed
                })
        case "type_focused":
            let text = try Self.string(args, "text")
            return .text(try locked { try ax.typeFocused(text) })
        case "hotkey":
            let keys = try Self.string(args, "keys")
            try locked { try Input.hotkey(keys) }
            return .text("Pressed \(keys).")
        case "screenshot":
            let s = try locked { try Screen.capture(windowOnly: args["window_only"] as? Bool ?? true, appName: args["app_name"] as? String) }
            return ToolResult(content: [
                ["type": "image", "data": s.png.base64EncodedString(), "mimeType": "image/png"],
                ["type": "text", "text": "\(TreePruner.clean(s.subject)) (\(s.width)x\(s.height))"],
            ])
        case "open_app":
            let url = try (args["url"] as? String).flatMap { $0.isEmpty ? nil : try Self.webAddress($0) }
            // A web address without a browser goes to the default one.
            let name = url != nil && args["name"] == nil ? try Self.browser(for: url!) : try Self.string(args, "name")
            return try locked { try openApp(name, url) }
        case "run_shell":
            let cmd = try Self.string(args, "cmd")
            let t = min(600, max(1, (args["timeout_s"] as? NSNumber)?.doubleValue ?? 60))
            let r = try Shell.run(cmd, timeout: t, cancel: cancel)
            var text = r.stdout
            if !r.stderr.isEmpty { text += (text.isEmpty || text.hasSuffix("\n") ? "" : "\n") + "stderr:\n" + r.stderr }
            if r.truncated { text += "\n(output truncated)" }
            text += (text.isEmpty || text.hasSuffix("\n") ? "" : "\n")
            text += r.timedOut ? "Timed out after \(Int(t)) s and was killed." : r.cancelled ? "Cancelled." : "exit code \(r.exitCode ?? -1)"
            return .text(
                text,
                structured: [
                    "stdout": r.stdout, "stderr": r.stderr, "exit_code": r.exitCode.map { Int($0) } as Any? ?? NSNull(),
                    "timed_out": r.timedOut, "cancelled": r.cancelled, "truncated": r.truncated,
                ],
                isError: r.exitCode != 0)
        case "move_window":
            let pid = try Self.int(args, "pid")
            guard let f = args["from"] as? [Double], f.count == 4, let t = args["to"] as? [Double], t.count == 2 else { throw ToolError("\"from\" needs 4 numbers and \"to\" needs 2.") }
            return .text(try locked { try ax.moveWindow(pid: pid_t(pid), from: CGRect(x: f[0], y: f[1], width: f[2], height: f[3]), to: CGPoint(x: t[0], y: t[1])) })
        case "pixels":
            let s = try Screen.pixels(try Self.running(args)) // without the lock: it must not hold up a click
            return ToolResult(
                content: [["type": "image", "data": s.rgba.base64EncodedString(), "mimeType": "image/x-rgba"]], structured: ["width": Int(s.frame.width), "height": Int(s.frame.height)])
        case "watch":
            let fps = try Self.int(args, "fps"), a = args["area"] as? [NSNumber] ?? []
            streams.withLock {
                stream?.stop(); stream = nil
            }
            guard fps > 0 else { return .text("ok") }
            let s = try FrameStream(try Self.running(args), area: a.count == 4 ? CGRect(x: a[0].doubleValue, y: a[1].doubleValue, width: a[2].doubleValue, height: a[3].doubleValue) : nil, fps: fps)
            streams.withLock { stream = s }
            // A caller that is gone does not stop it.
            Thread.detachNewThread { [streams] in
                while -s.asked.timeIntervalSinceNow < 35 { sleep(5) }
                streams.withLock { s.stop() }
            }
            return .text("ok", structured: ["area": [s.area.minX, s.area.minY, s.area.width, s.area.height].map(Double.init), "fps": min(fps, FrameStream.topRate)])
        case "frame":
            guard let s = streams.withLock({ stream }) else { throw ToolError("No stream was started.") }
            guard let c = try s.next(wait: min(30, max(0, (args["wait_ms"] as? NSNumber)?.doubleValue ?? 5000) / 1000), cancel: cancel) else { return .text("no change") }
            return ToolResult(
                content: [["type": "image", "data": Runs.pack(c.rgba).base64EncodedString(), "mimeType": "image/x-rgba-runs"]],
                structured: ["x": c.x, "y": c.y, "width": c.width, "height": c.height, "time": c.time, "age_ms": (FrameStream.now - c.time) * 1000, "skipped": c.skipped])
        case "mouse":
            let points = (args["points"] as? [[NSNumber]] ?? []).filter { $0.count == 2 }.map { CGPoint(x: $0[0].doubleValue, y: $0[1].doubleValue) }
            let ms = min(5000, max(0, (args["ms"] as? NSNumber)?.doubleValue ?? 150)), scroll = try args["scroll"].map { _ in try Self.int(args, "scroll") }
            return .text("ok", structured: try locked { try ax.mouse(try Self.running(args), points, ms: ms, scroll: scroll, probe: args["probe"] as? Bool ?? false, cancel: cancel) })
        case "frontmost_app":
            guard let a = Apps.frontmost() else { throw ToolError("No app is active.") }
            return .text(a.name, structured: a.json)
        default: return nil
        }
    }

    private static func running(_ args: [String: Any]) throws -> AppInfo {
        let name = try string(args, "app_name")
        guard let a = Apps.find(name) else { throw ToolError("\"\(name)\" is not running.") }
        return a
    }
    /// Only web pages: other kinds of address can open files or make apps act.
    static func webAddress(_ s: String) throws -> URL {
        let s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let u = URL(string: s.contains("://") ? s : "https://" + s), ["http", "https"].contains(u.scheme?.lowercased()), u.host?.isEmpty == false, u.user == nil else {
            throw ToolError("\"\(s)\" is not a web address.")
        }
        return u
    }
    private static func browser(for url: URL) throws -> String {
        guard let app = NSWorkspace.shared.urlForApplication(toOpen: url) else { throw ToolError("No browser is set up.") }
        return app.deletingPathExtension().lastPathComponent
    }
    private func openApp(_ name: String, _ url: URL?) throws -> ToolResult {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = name.contains(".") && !name.hasSuffix(".app") && !name.contains("/") && !name.contains(" ") ? ["-b", name] : ["-a", name]
        if let url { p.arguments!.append(url.absoluteString) }
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        // A running program without an app bundle can still be brought forward.
        guard p.terminationStatus == 0 || Apps.find(name) != nil else {
            let near = Apps.similar(to: name)
            throw ToolError("There is no app named \"\(name)\"." + (near.isEmpty ? "" : " Names that sound alike: \(near.joined(separator: ", ")). If one of them is clearly meant, open it."))
        }
        let end = Date().addingTimeInterval(8)
        while Date() < end {
            if let a = Apps.find(name) {
                if Apps.bringToFront(a.pid, timeout: 0.5) {
                    if url != nil { ax.pageOpened = (a.pid, Date()) }
                    // A cold start shows its window slightly after activation.
                    let w = Date().addingTimeInterval(2)
                    while Date() < w, LiveElement.elements(LiveElement.copy(AXUIElementCreateApplication(a.pid), kAXWindowsAttribute)).isEmpty { usleep(50_000) }
                    return .text("\(a.name) is open and in front." + (url.map { " It is opening \($0.absoluteString)" } ?? ""), structured: a.json)
                }
            }
            usleep(100_000)
        }
        return .text("\"\(name)\" was launched but is not in front yet.")
    }
}
