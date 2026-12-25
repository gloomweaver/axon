import Carbon.HIToolbox
import Foundation

/// A key combination such as "opt+cmd+a". It names keys by their place, so it works with every keyboard layout.
public struct Shortcut: Equatable, Sendable {
    public let key: Int, modifiers: Int, text: String
    static let keys: [String: Int] = [
        "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D, "e": kVK_ANSI_E, "f": kVK_ANSI_F, "g": kVK_ANSI_G, "h": kVK_ANSI_H, "i": kVK_ANSI_I, "j": kVK_ANSI_J, "k": kVK_ANSI_K,
        "l": kVK_ANSI_L, "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O, "p": kVK_ANSI_P, "q": kVK_ANSI_Q, "r": kVK_ANSI_R, "s": kVK_ANSI_S, "t": kVK_ANSI_T, "u": kVK_ANSI_U, "v": kVK_ANSI_V,
        "w": kVK_ANSI_W, "x": kVK_ANSI_X, "y": kVK_ANSI_Y, "z": kVK_ANSI_Z, "space": kVK_Space, "return": kVK_Return, "/": kVK_ANSI_Slash, "`": kVK_ANSI_Grave,
    ]
    /// Nil for a key alone, which would take that key away from every app.
    public init?(_ s: String) {
        var m = 0, signs = "", key: String?
        for p in s.lowercased().split(separator: "+").map({ $0.trimmingCharacters(in: .whitespaces) }) {
            switch p {
            case "ctrl", "control": m |= controlKey
            case "opt", "option", "alt": m |= optionKey
            case "shift": m |= shiftKey
            case "cmd", "command": m |= cmdKey
            default: guard key == nil else { return nil }; key = p
            }
        }
        guard let key, let code = Self.keys[key], m & ~shiftKey != 0 else { return nil }
        for (k, sign) in [(controlKey, "⌃"), (optionKey, "⌥"), (shiftKey, "⇧"), (cmdKey, "⌘")] where m & k != 0 { signs += sign }
        self.key = code; modifiers = m; text = signs + (key.count == 1 ? key.uppercased() : key.capitalized)
    }

    // MARK: The one that opens the text field

    /// What the menu offers. `defaults write dev.axon.app TypeShortcut "ctrl+shift+k"` takes any other, and "off" turns it off.
    static let choices = ["opt+space", "opt+cmd+a", "opt+shift+space", "ctrl+shift+a", "off"]
    static var chosen: String {
        get { UserDefaults.standard.string(forKey: "TypeShortcut") ?? choices[0] }
        set { UserDefaults.standard.set(newValue, forKey: "TypeShortcut") }
    }
}
