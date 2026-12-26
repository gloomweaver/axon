import Foundation

/// Puts a playing video in full screen, or the window in front when there is no video, and checks that it happened.
enum FullScreen {
    static let tool = Tool(
        name: "full_screen", description: "Show the video or window in front in full screen, or leave full screen.",
        schema: ["type": "object", "properties": ["on": ["type": "boolean"]], "required": ["on"]])

    /// The player's own button. YouTube's ends with its key in every language.
    private static let button: String = {
        let w = LanguageConfig.all.flatMap(\.fullscreen_button).map { NSRegularExpression.escapedPattern(for: $0) }
        return "(?i)" + (w + [#"\(f\)$"#]).joined(separator: "|")
    }()
    private static let leaves: String = {
        let w = LanguageConfig.all.flatMap(\.fullscreen_leave_button).map { NSRegularExpression.escapedPattern(for: $0) }
        return w.isEmpty ? "(?!)" : #"(?i)\b(?:"# + w.joined(separator: "|") + #")\b"#
    }()

    static func set(_ on: Bool, app: String? = nil, on target: ToolClient) async throws -> ToolOutput {
        func label() async throws -> (id: Int, text: String)? {
            let screen = try await target.call("get_ui_tree", app.map { ["app_name": $0] } ?? [:])
            // The window's own button has another role.
            let e = (screen.structured?["elements"] as? [JSON] ?? []).first { $0["role"] as? String == "Button" && ($0["label"] as? String ?? "").has(button) }
            return e.map { (elementID($0["id"]), $0["label"] as? String ?? "") }
        }
        guard let player = try await label() else { return try await target.call("window_full_screen", ["on": on]) }
        let done = ToolOutput(on ? "The video is in full screen." : "The video is no longer in full screen.")
        if player.text.has(leaves) == on { return done }
        var id = player.id
        // It can take 3 seconds, and a second press before that would undo the first.
        for _ in 0..<2 {
            let pressed = try await target.call("click", ["id": id])
            if pressed.isError { return pressed }
            for _ in 0..<15 {
                try await Task.sleep(for: .milliseconds(200))
                guard let now = try await label() else { continue }
                // The player also words its label differently at times, so only the meaning counts.
                if now.text.has(leaves) == on { return done }
                id = now.id
            }
        }
        return ToolOutput("The full screen button was pressed, but the video did not change.", isError: true)
    }
}
