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
private func status() async throws -> Snapshot { try JSONDecoder().decode(Snapshot.self, from: Data(try await g.sh("curl -s --unix-socket ~/.axon/control.sock http://axon/status").utf8)) }
private func start(_ args: String = "") async throws {
    try await g.sh("pkill -x Axon; sleep 1; open /Applications/Axon.app --args \(args)")
    try await until("Axon", seconds: 20) { (try? await status().status) != nil }
}
/// The processor time of Axon and of the window server, in percent of one core.
private func cost(_ what: String, seconds: Int = 10) async throws {
    let t = try await g.sh(
        "s() { for p in Axon WindowServer; do ps -axo cputime=,comm= | grep \"/$p$\" | head -1 | awk '{n=split($1,a,\":\"); t=0; for(i=1;i<=n;i++) t=t*60+a[i]; print t}'; done; }; a=($(s)); sleep \(seconds); b=($(s)); echo \"Axon $(( (b[1]-a[1]) * 100 / \(seconds) ))% WindowServer $(( (b[2]-a[2]) * 100 / \(seconds) ))%\""
    )
    print("COST \(what): \(t.trimmed)")
}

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
        try await g.sh("(nohup /tmp/axon-testapp --stub-model >/tmp/stub.log 2>&1 &); rm -f /tmp/notes.txt; touch /tmp/notes.txt; open -a TextEdit /tmp/notes.txt; sleep 2")
        try await start("--demo")
        async let film: Void = screen(["record", shots.appendingPathComponent("overlay.mp4").path, "wait", "44000"])
        try await cost("the whole demo", seconds: 40)
        try await film
        #expect(try await g.sh("pgrep -x Axon | wc -l").trimmed == "1")
        #expect(try await g.front() == "TextEdit")
    }
    @Test func b_costsLittleAtRest() async throws {
        try await pause(3)
        try await cost("at rest")
        print(try await g.sh("sample Axon 3 2>/dev/null | sed -n '/Sort by top of stack/,/Binary Images/p' | head -14"))
        try await screen(["chord", "option+space", "wait", "1500"])
        try await cost("text field open")
        try await screen(["chord", "escape", "wait", "1000"])
    }
    @Test func b2_opensAndClosesOftenAndThenRests() async throws {
        let memory = "footprint -p Axon 2>/dev/null | grep -m1 -i footprint; true"
        try await cost("before", seconds: 5)
        print("MEMORY before:", try await g.sh(memory).trimmed)
        async let toggles: Void = screen((0..<20).flatMap { _ in ["chord", "option+space", "wait", "450"] })
        try await cost("opening and closing all the time", seconds: 8)
        try await toggles
        try await pause(3)
        try await cost("after that", seconds: 5)
        print("MEMORY after:", try await g.sh(memory).trimmed)
    }
    @Test func c_typingGoesIntoTheFieldAndLeavesTheAppInFront() async throws {
        try await screen(["chord", "option+space", "wait", "900"] + shot("field.png") + ["keys", "hello axon", "wait", "300"] + shot("field-typed.png"))
        #expect(try await g.front() == "TextEdit")
        try await screen(["chord", "escape", "wait", "900"] + shot("field-closed.png") + ["keys", "back in the app", "wait", "300"])
        let text = try await g.tree("TextEdit").text.lowercased()
        #expect(text.contains("back in the app") && !text.contains("hello axon"))
        // Keys that come right after the shortcut, before the glass is there.
        try await screen(["chord", "option+space", "keys", "open the calculator, please, and work out seven times nine", "wait", "300"] + shot("field-long.png") + ["chord", "return"])
        try await until("the typed request", seconds: 15) { try await status().request.contains("work out seven times nine") }
        try await until("its end", seconds: 30) { try await status().done }
        try await screen(["wait", "700"] + shot("field-result.png"))
        #expect(try await !g.tree("TextEdit").text.contains("seven times nine"))
        try await g.sh("pkill -x Calculator; open -a TextEdit")
        try await pause(10)
    }
    @Test func d_takesPastedRussianText() async throws {
        try await g.sh("LANG=en_US.UTF-8 pbcopy", "Открой калькулятор")
        try await screen(["chord", "option+space", "wait", "900", "chord", "cmd+v", "wait", "400"] + shot("field-russian.png") + ["chord", "return"])
        try await until("the pasted request", seconds: 15) { try await status().request.contains("Открой калькулятор") }
        try await until("its end", seconds: 30) {
            let s = try await status(); return s.done || s.step.isEmpty
        }
        try await pause(8)
    }
    @Test func d2_growsWithTheText() async throws {
        let long = "Clean up these notes and send them to the team:\n- The review moves to Thursday\n- Mara brings the new onboarding screens, and Jun has the numbers from last week\n- Lunch is at the usual place\n- Planning starts at four and runs for ninety minutes"
        try await g.sh("pkill -x Calculator; open -a TextEdit; pbcopy", long)
        async let film: Void = screen(
            ["record", shots.appendingPathComponent("field-grows.mp4").path, "wait", "500", "chord", "option+space", "keys", "find the last message from anna", "wait", "500"] + shot("grow-1.png")
                + ["keys", " about the trip and add the dates to my calendar", "wait", "600"] + shot("grow-2.png") + ["chord", "cmd+a", "chord", "cmd+v", "wait", "100"] + shot("grow-3.png") + ["wait", "800"]
                + shot("grow-4.png") + ["chord", "cmd+a", "chord", "delete", "wait", "800"] + shot("grow-5.png"))
        try await cost("typing, pasting and clearing", seconds: 7)
        try await film
        // A click on the glass stays in the field, and one right beside it reaches the window below.
        try await screen(["click", "1440", "195", "keys", "still here", "wait", "300"] + shot("grow-6.png") + ["chord", "cmd+a", "chord", "delete", "wait", "600"])
        #expect(try await g.front() == "TextEdit")
        try await screen(["click", "1820", "195", "wait", "900"] + shot("grow-7.png"))
        #expect(try await g.front() != "TextEdit")
        let notes = try await g.tree("TextEdit").text
        #expect(!notes.contains("still here") && !notes.contains("Clean up"))
        try await g.sh("open -a TextEdit")
    }
    @Test func e_saysThatAnotherAppOpensOnTheSameShortcut() async throws {
        try await g.sh("cp /tmp/axon-testapp /tmp/Launcher; (nohup /tmp/Launcher --launcher >/dev/null 2>&1 &); sleep 1")
        for _ in 0..<2 { // the launcher's panel opens and closes along with the field
            try await screen(["chord", "option+space", "wait", "1200", "chord", "option+space", "wait", "1200"])
        }
        try await screen(["wait", "500"] + shot("rival.png"))
        try await g.sh("pkill -x Launcher; true")
        try await pause(8)
    }
    @Test func f_followsTheSettingsForGlass() async throws {
        for (name, key) in [("solid", "reduceTransparency"), ("contrast", "increaseContrast")] {
            print(name, try await g.sh("defaults write com.apple.universalaccess \(key) -bool true 2>&1; defaults read com.apple.universalaccess \(key) 2>&1; true").trimmed)
            try await start("--demo")
            try await screen(["wait", "8000"] + shot("look-\(name).png"))
            try await g.sh("defaults delete com.apple.universalaccess \(key) 2>&1; true")
        }
    }
    @Test func z_cleansUp() async throws {
        let crashes = try await g.sh("ls ~/Library/Logs/DiagnosticReports | grep -i axon || true")
        #expect(crashes.trimmed.isEmpty)
        try await g.close()
    }
}

/// Switching between desktops and to an app in full screen. AXON_APPS can name other builds to compare, separated by commas.
@Suite(.serialized, .enabled(if: guestTests), .timeLimit(.minutes(10)))
struct DesktopSwitchTests {
    static let apps = ProcessInfo.processInfo.environment["AXON_APPS"]?.components(separatedBy: ",") ?? [root.appendingPathComponent("menubar/dist/Axon.app").path]
    /// The widths of Axon's windows on the desktop in view. The text field is the one of 452 points.
    private func windows() async throws -> [Int] {
        let t = try await g.sh(
            "osascript -l JavaScript -e 'ObjC.import(\"CoreGraphics\"); ObjC.deepUnwrap(ObjC.castRefToObject($.CGWindowListCopyWindowInfo(1, 0))).filter(w => w.kCGWindowOwnerName == \"Axon\").map(w => w.kCGWindowBounds.Width).join(\",\")'"
        )
        return t.trimmed.split(separator: ",").compactMap { Int($0) }
    }
    private func install(_ path: String) async throws {
        _ = try await Programs.run("rm", ["-rf", g.vm.workspace.appendingPathComponent("Axon.app").path])
        let r = try await Programs.run("cp", ["-Rc", path, g.vm.workspace.appendingPathComponent("Axon.app").path])
        try #require(r.code == 0, "\(r.stderr)")
        try await g.sh(
            "pkill -x Axon; sudo rm -rf /Applications/Axon.app; cp -R '/Volumes/My Shared Files/workspace/Axon.app' /Applications/ && defaults write dev.axon.app Listen -bool false")
        try await g.sh("bash", VMInit.grant("dev.axon.app"))
        try await g.sh("bash", VMInit.captureApproval("dev.axon.app"))
    }
    /// Sends what is in the field, and tells what Axon got.
    private func sent(_ what: String) async throws -> String {
        try await screen(["chord", "return", "wait", "1500"])
        let r = try await status().request
        print("GOT \(what): \(r)")
        try await until("its end", seconds: 30) { let s = try await status(); return s.done || s.step.isEmpty }
        try await pause(9)
        return r
    }
    @Test func a_boots() async throws {
        try await g.boot()
        try await g.fresh("TextEdit", "com.apple.TextEdit")
        try await g.sh("(nohup /tmp/axon-testapp --stub-model >/tmp/stub.log 2>&1 &); rm -f /tmp/notes.txt; touch /tmp/notes.txt; open -a TextEdit /tmp/notes.txt; sleep 2")
        // A second desktop, made as a person does it.
        try await screen(["chord", "ctrl+up", "wait", "1500", "move", "1440", "4", "wait", "1200"] + shot("spaces-0.png"))
        let dock = try await g.tree("Dock")
        print("DOCK", dock.text.prefix(1500))
        if let add = try? id(dock, "add desktop") { print(try await g.call("click", ["id": add]).text) } else { try await screen(["click", "2830", "110"]) }
        try await screen(["wait", "1000"] + shot("spaces-1.png") + ["chord", "escape", "wait", "1200"] + shot("spaces-2.png"))
    }
    @Test(arguments: Array(apps.enumerated()).map(\.offset)) func b_followsToAnotherDesktop(_ n: Int) async throws {
        func pic(_ s: String) -> [String] { shot("spaces-\(n)-\(s).png") }
        func say(_ what: String) async throws { print("STATE \(n) \(what): windows \(try await windows()), front \(try await g.front())") }
        try await install(Self.apps[n])
        try await start()
        try await g.sh("open -a TextEdit; sleep 1")
        try await say("at rest")
        try await screen(["chord", "ctrl+right", "wait", "1500"] + pic("rest"))
        try await say("at rest, desktop 2")
        try await screen(["chord", "ctrl+left", "wait", "1500"])
        // Half a request on one desktop, and the rest of it on the next.
        try await screen(["chord", "option+space", "wait", "900", "keys", "open the", "wait", "300"])
        try await say("typing")
        try await screen(["chord", "ctrl+right", "wait", "1500"] + pic("typed"))
        try await say("typing, desktop 2")
        #expect(try await windows().contains(452))
        try await screen(["keys", " calculator", "wait", "300"] + pic("typed-more"))
        #expect(try await sent("half and half").contains("open the calculator"))
        try await g.sh("pkill -x Calculator; true")
        // An empty field comes along too, and back.
        try await screen(["chord", "ctrl+left", "wait", "1200", "chord", "option+space", "wait", "900", "chord", "ctrl+right", "wait", "1500"] + pic("empty"))
        try await say("empty, desktop 2")
        try await screen(["chord", "ctrl+left", "wait", "1500", "keys", "open notes", "wait", "300"] + pic("empty-back"))
        try await say("back on desktop 1")
        #expect(try await sent("after two switches").contains("open notes"))
        try await g.sh("pkill -x Notes; true")
        #expect(try await !g.tree("TextEdit").text.contains("open"))
        // Somebody who went back to their app with a click keeps typing there, also after a switch.
        try await g.sh("open -a TextEdit; sleep 1")
        try await screen(["chord", "option+space", "wait", "900", "keys", "half", "wait", "300", "click", "1000", "700", "wait", "800"])
        try await screen(["chord", "ctrl+right", "wait", "1500", "chord", "ctrl+left", "wait", "1500", "keys", "mine", "wait", "300"] + pic("left"))
        #expect(try await g.tree("TextEdit").text.lowercased().contains("mine"))
    }
    @Test(arguments: Array(apps.enumerated()).map(\.offset)) func c_followsWhileAxonWorks(_ n: Int) async throws {
        func pic(_ s: String) -> [String] { shot("spaces-\(n)-\(s).png") }
        if Self.apps.count > 1 { try await install(Self.apps[n]) }
        try await g.sh("open -a TextEdit; sleep 1")
        try await start("--demo")
        try await until("the question", seconds: 30) { try await windows().contains(360) }
        try await screen(["chord", "ctrl+right", "wait", "1000"] + pic("question"))
        print("STATE \(n) question, desktop 2: windows \(try await windows())")
        try await screen(["chord", "ctrl+left", "wait", "300", "chord", "option+space", "wait", "700", "keys", "wait", "chord", "ctrl+right", "wait", "1200"] + pic("busy"))
        print("STATE \(n) typing while it works, desktop 2: windows \(try await windows())")
        #expect(try await windows().contains(452))
        try await screen(["chord", "escape", "wait", "600", "chord", "ctrl+left", "wait", "1000"])
    }
    @Test(arguments: Array(apps.enumerated()).map(\.offset)) func d_followsToAnAppInFullScreen(_ n: Int) async throws {
        func pic(_ s: String) -> [String] { shot("spaces-\(n)-\(s).png") }
        if Self.apps.count > 1 { try await install(Self.apps[n]) }
        try await g.fresh("TextEdit", "com.apple.TextEdit") // otherwise it may come back in full screen
        try await start()
        try await g.sh("echo > /tmp/notes.txt; open -a TextEdit /tmp/notes.txt; sleep 2")
        try await screen(["chord", "ctrl+cmd+f", "wait", "2500"] + pic("full"))
        let height = try await g.sh(
            "osascript -l JavaScript -e 'ObjC.import(\"CoreGraphics\"); Math.max(...ObjC.deepUnwrap(ObjC.castRefToObject($.CGWindowListCopyWindowInfo(1, 0))).filter(w => w.kCGWindowOwnerName == \"TextEdit\").map(w => w.kCGWindowBounds.Height))'"
        ).trimmed
        print("STATE \(n) full screen: TextEdit is \(height) points high")
        try #require((Int(height) ?? 0) > 850)
        try await screen(["chord", "option+space", "wait", "900", "keys", "open", "wait", "300"] + pic("full-typed"))
        // The way to the desktop and back.
        for (i, way) in ["ctrl+left", "ctrl+right"].enumerated() {
            try await screen(["chord", way, "wait", "2000"] + pic("full-switch-\(i)"))
            print("STATE \(n) full screen, switch \(i): windows \(try await windows()), front \(try await g.front())")
            #expect(try await windows().contains(452))
        }
        try await screen(["keys", " notes", "wait", "300"] + pic("full-more"))
        #expect(try await sent("in full screen").contains("open notes"))
        try await g.sh("pkill -x Notes; pkill -x TextEdit; sleep 2; true")
    }
    @Test func z_cleansUp() async throws {
        #expect(try await g.sh("ls ~/Library/Logs/DiagnosticReports | grep -i axon || true").trimmed.isEmpty)
        try await g.close()
    }
}
