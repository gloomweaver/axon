import ApplicationServices
import Foundation

public struct Chord: Equatable {
    public var key: CGKeyCode
    public var modifiers: [Modifier]
}

public enum Modifier: CaseIterable {
    case command, shift, option, control, function
    var flag: CGEventFlags {
        switch self {
        case .command: return .maskCommand
        case .shift: return .maskShift
        case .option: return .maskAlternate
        case .control: return .maskControl
        case .function: return .maskSecondaryFn
        }
    }
    var keyCode: CGKeyCode {
        switch self {
        case .command: return 55
        case .shift: return 56
        case .option: return 58
        case .control: return 59
        case .function: return 63
        }
    }
    init?(_ s: String) {
        switch s {
        case "cmd", "command", "meta", "super", "⌘": self = .command
        case "shift", "⇧": self = .shift
        case "opt", "option", "alt", "⌥": self = .option
        case "ctrl", "control", "⌃": self = .control
        case "fn", "function": self = .function
        default: return nil
        }
    }
}

public enum Input {
    // ANSI positions. macOS resolves shortcuts by Latin position on non-Latin layouts too.
    static let keyCodes: [String: CGKeyCode] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13,
        "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25,
        "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "l": 37, "j": 38,
        "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, "`": 50,
        "return": 36, "enter": 36, "tab": 48, "space": 49, "delete": 51, "backspace": 51, "escape": 53, "esc": 53,
        "forwarddelete": 117, "home": 115, "end": 119, "pageup": 116, "pagedown": 121,
        "left": 123, "right": 124, "down": 125, "up": 126, "plus": 24, "minus": 27,
        "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98, "f8": 100, "f9": 101, "f10": 109,
        "f11": 103, "f12": 111,
    ]

    public static func parse(_ keys: String) throws -> Chord {
        // Models copy the way people say it, such as "shift command n".
        let parts = keys.lowercased().split { $0 == "+" || $0.isWhitespace }.map(String.init)
        var mods: [Modifier] = []
        var key: CGKeyCode?
        for p in parts {
            if let m = Modifier(p) {
                if !mods.contains(m) { mods.append(m) }
            } else if let k = keyCodes[p.replacingOccurrences(of: "_", with: "")], key == nil {
                key = k
                if p == "plus" && !mods.contains(.shift) { mods.append(.shift) }
            } else {
                throw ToolError("Cannot parse \"\(keys)\". Use one key with modifiers, such as cmd+k or cmd+shift+left.")
            }
        }
        guard let key else { throw ToolError("\"\(keys)\" has no key. Use a form such as cmd+k.") }
        return Chord(key: key, modifiers: mods)
    }

    static func requirePost() throws {
        guard CGPreflightPostEventAccess() || AXIsProcessTrusted() else { throw ToolError("axon-daemon is not allowed to send input events.") }
    }

    private static func post(_ code: CGKeyCode, down: Bool, flags: CGEventFlags) throws {
        guard let e = CGEvent(keyboardEventSource: CGEventSource(stateID: .hidSystemState), virtualKey: code, keyDown: down) else {
            throw ToolError("Could not create a keyboard event.")
        }
        e.flags = flags
        e.post(tap: .cghidEventTap)
        usleep(8_000)
    }

    public static func hotkey(_ keys: String, holdMs: Int = 0, cancel: Cancellation = Cancellation()) throws {
        let chord = try parse(keys)
        try requirePost()
        try Guard.keyboard(chord)
        var flags: CGEventFlags = []
        // System shortcuts such as cmd+tab need real modifier key presses.
        for m in chord.modifiers { flags.insert(m.flag); try post(m.keyCode, down: true, flags: flags) }
        try post(chord.key, down: true, flags: flags)
        defer {
            // Always release keys even if cancelled during a hold.
            try? post(chord.key, down: false, flags: flags)
            for m in chord.modifiers.reversed() { flags.remove(m.flag); try? post(m.keyCode, down: false, flags: flags) }
        }
        if holdMs > 0 {
            let end = Date().addingTimeInterval(min(5.0, Double(holdMs) / 1000.0))
            while Date() < end {
                if cancel.isCancelled { break }
                usleep(20_000)
            }
        }
    }

    /// With together false every character is its own key press, which apps without a text field need.
    public static func type(_ text: String, together: Bool = true, cancel: Cancellation = Cancellation()) throws {
        try requirePost()
        var chunk: [UniChar] = []
        func flush() throws {
            guard !chunk.isEmpty else { return }
            try Guard.keyboard()
            for down in [true, false] {
                guard let e = CGEvent(keyboardEventSource: CGEventSource(stateID: .hidSystemState), virtualKey: 0, keyDown: down) else {
                    throw ToolError("Could not create a keyboard event.")
                }
                e.flags = []
                e.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
                e.post(tap: .cghidEventTap)
                usleep(8_000)
            }
            chunk.removeAll()
        }
        /// Return and tab can move the cursor into a password field, so the app gets time to do that before the next check.
        func step(_ key: CGKeyCode) throws {
            try Guard.keyboard()
            try post(key, down: true, flags: []); try post(key, down: false, flags: [])
            usleep(60_000)
        }
        for c in text {
            // Between two key presses, so no key stays down.
            if cancel.isCancelled { throw ToolError("Stopped while typing.") }
            if c == "\n" || c == "\r\n" { try flush(); try step(36); continue }
            if c == "\t" { try flush(); try step(48); continue }
            let units = Array(String(c).utf16)
            // One event carries at most 20 UTF-16 units; keep characters whole.
            if chunk.count + units.count > 20 { try flush() }
            chunk += units
            if !together { try flush() }
        }
        try flush()
    }

    /// Holds the button from the first point to the last. With one point it is a click.
    public static func drag(_ path: [CGPoint], ms: Double, cancel: Cancellation) throws {
        try requirePost()
        func post(_ t: CGEventType, _ p: CGPoint) throws {
            guard let e = CGEvent(mouseEventSource: CGEventSource(stateID: .hidSystemState), mouseType: t, mouseCursorPosition: p, mouseButton: .left) else {
                throw ToolError("Could not create a mouse event.")
            }
            e.post(tap: .cghidEventTap)
        }
        guard var at = path.first else { return }
        try Guard.pointer(at: at)
        try post(.mouseMoved, at); usleep(10_000)
        try post(.leftMouseDown, at); usleep(15_000)
        let steps = max(1, Int(ms / 8 / Double(max(1, path.count - 1))))
        for p in path.dropFirst() {
            for i in 1...steps where !cancel.isCancelled {
                let k = Double(i) / Double(steps)
                try post(.leftMouseDragged, CGPoint(x: at.x + (p.x - at.x) * k, y: at.y + (p.y - at.y) * k)); usleep(8_000)
            }
            at = p
        }
        if path.count > 1 { usleep(15_000) }
        try post(.leftMouseUp, at) // also after a cancel: the button must never stay down
        usleep(5_000)
    }
    public static func scroll(at p: CGPoint, by dy: Int) throws {
        try requirePost()
        try Guard.pointer(at: p)
        CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
        usleep(10_000)
        CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: Int32(clamping: -dy), wheel2: 0, wheel3: 0)?.post(tap: .cghidEventTap)
        usleep(20_000)
    }

    /// The person's cursor has to make this click, so it goes back to where it was right after.
    public static func click(at p: CGPoint, count: Int = 1, right: Bool = false) throws {
        try requirePost()
        try Guard.pointer(at: p)
        let before = CGEvent(source: nil)?.location
        defer {
            if let before {
                CGWarpMouseCursorPosition(before)
                CGAssociateMouseAndMouseCursorPosition(1) // or the mouse would stay frozen for a moment
            }
        }
        let press: [CGEventType] = right ? [.rightMouseDown, .rightMouseUp] : [.leftMouseDown, .leftMouseUp]
        for (n, t) in [(1, CGEventType.mouseMoved)] + (1...max(1, count)).flatMap({ n in press.map { (n, $0) } }) {
            guard let e = CGEvent(mouseEventSource: CGEventSource(stateID: .hidSystemState), mouseType: t, mouseCursorPosition: p, mouseButton: right ? .right : .left) else {
                throw ToolError("Could not create a mouse event.")
            }
            e.setIntegerValueField(.mouseEventClickState, value: Int64(n))
            e.post(tap: .cghidEventTap)
            usleep(20_000)
        }
    }

    /// The name parse() reads for this key, or nil for a key it does not know.
    static func name(_ code: CGKeyCode) -> String? { names[code] }
    private static let names: [CGKeyCode: String] = Dictionary(
        keyCodes.map { ($1, $0) }, uniquingKeysWith: { a, b in ["return", "delete", "escape", "=", "-"].contains(a) ? a : b })
}
