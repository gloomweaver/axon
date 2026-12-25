import Foundation
import Testing

@testable import AxonEngine

private let g = Guest("axon-overlay")
private func screen(_ steps: [String]) async throws {
    guard let u = g.box.peekURL() else { throw AxonError("No VNC address") }
    let r = try await Programs.run(root.appendingPathComponent("menubar/.build/release/axon-vnc").path, [u] + steps)
    if r.code != 0 { throw AxonError(r.stderr) }
}
private func shot(_ name: String) -> [String] { ["shot", shots.appendingPathComponent(name).path] }

/// The overlay on a guest's real screen, with real Liquid Glass, keys and clicks.
@Suite(.serialized, .enabled(if: guestTests), .timeLimit(.minutes(6)))
struct OverlayTests {
    @Test func a_startsAndPlaysTheDemo() async throws {
        try await g.boot()
        _ = try await Programs.run("rm", ["-rf", g.vm.workspace.appendingPathComponent("Axon.app").path])
        let r = try await Programs.run("cp", ["-Rc", root.appendingPathComponent("menubar/dist/Axon.app").path, g.vm.workspace.path])
        try #require(r.code == 0, "\(r.stderr)")
        try await g.sh(
            "pkill -x Axon; sudo rm -rf /Applications/Axon.app; cp -R '/Volumes/My Shared Files/workspace/Axon.app' /Applications/ && defaults write dev.axon.app Listen -bool false")
        try await g.sh("bash", VMInit.grant("dev.axon.app"))
        try await g.sh("bash", VMInit.captureApproval("dev.axon.app"))
        try await g.fresh("TextEdit", "com.apple.TextEdit")
        try await g.sh("rm -f /tmp/notes.txt; touch /tmp/notes.txt; open -a TextEdit /tmp/notes.txt; sleep 2; open /Applications/Axon.app --args --demo")
        try await screen(["record", shots.appendingPathComponent("overlay.mp4").path, "wait", "42000"])
        #expect(try await g.sh("pgrep -x Axon | wc -l").trimmed == "1")
        #expect(try await g.front() == "TextEdit")
    }
    @Test func b_typingGoesIntoTheFieldAndLeavesTheAppInFront() async throws {
        try await screen(["chord", "option+space", "wait", "900"] + shot("field.png") + ["keys", "hello axon", "wait", "300"] + shot("field-typed.png"))
        #expect(try await g.front() == "TextEdit")
        try await screen(["chord", "escape", "wait", "900"] + shot("field-closed.png") + ["keys", "back in the app", "wait", "300"])
        let text = try await g.tree("TextEdit").text.lowercased()
        #expect(text.contains("back in the app") && !text.contains("hello axon"))
        #expect(try await g.sh("pgrep -x Axon | wc -l").trimmed == "1")
    }
    @Test func z_cleansUp() async throws {
        let crashes = try await g.sh("ls ~/Library/Logs/DiagnosticReports | grep -i axon || true")
        #expect(crashes.trimmed.isEmpty)
        try await g.sh("top -l 2 -s 3 -pid $(pgrep -x Axon) -stats cpu,mem | tail -1")
        try await g.close()
    }
}
