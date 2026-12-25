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
    private lazy var recorder = Recorder(ax)
    /// What find_step found last, and the number do_step has to repeat to use it.
    private var found: (id: Int, step: SkillStep, language: String, record: ElementRegistry.Record)?
    private var lastFound = 0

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
            "Type text into the element with this id. Text goes in at the cursor unless replace is true. Without an id, the text is sent as key presses to the frontmost app. That is the quick way to work apps such as Calculator: 12*7=",
            [
                "id": ["type": "integer"], "text": ["type": "string"],
                "replace": ["type": "boolean", "description": "Replace the whole existing text. Default false."],
            ], required: ["text"]),
        tool(
            "hotkey", "Press a keyboard shortcut in the frontmost app, such as cmd+k, cmd+tab, return or escape.",
            ["keys": ["type": "string"]], required: ["keys"]),
        tool(
            "screenshot", "Capture the active window as a PNG. Use it only when get_ui_tree has nothing useful or visuals matter.",
            [
                "app_name": ["type": "string", "description": "Name of a running app. Omit for the frontmost app."],
                "window_only": ["type": "boolean", "description": "Default true. False captures the whole main display."],
            ], readOnly: true),
        tool(
            "open_app", "Open an app by name, or bring it to the front if it is running.",
            ["name": ["type": "string"]], required: ["name"]),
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
            "record", "Watch the person's own clicks, menu choices and typing, to make a skill from them.",
            [
                "action": ["type": "string", "enum": ["start", "status", "stop"]],
                "private": ["type": "string", "description": "A pattern of bundle ids in which nothing is recorded."],
            ], required: ["action"]),
        tool(
            "find_step", "Wait until the element of a recorded step can be used. Returns its id for do_step.",
            ["step": ["type": "object"], "language": ["type": "string"], "timeout_s": ["type": "number"]], required: ["step"], readOnly: true),
        tool(
            "do_step", "Do the recorded step that find_step found, once, and check that it had an effect.",
            ["id": ["type": "integer"]], required: ["id"]),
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

    private func locked<T>(_ body: () throws -> T) rethrows -> T { ui.lock(); defer { ui.unlock() }; return try body() }

    public func call(_ name: String, _ args: [String: Any], cancel: Cancellation) throws -> ToolResult? {
        switch name {
        case "get_ui_tree":
            let r = try locked { try ax.tree(appName: args["app_name"] as? String) }
            return .text(r.text, structured: r.structured)
        case "click":
            let id = try Self.int(args, "id")
            return .text(try locked { try ax.click(id: id) })
        case "type":
            let text = try Self.string(args, "text")
            guard args["id"] != nil, !(args["id"] is NSNull) else { return .text(try locked { try ax.pressKeys(text) }) }
            let id = try Self.int(args, "id")
            return .text(try locked { try ax.type(id: id, text: text, replace: args["replace"] as? Bool ?? false) })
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
            return try locked { try openApp(try Self.string(args, "name")) }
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
        case "record":
            switch try Self.string(args, "action") {
            case "start":
                try recorder.start(privateApps: args["private"] as? String ?? "")
                return .text("Recording.")
            case "status": return .text("", structured: recorder.status())
            case "stop": return .text("Stopped recording.", structured: ["steps": recorder.stop().map(\.json), "language": Accessibility.language])
            default: throw ToolError("\"action\" must be start, status or stop.")
            }
        case "find_step":
            guard let step = SkillStep(json: args["step"]) else { throw ToolError("\"step\" is not a recorded step.") }
            return try findStep(step, language: args["language"] as? String ?? Accessibility.language, timeout: (args["timeout_s"] as? NSNumber)?.doubleValue ?? 5, cancel: cancel)
        case "do_step":
            let id = try Self.int(args, "id")
            return try locked { try doStep(id, cancel: cancel) }
        case "frontmost_app":
            guard let a = Apps.frontmost() else { throw ToolError("No app is active.") }
            return .text(a.name, structured: a.json)
        default: return nil
        }
    }

    private func findStep(_ s: SkillStep, language: String, timeout: Double, cancel: Cancellation) throws -> ToolResult {
        let name = s.app.bundle.isEmpty ? s.app.name : s.app.bundle, end = Date().addingTimeInterval(timeout)
        if Apps.find(name) == nil { _ = try locked { try openApp(name) } }
        guard let app = Apps.find(name) else { throw ToolError("\(s.app.name) could not be opened.") }
        guard Apps.bringToFront(app.pid) else { throw ToolError("\(s.app.name) could not be brought to the front.") }
        if s.window != nil, ax.front(app.pid) == nil { _ = try locked { try openApp(name) } } // an app without windows opens one
        while true {
            do {
                let r = try locked { try ax.find(s, app: app, language: language) }
                lastFound += 1
                found = (lastFound, s, language, r)
                return .text("Found \(r.role) \(TreePruner.quote(r.label)).", structured: ["id": lastFound, "role": r.role, "label": r.label, "app": app.json])
            } catch let m as Accessibility.Mismatch {
                if Date() > end || cancel.isCancelled { throw ToolError("In \(app.name), \(m.reason).") }
            }
            usleep(40_000)
        }
    }

    /// An error with "acted" true means that the step was done and nothing came of it, so it must not be repeated blindly.
    private func doStep(_ id: Int, cancel: Cancellation) throws -> ToolResult {
        guard let f = found, f.id == id else { throw ToolError("Call find_step first.") }
        found = nil // one search, one press
        let pid = f.record.app.pid, before = f.step.changes == true ? ax.fingerprint(pid, ax.front(pid)) : 0
        let said = try ax.perform(f.step, on: f.record, language: f.language)
        guard f.step.changes == true, !said.contains("was already") else { return .text(said, structured: ["acted": true]) }
        let end = Date().addingTimeInterval(4)
        repeat {
            if ax.fingerprint(pid, ax.front(pid)) != before { return .text(said, structured: ["acted": true]) }
            usleep(30_000)
        } while Date() < end && !cancel.isCancelled
        return .text("\(said) Nothing changed in \(f.record.app.name), although it did when this was recorded.", structured: ["acted": true], isError: true)
    }

    private func openApp(_ name: String) throws -> ToolResult {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = name.contains(".") && !name.hasSuffix(".app") && !name.contains("/") && !name.contains(" ") ? ["-b", name] : ["-a", name]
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
                    // A cold start shows its window slightly after activation.
                    let w = Date().addingTimeInterval(2)
                    while Date() < w, LiveElement.elements(LiveElement.copy(AXUIElementCreateApplication(a.pid), kAXWindowsAttribute)).isEmpty { usleep(50_000) }
                    return .text("\(a.name) is open and in front.", structured: a.json)
                }
            }
            usleep(100_000)
        }
        return .text("\"\(name)\" was launched but is not in front yet.")
    }
}
