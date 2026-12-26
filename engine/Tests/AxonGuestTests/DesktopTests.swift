import Foundation
import Testing

@testable import AxonEngine

private let g = Guest("axon-ui")
private let driver = "/Applications/CuaDriver.app/Contents/MacOS/cua-driver"
private final class Shared: @unchecked Sendable { var hidden: CuaDesktop!, linux: ToolClient!, bridge: Helper? }
private let shared = Shared()
private let linuxBox = LinuxSandbox(session: "axon-linux-mac", workspace: Config.state.appendingPathComponent("axon-linux-mac-workspace"))
// Buttons of the question panel for a one-line question on the guest's 2880 x 1800 screen.
private let allow = ["click", "1662", "323"], deny = ["click", "1481", "323"]

private func api(_ route: String, _ body: JSON? = nil) async throws -> Data {
    Data(try await g.sh("curl -s --unix-socket ~/.axon/control.sock \(body == nil ? "" : "-X POST -d @-") http://axon\(route)", body.map(json)).utf8)
}
@discardableResult
private func sees(_ what: String, seconds: Double = 20, _ ok: (Snapshot) -> Bool) async throws -> Snapshot {
    var last: Snapshot?
    do {
        try await until(what, seconds: seconds) {
            last = try? JSONDecoder().decode(Snapshot.self, from: try await api("/status")); return last.map(ok) ?? false
        }
    } catch { throw AxonError("\(error). Last: \(String(describing: last))") }
    return last!
}
private func screen(_ steps: [String]) async throws {
    guard let u = g.box.peekURL() else { throw AxonError("No VNC address") }
    let r = try await Programs.run(root.appendingPathComponent("menubar/.build/release/axon-vnc").path, [u] + steps)
    if r.code != 0 { throw AxonError(r.stderr) }
}
private func shot(_ name: String) -> [String] { ["shot", shots.appendingPathComponent(name).path] }

/// Axon.app as a person would run it, driving the guest's own desktop as host_current. Clicks and shortcuts
/// arrive over VNC, like real input. Then the hidden display, with cua-driver in the guest.
@Suite(.serialized, .enabled(if: guestTests), .timeLimit(.minutes(6)))
struct DesktopTests {
    @Test func a_startsTheApp() async throws {
        try await g.boot()
        // The shared folder carries the app: it is too large for the guest agent's stdin.
        _ = try await Programs.run("rm", ["-rf", g.vm.workspace.appendingPathComponent("Axon.app").path])
        let r = try await Programs.run("cp", ["-Rc", root.appendingPathComponent("menubar/dist/Axon.app").path, g.vm.workspace.path])
        try #require(r.code == 0, "\(r.stderr)")
        try await g.sh(
            "pkill -x Axon; pkill -f stub-model; sudo rm -rf /Applications/Axon.app; cp -R '/Volumes/My Shared Files/workspace/Axon.app' /Applications/ && defaults write dev.axon.app Listen -bool false"
        )
        try await g.sh("bash", VMInit.grant("dev.axon.app"))
        try await g.sh("bash", VMInit.captureApproval("dev.axon.app"))
        try await g.fresh("TextEdit", "com.apple.TextEdit")
        try await g.sh("(nohup /tmp/axon-testapp --stub-model >/tmp/stub.log 2>&1 &); touch /tmp/notes.txt; open -a TextEdit /tmp/notes.txt; sleep 2; open /Applications/Axon.app")
        try await sees("the app running", seconds: 30) { $0.status == .idle }
    }
    @Test func startingTheAppLeavesTheFocusAlone() async throws {
        #expect(try await g.front() == "TextEdit")
        try await screen(shot("idle.png"))
    }
    @Test func asksBeforeAShellCommandAndRunsItOnlyAfterAllow() async throws {
        try await g.sh("rm -f ~/proof; open -a TextEdit")
        _ = try await api("/task", ["text": "shell: echo yes > ~/proof"])
        try await sees("thinking") { $0.status == .thinking }
        try await screen(shot("thinking.png"))
        try await sees("a question") { $0.status == .confirming }
        #expect(try await g.sh("ls ~/proof 2>/dev/null || echo none").contains("none"))
        try await screen(["wait", "500"] + shot("confirming.png"))
        #expect(try await g.front() == "TextEdit")
        try await screen(allow)
        #expect(try await sees("the end of the task") { $0.status == .idle }.last.contains("Finished"))
        #expect(try await g.sh("cat ~/proof").contains("yes"))
        #expect(try await g.front() == "TextEdit") // the panel took a click, not the focus
    }
    @Test func dontAllowStopsTheCommand() async throws {
        try await g.sh("rm -f ~/proof")
        _ = try await api("/task", ["text": "shell: echo yes > ~/proof"])
        try await sees("a question") { $0.status == .confirming }
        try await screen(["wait", "400"] + deny)
        #expect(try await sees("the end of the task") { $0.status == .idle }.last.contains("declined"))
        #expect(try await g.sh("ls ~/proof 2>/dev/null || echo none").contains("none"))
    }
    @Test func clicksPassThroughTheLogo() async throws {
        try await g.sh("open -a TextEdit"); try await pause(0.5)
        try await g.sh("open -a Finder"); try await pause(0.8)
        #expect(try await g.front() == "Finder")
        // TextEdit's title bar lies under the logo.
        try await screen(shot("click-through.png") + ["click", "1392", "136", "wait", "600"])
        #expect(try await g.front() == "TextEdit")
    }
    @Test func axonsOwnScreenshotsLeaveTheLogoOut() async throws {
        let s = try ok(try await g.call("screenshot", ["window_only": false]))
        let image = try #require(s.images.first)
        try #require(Data(base64Encoded: image)).write(to: shots.appendingPathComponent("axon-sees.png"))
        try await screen(shot("person-sees.png"))
    }
    @Test func showsItsStepsAndItsOwnPointerAndLeavesTheCursorAlone() async throws {
        try await g.sh("pkill -x Calculator; true")
        let cursor = try await g.pointer()
        _ = try await api("/task", ["text": "press: 1, 2, Multiply, 7, Equals in Calculator"])
        try await sees("the request") { $0.step.hasPrefix("“press") }
        try await sees("the gist of the reasoning") { $0.step == "Thinking…" && $0.gist == "I need to open Calculator first" }
        try await screen(shot("step-thinking.png"))
        try await sees("the first press") { $0.step == "Pressing 1 in Calculator" }
        try await screen(["wait", "150"] + shot("step-pressing.png"))
        try await sees("the last press") { $0.step == "Pressing Equals in Calculator" }
        let seen = try ok(try await g.call("screenshot", ["window_only": false]))
        let image = try #require(seen.images.first)
        try #require(Data(base64Encoded: image)).write(to: shots.appendingPathComponent("step-axon-sees.png"))
        #expect(try await sees("the result") { $0.status == .idle }.step == "Pressed 5 buttons in Calculator.")
        try await screen(shot("step-result.png"))
        #expect(try await g.tree("Calculator").text.has(#"\b84\b"#))
        #expect(try await g.pointer() == cursor)
        try await sees("the end of the line") { $0.step.isEmpty }
    }
    @Test func theShortcutEndsARunningCommandAndMutes() async throws {
        _ = try await api("/task", ["text": "shell: sleep 47"])
        try await sees("a question") { $0.status == .confirming }
        try await screen(["wait", "400"] + allow)
        try await until("the command") { try await g.sh("pgrep -f '^sleep 47' || true").has("\\d") }
        try await screen(shot("acting.png") + ["chord", "cmd+shift+escape"])
        #expect(try await sees("stopped", seconds: 5) { $0.status == .stopped }.muted)
        try await screen(["wait", "500"] + shot("stopped.png"))
        #expect(try await !g.sh("pgrep -f '^sleep 47' || true").has("\\d"))
        _ = try await api("/mute", ["muted": false])
    }
    @Test func peekPassesClicksAndKeysIntoTheSandbox() async throws {
        try await g.sh("open -a Finder"); try await pause(0.5)
        try await g.sh("open -a TextEdit"); try await pause(1)
        try await screen(["peekclick", "800", "700", "wait", "300", "peekkeys", "peek works", "wait", "300"] + shot("peek.png"))
        // TextEdit capitalizes the first word of a sentence.
        try await until("the typed text") { try await g.tree("TextEdit").text.lowercased().contains("peek works") }
    }
    @Test func theAppStartsAgainAfterACrash() async throws {
        try await g.sh("pkill -9 -x Axon"); try await pause(1)
        try await g.sh("open /Applications/Axon.app")
        try await sees("the app running again") { $0.status == .idle }
        // A second copy steps aside.
        try await g.sh("open -n /Applications/Axon.app"); try await pause(2)
        #expect(try await g.sh("pgrep -x Axon | wc -l").trimmed == "1")
    }
    @MainActor @Test func speechBecomesTextInTheFocusedAppWithoutTheModel() async throws {
        struct NoModel: Brain {
            func chat(_: [Message], tools _: [Tool]) async throws -> Message { throw AxonError("The model was asked.") }
            func look(_: String, _: String) async throws -> String { throw AxonError("The model was asked.") }
        }
        try await g.sh("open -a TextEdit"); try await pause(0.8)
        let quiet: PCM = (0..<24_000).map { _ in Int16.random(in: -3...3) }
        var pcm = quiet
        for t in ["Axon, dictate", "Hello from the microphone.", "Stop dictation."] {
            let f = g.vm.workspace.appendingPathComponent("say.wav")
            _ = try await Programs.run("say", ["-v", "Samantha", "-o", f.path, "--data-format=LEI16@16000", t])
            pcm += try Wav.decode(Data(contentsOf: f)) + quiet
        }
        let e = Engine(mode: .hostCurrent, sandbox: g.box, brain: NoModel()) { _, _ in try await g.open() }
        var log: [String] = []
        e.onLog = { log.append($0) }
        let all = pcm
        try await e.listen(
            to: AsyncStream { k in
                for i in stride(from: 0, to: all.count - Embedder.chunk, by: Embedder.chunk) { k.yield(Array(all[i..<i + Embedder.chunk])) }
                k.finish()
            }, chime: false)
        await e.close()
        #expect(log.isEmpty)
        try await until("the dictated text") { try await g.tree("TextEdit").text.contains("Hello from the microphone") }
    }

    // The hidden display. AXON_CUA_ARCHIVE names the cua-driver release archive.
    private func openHidden() async throws -> CuaDesktop {
        try await CuaDesktop.hidden(cua: try await MCPClient.stdio("tart", ["exec", "-i", g.name, driver, "mcp", "--legacy-mcp"]), own: try await g.open())
    }

    @Test func hidden1_calculatesWhileThePointerAndFocusStayPut() async throws {
        let archive = try #require(ProcessInfo.processInfo.environment["AXON_CUA_ARCHIVE"], "Set AXON_CUA_ARCHIVE to cua-driver-rs-0.86.0-darwin-arm64.tar.gz.")
        let copy = g.vm.workspace.appendingPathComponent("cua.tar.gz")
        try? FileManager.default.removeItem(at: copy)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: archive), to: copy)
        try await g.sh(
            "pkill -x Axon; pkill -f cua-driver; rm -rf /tmp/cua; mkdir /tmp/cua && tar -C /tmp/cua -xzf '/Volumes/My Shared Files/workspace/cua.tar.gz' && sudo rm -rf /Applications/CuaDriver.app && sudo cp -R /tmp/cua/*/CuaDriver.app /Applications/ && \(driver) telemetry disable"
        )
        try await g.sh("bash", VMInit.grant("com.trycua.driver"))
        try await g.sh("bash", VMInit.captureApproval("com.trycua.driver"))
        try await g.fresh("TextEdit", "com.apple.TextEdit")
        try await g.sh("pkill -x Calculator; sleep 0.5; open -a TextEdit /tmp/notes.txt; sleep 2; open -a TextEdit; sleep 0.5")
        shared.hidden = try await openHidden()
        let v = shared.hidden!, p = try await g.pointer()
        #expect(try await g.front() == "TextEdit")
        _ = try ok(try await v.call("open_app", ["name": "Calculator"]))
        for key in ["1", "2", "Multiply", "7", "Equals"] { _ = try ok(try await v.call("click", ["id": try id(try ok(try await v.call("get_ui_tree", [:])), key, "Button")])) }
        #expect(try ok(try await v.call("get_ui_tree", [:])).text.has(#"\b84\b"#))
        #expect(try await g.pointer() == p)
        #expect(try await g.front() == "TextEdit")
    }
    @Test func hidden2_typesIntoItsOwnCopyOfAnAppThePersonIsUsing() async throws {
        let v = shared.hidden!
        _ = try ok(try await g.call("type", ["id": try id(try await g.tree("TextEdit"), nil, "TextArea"), "text": "the person's own words", "replace": true]))
        _ = try ok(try await v.call("open_app", ["name": "TextEdit"]))
        let t = try ok(try await v.call("get_ui_tree", [:]))
        #expect(!t.text.contains("own words"))
        _ = try ok(try await v.call("type", ["id": try id(t, nil, "TextArea"), "text": "written in the background"]))
        #expect(try ok(try await v.call("get_ui_tree", [:])).text.contains("written in the background"))
        _ = try ok(try await v.call("hotkey", ["keys": "cmd+a"]))
        #expect(try await v.call("click", ["id": 1]).text.contains("not on the newest screen"))
        let after = try ok(try await g.call("get_ui_tree"))
        #expect(after.text.contains("own words") && !after.text.contains("in the background"))
    }
    @Test func hidden3_takesAPictureOfAHiddenWindow() async throws {
        let s = try ok(try await shared.hidden.call("screenshot", ["app_name": "Calculator"]))
        let image = try #require(s.images.first), png = try #require(Data(base64Encoded: image))
        try png.write(to: shots.appendingPathComponent("hidden-calculator.png"))
        #expect(png.count > 5000)
    }
    @MainActor @Test func hidden4_aRealModelWorksThereAndShellCommandsStillAsk() async throws {
        let e = Engine(mode: .hostVirtual, sandbox: g.box) { _, _ in try await self.openHidden() }
        e.onLog = { print("  \($0)") }
        var asked: [String] = []
        e.ask = {
            asked.append($0); return false
        }
        let p = try await g.pointer(), a = Int.random(in: 12...91), b = Int.random(in: 3...9)
        #expect(try await e.run("Use the Calculator app to work out \(a) times \(b) and tell me the result.").contains("\(a * b)"))
        #expect(try await g.pointer() == p)
        #expect(try await g.front() == "TextEdit")
        #expect(asked.isEmpty)
        try await e.run("Use the shell to run the command: date")
        #expect(asked.first?.contains("Run a shell command") == true)
        await e.close()
    }
    // The Linux sandbox's windows on this guest's desktop. macOS guests cannot run VMs, so the Linux VM runs
    // beside it, and the protocol goes through both guest agents.
    @Test func linux1_opensAsItsOwnWindowAndTakesNoFocus() async throws {
        try await g.sh(
            "rm -f /tmp/axon-linux-view; cat > /tmp/axon-linux-view && chmod +x /tmp/axon-linux-view", Data(contentsOf: root.appendingPathComponent("menubar/.build/release/axon-linux-view")))
        if !keep { try await linuxBox.destroy() }
        shared.linux = try await linuxBox.connect()
        try await g.sh("rm -f /tmp/x.in /tmp/x.out; mkfifo /tmp/x.in /tmp/x.out; (nohup /tmp/axon-linux-view sh -c 'cat /tmp/x.in & cat > /tmp/x.out' >/tmp/view.log 2>&1 &); open -a TextEdit")
        let c = linuxBox.windowsCommand, linux = ([c.program] + c.args).map(shellQuote).joined(separator: " ")
        let mac = (["ssh"] + (try await g.box.tart.ssh(g.name))).map(shellQuote).joined(separator: " ")
        shared.bridge = try Helper(
            "sh",
            [
                "-c",
                "t=$(mktemp -d); mkfifo $t/a $t/b; trap 'kill 0' TERM; \(linux) < $t/a > $t/b & \(mac) 'cat > /tmp/x.in' < $t/b & \(mac) 'cat /tmp/x.out' > $t/a & wait",
            ])
        _ = try ok(try await shared.linux.call("open_app", ["name": "Calculator"]))
        let f = try await linuxWindow(360)
        #expect(f.height > 400)
        #expect(try await g.front() == "TextEdit")
        try await pause(1)
        try await screen(shot("linux-window.png"))
    }
    @Test func linux2_clicksAndKeysReachTheApp() async throws {
        let f = try await linuxWindow(360)
        try await screen(at(f, 43, 319) + ["wait", "400", "keys", "8"])
        try await until("78 in the Linux calculator") { try ok(try await shared.linux.call("get_ui_tree", [:])).text.contains("\"78\"") }
    }
    @Test func linux3_movesByItsOwnTitleBar() async throws {
        // The Mac's own Calculator is left from an earlier test, and windows stick to each other's edges for a moment.
        try await g.sh("pkill -x Calculator; sleep 1; true")
        // There and back: Linux may answer while the pointer moves or after the button is up.
        for (dx, dy) in [(-200, 50), (200, -50), (-200, 50), (200, -50), (-200, 50)] {
            let f = try await linuxWindow(360), a = at(f, 97, 22), x = Int(a[1])!, y = Int(a[2])!
            try await screen(["drag", "\(x)", "\(y)", "\(x + dx * 2)", "\(y + dy * 2)", "wait", "300"])
            var n = f
            do {
                try await until("the window \(dx) points across") {
                    n = try await linuxWindow(360); return abs(n.minX - f.minX - CGFloat(dx)) < 8 && abs(n.minY - f.minY - CGFloat(dy)) < 8 && n.size == f.size
                }
            } catch {
                try await screen(shot("linux-move.png"))
                throw AxonError("\(error). It went from \(f) to \(n)")
            }
        }
    }
    @Test func linux4_resizesFromItsCorner() async throws {
        _ = try ok(try await shared.linux.call("open_app", ["name": "Text Editor"]))
        let f = try await linuxWindow(700), a = at(f, f.width - 3, f.height - 3), x = Int(a[1])!, y = Int(a[2])!
        try await screen(at(f, 300, 200) + ["wait", "300", "drag", "\(x)", "\(y)", "\(x - 200)", "\(y - 100)", "wait", "300"])
        let small = try await linuxWindow(600)
        #expect(abs(small.width - f.width + 100) < 8 && abs(small.height - f.height + 50) < 8)
        try await until("the same size in Linux") {
            try await shared.linux.call("run_shell", ["cmd": "xwininfo -display :100 -root -tree"]).text.contains("\(Int(small.width) * 2)x\(Int(small.height) * 2)")
        }
    }
    @Test func linux5_sharesTheClipboard() async throws {
        try await g.sh("printf 'copied on the Mac' | pbcopy; open -a TextEdit; sleep 0.5")
        let f = try await linuxWindow(600)
        try await screen(at(f, 550, 400) + ["wait", "500", "chord", "cmd+v", "wait", "300"] + shot("linux-paste.png"))
        try await until("the pasted text") { try ok(try await shared.linux.call("get_ui_tree", [:])).text.contains("copied on the Mac") }
        try await screen(["keys", " and linux", "wait", "200", "chord", "cmd+a", "chord", "cmd+c", "wait", "400"] + shot("linux-windows.png"))
        try await until("the text back on the Mac") { try await g.sh("pbpaste").contains("copied on the Mac and linux") }
    }
    @Test func linux6_resizesFromJustOutsideItsEdge() async throws {
        let f = try await linuxWindow(600), y = Int(f.midY * 2), x = Int(f.maxX * 2) + 2
        try await screen(["drag", "\(x)", "\(y)", "\(x + 160)", "\(y)", "wait", "300"])
        let n = try await linuxWindow(680)
        #expect(n.height == f.height && n.minX == f.minX)
        try await sizeInLinux(n.size)
    }
    @Test func linux7_itsMaximizeButtonMeansFullScreen() async throws {
        let f = try await linuxWindow(680)
        try await screen(at(f, f.width - 59, 23) + ["wait", "2000"])
        try await sizeInLinux(CGSize(width: 1440, height: 900))
        try await screen(["click", "1400", "900", "wait", "300", "chord", "cmd+a", "keys", "typed in full screen", "wait", "300"] + shot("linux-full-screen.png"))
        try await until("the typed text") { try ok(try await shared.linux.call("get_ui_tree", [:])).text.contains("typed in full screen") }
        try await screen(["chord", "ctrl+cmd+f", "wait", "2000"])
        #expect(try await linuxWindow(680) == f)
        try await sizeInLinux(f.size)
    }
    @Test func linux8_aDoubleClickFillsTheScreenAndBack() async throws {
        let f = try await linuxWindow(680), twice = ["doubleclick"] + at(f, 130, 12).dropFirst()
        try await screen(twice + ["wait", "1000"])
        let big = try await linuxWindow(1440), again = ["doubleclick"] + at(big, 130, 12).dropFirst()
        try await sizeInLinux(big.size)
        try await screen(again + ["wait", "1000"])
        let back = try await linuxWindow(680)
        #expect(back == f)
        // A window that still believed it is maximized would refuse this.
        let x = Int(f.maxX * 2) + 2, y = Int(f.midY * 2)
        try await screen(["drag", "\(x)", "\(y)", "\(x + 80)", "\(y)", "wait", "300"])
        try await sizeInLinux(try await linuxWindow(720).size)
    }
    @Test func linux9_theAgentsClickLandsAfterAResize() async throws {
        let f = try await linuxWindow(720)
        let before = try ok(try await shared.linux.call("get_ui_tree", [:])), menu = try id(before, "Main menu")
        let x = Int(f.maxX * 2) + 2, y = Int(f.midY * 2)
        try await screen(["drag", "\(x)", "\(y)", "\(x - 200)", "\(y)", "wait", "300"]) // the button moves with the right edge
        func windows() async throws -> Int { try await shared.linux.call("run_shell", ["cmd": "xwininfo -display :100 -root -tree"]).text.components(separatedBy: "(\"gnome-text-editor\"").count }
        let closed = try await windows()
        _ = try ok(try await shared.linux.call("click", ["id": menu]))
        try await until("the open menu") { try await windows() > closed }
        try await screen(shot("linux-after-resize.png"))
    }
    private func sizeInLinux(_ s: CGSize) async throws {
        try await until("\(s) in Linux") {
            try await shared.linux.call("run_shell", ["cmd": "xwininfo -display :100 -root -tree"]).text.contains("\(Int(s.width) * 2)x\(Int(s.height) * 2)")
        }
    }
    /// The frame, in points from the top left, of the Linux window with this width.
    private func linuxWindow(_ width: CGFloat) async throws -> CGRect {
        var found: CGRect?
        try await until("a Linux window \(width) points wide", seconds: 30) {
            let list = try await g.sh(
                "osascript -l JavaScript -e 'ObjC.import(\"CoreGraphics\"); JSON.stringify(ObjC.deepUnwrap(ObjC.castRefToObject($.CGWindowListCopyWindowInfo(1, 0))).filter(w => w.kCGWindowOwnerName == \"axon-linux-view\").map(w => w.kCGWindowBounds))'"
            )
            let all = try JSONSerialization.jsonObject(with: Data(list.utf8)) as? [[String: Double]] ?? []
            found = all.map { CGRect(x: $0["X"]!, y: $0["Y"]!, width: $0["Width"]!, height: $0["Height"]!) }.first { abs($0.width - width) < 12 }
            return found != nil
        }
        return found!
    }
    /// A click at this point of a window, in the pixels of the guest's screen.
    private func at(_ f: CGRect, _ x: CGFloat, _ y: CGFloat) -> [String] { ["click", "\(Int((f.minX + x) * 2))", "\(Int((f.minY + y) * 2))"] }

    @Test func z_cleansUp() async throws {
        shared.bridge = nil
        await shared.linux?.close()
        await shared.hidden?.close()
        if !keep { try await linuxBox.destroy() }
        try await g.close()
    }
}
