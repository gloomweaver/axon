import Foundation
import Testing

@testable import AxonEngine

private let g = Guest("axon-test")

/// The daemon in a guest, then the whole loop with a real model. Effects are checked outside the agent.
@Suite(.serialized, .enabled(if: guestTests), .timeLimit(.minutes(6)))
struct SandboxTests {
    @Test func a_boots() async throws {
        try await g.boot()
        // Without this, apps reopen what the last test left behind.
        try await g.sh("defaults write -g ApplePersistenceIgnoreState -bool true; defaults write -g NSQuitAlwaysKeepsWindows -bool false")
    }
    /// A program started from a background shell is not allowed to activate itself, so Axon does it.
    private func bringToFront() async throws {
        _ = try ok(try await g.call("open_app", ["name": "axon-testapp"]))
        #expect(try await g.front() == "axon-testapp")
    }

    @Test(arguments: [nil, "Bearer wrong"]) func refusesCallersWithoutTheSessionToken(_ auth: String?) async throws {
        var r = URLRequest(url: try await g.box.start().url)
        r.httpMethod = "POST"; r.httpBody = Data("{}".utf8)
        if let auth { r.setValue(auth, forHTTPHeaderField: "Authorization") }
        #expect((try await URLSession.shared.data(for: r).1 as? HTTPURLResponse)?.statusCode == 401)
    }
    @Test func readsTheTreeAndClicksAButton() async throws {
        try await g.launch()
        let t = try await g.tree()
        #expect(t.text.contains("Button \"Increment\"") && t.text.contains("Button \"Unavailable\" (disabled)"))
        #expect(t.structured?["empty"] as? Bool == false)
        let i = try id(t, "Increment")
        _ = try await g.call("click", ["id": i]); _ = try await g.call("click", ["id": "\(i)"])
        #expect(try await g.events() == ["ready", "count 1", "count 2"])
        let again = try await g.tree()
        #expect(again.text.contains("Count: 2"))
        #expect(try id(again, "Increment") == i)
    }
    @Test func refusesADisabledButtonAndAStaleID() async throws {
        try await g.launch()
        let t = try await g.tree(), old = try id(t, "Increment")
        #expect(try await g.call("click", ["id": try id(t, "Unavailable")]).isError)
        #expect(try await g.call("type", ["id": old, "text": "x"]).text.contains("does not take text"))
        try await g.launch()
        let r = try await g.call("click", ["id": old])
        #expect(r.isError && r.text.contains("gone"))
        #expect(try await g.events() == ["ready"])
    }
    @Test func typesAppendsAndReplacesText() async throws {
        try await g.launch()
        let f = try id(try await g.tree(), "Name", "TextField")
        func value() async throws -> String? { try await g.tree().text.match(#"TextField "Name" value="(.*?)""#)?[1] }
        _ = try ok(try await g.call("type", ["id": f, "text": "Привет"]))
        _ = try await g.call("type", ["id": f, "text": " 👋 ok"])
        #expect(try await value() == "Привет 👋 ok")
        _ = try await g.call("type", ["id": f, "text": "new", "replace": true])
        #expect(try await value() == "new")
    }
    @Test func refusesPasswordFieldsInTheSandboxToo() async throws {
        try await g.launch()
        let r = try await g.call("type", ["id": try id(try await g.tree(), "Secret"), "text": "pa55-wörd"])
        #expect(r.isError && r.text.contains("password field"))
        #expect(try await g.events() == ["ready"])
    }
    /// Presses Send in an app that shows the effect after 6 s, then tries again, as a model does when nothing seems to happen.
    @MainActor @Test func aSlowSendIsPressedOnlyOnce() async throws {
        final class Impatient: Brain {
            var seen: [String] = []
            func look(_: String, _: String) async throws -> String { "" }
            func chat(_ m: [Message], tools _: [Tool]) async throws -> Message {
                seen.append(m.last!.content)
                let send = m.map(\.content).joined().match(#"#(\d+) Button "Send""#)?[1] ?? ""
                switch seen.count {
                case 1: return Message(role: "assistant", content: "", calls: [ToolCall("get_ui_tree", ["app_name": "axon-testapp"])])
                case 2: return Message(role: "assistant", content: "", calls: [ToolCall("click", ["id": send]), ToolCall("click", ["id": send])])
                case 3: return Message(role: "assistant", content: "", calls: [ToolCall("click", ["id": send])])
                default: return Message(role: "assistant", content: "done")
                }
            }
        }
        try await g.launch("--slow")
        let brain = Impatient(), e = Engine(mode: .vmMacOS, sandbox: g.box, brain: brain) { _, _ in try await g.open() }
        try await e.run("send it")
        await e.close()
        #expect(try await g.events() == ["ready", "sent"])
        #expect(brain.seen[3].contains("already sent once"))
    }
    @Test func fallsBackToTheMouse() async throws {
        try await g.launch()
        let before = try await g.pointer()
        #expect(try await g.call("click", ["id": try id(try await g.tree(), "Mouse target")]).text.contains("with the mouse"))
        #expect(try await g.pointer() == before) // the person's cursor went back
        try await until("the mouse click") { try await g.events().contains("mouseonly") }
    }
    @Test func opensAModalDialogWithoutHanging() async throws {
        try await g.launch()
        _ = try await g.call("click", ["id": try id(try await g.tree(), "Ask")])
        _ = try await g.call("click", ["id": try id(try await g.tree(), "Yes")])
        try await until("the answer") { try await g.events().contains { $0.hasPrefix("answer") } }
        #expect(try await g.events().filter { $0.hasPrefix("answer") } == ["answer yes"])
    }
    @Test func sendsAShortcutToTheFrontApp() async throws {
        try await g.launch()
        _ = try await g.call("open_app", ["name": "Finder"])
        try await bringToFront()
        _ = try await g.call("hotkey", ["keys": "cmd+p"])
        try await until("the shortcut") { try await g.events().contains("ping") }
    }
    @Test func dictationTextLandsInTheFocusedField() async throws {
        try await g.launch()
        _ = try await g.call("type", ["id": try id(try await g.tree(), "Name", "TextField"), "text": "a"])
        try await bringToFront()
        _ = try ok(try await g.call("type_focused", ["text": " dictated"]))
        #expect(try await g.tree().text.contains("value=\"a dictated\""))
    }
    @Test func reportsACanvasAsEmptyAndCapturesIt() async throws {
        try await g.launch("--canvas")
        #expect(try await g.tree().structured?["empty"] as? Bool == true)
        _ = try await g.call("open_app", ["name": "Finder"])
        #expect(try await g.call("screenshot", ["app_name": "axon-testapp"]).text.contains("Axon Canvas"))
        try await bringToFront()
        let shot = try await g.call("screenshot")
        #expect(shot.text.contains("Axon Canvas"))
        let image = try #require(shot.images.first)
        #expect(Data(base64Encoded: image)?.dropFirst().prefix(3) == Data("PNG".utf8))
    }
    /// What a picture shows at a place is what the mouse then hits.
    @Test func measuresAndDragsInsideOneWindow() async throws {
        try await g.launch("--canvas")
        try await pause(1) // a new window grows into place
        let app: JSON = ["app_name": "axon-testapp"]
        let shot = try ok(try await g.call("pixels", app)), w = try #require(shot.structured?["width"] as? Int), h = try #require(shot.structured?["height"] as? Int)
        let rgba = [UInt8](try #require(Data(base64Encoded: shot.images.first ?? "")))
        #expect(w == 460 && rgba.count == w * h * 4)
        let top = try #require((0..<h).first { let i = ($0 * w + 10) * 4; return rgba[i + 2] > 200 && rgba[i] < 80 }) // the blue canvas
        _ = try ok(try await g.call("mouse", app.merging(["points": [[10, top + 5], [w - 10, h - 10]]]) { $1 }))
        _ = try ok(try await g.call("mouse", app.merging(["points": [[30, top + 20]]]) { $1 }))
        let outside = try await g.call("mouse", app.merging(["points": [[w + 5, 50]]]) { $1 })
        #expect(outside.isError && outside.text.contains("outside the window"))
        #expect(try await g.events().suffix(4) == ["down 10 \(top + 5)", "up \(w - 10) \(h - 10)", "down 30 \(top + 20)", "up 30 \(top + 20)"])
        // A drag at the edge would change the size of the window.
        let edge = try await g.call("mouse", app.merging(["points": [[w - 1, h / 2], [w / 2, h / 2]], "ms": 400]) { $1 })
        let after = try ok(try await g.call("pixels", app)).structured
        #expect(after?["width"] as? Int == w && after?["height"] as? Int == h, "\(edge.text)")
    }
    @Test func aStreamHandsOutWhatChanged() async throws {
        try await g.launch("--flash") // turns from red to green
        try await pause(1.5)
        let app: JSON = ["app_name": "axon-testapp"]
        _ = try ok(try await g.call("watch", app.merging(["fps": 60, "area": [200, 150, 60, 60]]) { $1 }))
        let first = try ok(try await g.call("frame", ["wait_ms": 3000]))
        #expect(first.structured?["width"] as? Int == 60 && first.images.first != nil)
        #expect(try await g.call("frame", ["wait_ms": 300]).text == "no change")
        _ = try ok(try await g.call("mouse", app.merging(["points": [[230, 180]]]) { $1 })) // red again, and green a little later
        for _ in 1...2 { #expect(try await g.call("frame", ["wait_ms": 3000]).structured?["width"] as? Int == 60) }
        _ = try ok(try await g.call("watch", app.merging(["fps": 0]) { $1 }))
        #expect(try await g.call("frame", [:]).isError)
    }
    /// The whole tree has all of a long page, also what was never on the screen.
    @Test func readsAWholePageInSafari() async throws {
        let rows = (1...80).map { "<tr><td><input type=checkbox aria-label='Pick \($0)' onclick='n.textContent++'><td>Item \($0)" }.joined()
        let page = "<title>List</title><b id=n>0</b><table>\(rows)</table>"
        let serve = #"use IO::Socket; local $/; my $p = <STDIN>; my $s = IO::Socket::INET->new(LocalAddr => "127.0.0.1", LocalPort => 8123, Listen => 9, ReuseAddr => 1) or die; exit if fork; close STDOUT; close STDERR; while (my $c = $s->accept) { { local $/ = "\r\n\r\n"; <$c> } print $c "HTTP/1.0 200 OK\r\nContent-Type: text/html\r\nContent-Length: " . length($p) . "\r\n\r\n$p"; close $c }"#
        try await g.sh("cat > /tmp/page.html", page)
        try await g.sh("cat > /tmp/serve.pl; perl /tmp/serve.pl < /tmp/page.html", serve)
        _ = try ok(try await g.call("open_app", ["name": "Safari", "url": "http://localhost:8123/"]))
        func boxes(_ whole: Bool) async throws -> [JSON] {
            (try ok(try await g.call("get_ui_tree", ["app_name": "Safari", "whole": whole])).structured?["elements"] as? [JSON] ?? []).filter { $0["role"] as? String == "CheckBox" }
        }
        try await until("the page") { try await !boxes(false).isEmpty }
        let seen = Set(try await boxes(false).compactMap { $0["label"] as? String }), all = try await boxes(true)
        print("PAGE: \(all.count) boxes, \(seen.count) in view")
        #expect(all.count == 80 && seen.count < 80)
        _ = try ok(try await g.call("click", ["id": elementID(all.last?["id"])]))
        #expect(try await boxes(true).last?["value"] as? String == "on")
        try await g.sh("pkill -f serve.pl; pkill -x Safari; true")
    }
    @Test func aProgramMeasuresAndDragsInsideOneWindow() async throws {
        try await g.launch("--canvas")
        try await pause(1) // a new window grows into place
        let code = """
            const s = screen(), blue = (x, y) => { const i = (y * s.width + x) * 4; return s.data[i + 2] > 200 && s.data[i] < 80; };
            let top = 0; while (!blue(10, top)) top++;
            drag(10, top + 5, s.width - 10, s.height - 10); click(30, top + 20);
            let refused; try { click(s.width + 5, 50); } catch (e) { refused = String(e); }
            return { top, height: s.height, width: s.width, refused };
            """
        let r = try await ProgramRun.run(code, goal: "") { name, args in
            let o = try ok(try await g.call(name == "screen" ? "pixels" : name, args.merging(["app_name": "axon-testapp"]) { $1 }))
            return (o.structured ?? [:]).merging(["data": ProgramRun.packed(o.images.first)]) { $1 }
        }
        let v = try #require(try JSONSerialization.jsonObject(with: Data(r.value.utf8)) as? JSON, "\(r)")
        let top = v["top"] as! Int, w = v["width"] as! Int, h = v["height"] as! Int
        #expect(top > 10 && w == 460, "\(r.value)")
        #expect((v["refused"] as? String)?.contains("outside the window") == true)
        #expect(try await g.events().suffix(4) == ["down 10 \(top + 5)", "up \(w - 10) \(h - 10)", "down 30 \(top + 20)", "up 30 \(top + 20)"])
    }
    /// A program reacts at once, with single pictures and with each kind of stream.
    @Test func aProgramReactsToAStream() async throws {
        var middle: [String: Int] = [:]
        for (name, look) in [
            ("pictures", "const first = screen(), next = () => screen();"), ("whole window", "const w = watch({ fps: 60 }), first = w.first, next = () => w.next();"),
            ("small area", "const w = watch({ fps: 60, area: { x: 200, y: 150, width: 60, height: 60 } }), first = w.first, next = () => w.next();"),
            ("only changes", "const w = watch({ fps: 60, area: [200, 150, 60, 60], form: 'changes' }), first = w.first, next = () => w.next();"),
        ] {
            try await g.launch("--flash")
            try await pause(1)
            let code = "\(look) let hits = 0, f = first; while (hits < 10) { if (f) { const [r, g] = f.at(230, 180); if (g > 150 && r < 120) { click(230, 180); hits++; sleep(150); } } f = next(); }"
            let r = try await ProgramRun.run(code, goal: "", limits: .init(seconds: 40)) { name, args in
                let o = try ok(try await g.call(name == "screen" ? "pixels" : name, args.merging(["app_name": "axon-testapp"]) { $1 }))
                return (o.structured ?? [:]).merging(o.images.first.map { ["data": name == "screen" ? ProgramRun.packed($0) : $0] } ?? [:]) { $1 }
            }
            _ = try await g.call("watch", ["app_name": "axon-testapp", "fps": 0])
            let ms = try await g.events().filter { $0.hasPrefix("flash") }.compactMap { Int($0.dropFirst(6)) }.sorted()
            print("REACT \(name): \(ms) ms \(r.error ?? "")")
            #expect(ms.count >= 10, "\(name): \(r)")
            if !ms.isEmpty { middle[name] = ms[ms.count / 2] }
        }
        #expect(middle.values.allSatisfy { $0 < 200 }, "\(middle)")
    }
    @Test func clicksWhatOnlyThePictureShows() async throws {
        try await g.launch("--canvas")
        try await bringToFront()
        // The main model answers when the small one is not installed.
        let finder = Finder(makeBrain())
        for (what, line) in [("the red box", "red box"), ("the green box", "green box")] {
            let image = try #require(try await g.call("screenshot", ["app_name": "axon-testapp"]).images.first.flatMap { Data(base64Encoded: $0) }), start = Date()
            let p = try #require(try await finder.find(what, in: image, window: "canvas"))
            print("found \(what) in \(Int(-start.timeIntervalSinceNow * 1000)) ms")
            _ = try ok(try await g.call("click_at", ["app_name": "axon-testapp", "x": Double(p.x), "y": Double(p.y)]))
            try await until(line) { try await g.events().contains(line) }
        }
    }
    @Test func typesIntoTextEdit() async throws {
        try await g.fresh("TextEdit", "com.apple.TextEdit")
        _ = try ok(try await g.call("open_app", ["name": "TextEdit"]))
        _ = try await g.call("hotkey", ["keys": "cmd+n"])
        try await until("a document window") { try await g.call("get_ui_tree", ["app_name": "TextEdit"]).text.contains("TextArea") }
        _ = try ok(try await g.call("type", ["id": try id(try await g.tree("TextEdit"), nil, "TextArea"), "text": "Hello from Axon"]))
        #expect(try await g.tree("TextEdit").text.contains("Hello from Axon"))
    }
    @Test func reportsAMissingApp() async throws { #expect(try await g.call("open_app", ["name": "No Such App 123"]).isError) }
    @Test func runsShellCommandsAndSharesTheWorkspace() async throws {
        try "host".write(to: g.vm.workspace.appendingPathComponent("from-host.txt"), atomically: false, encoding: .utf8)
        let r = try await g.call("run_shell", ["cmd": "whoami; cat '/Volumes/My Shared Files/workspace/from-host.txt'; echo guest > '/Volumes/My Shared Files/workspace/from-guest.txt'; exit 4"])
        #expect(r.structured?["stdout"] as? String == "admin\nhost" && r.structured?["exit_code"] as? Int == 4)
        #expect(try String(contentsOf: g.vm.workspace.appendingPathComponent("from-guest.txt"), encoding: .utf8) == "guest\n")
        #expect(try await g.box.sharedFiles().contains("from-host.txt"))
    }
    @Test func aCancelledCallStopsTheCommandInTheGuest() async throws {
        func alive() async throws -> Bool { try await !g.sh("pgrep -f '^sleep 47.25' || true").trimmed.isEmpty }
        let call = Task { try await g.call("run_shell", ["cmd": "sleep 47.25"]) }
        try await until("the command") { try await alive() }
        call.cancel()
        await #expect(throws: CancellationError.self) { try await call.value }
        try await until("the command's end") { try await !alive() }
    }
    @Test func readsTheTestWindowInUnder20Milliseconds() async throws {
        try await g.launch()
        var ms: [Double] = []
        for _ in 0..<15 { ms.append((try await g.tree().structured?["elapsed_ms"] as? NSNumber)?.doubleValue ?? 999) }
        ms.sort()
        print("tree read: median \(ms[7]) ms, worst \(ms[14]) ms")
        #expect(ms[7] < 20)
    }

    // The agent, with the default model.
    @MainActor private func agent(_ task: String) async throws -> String {
        let e = Engine(mode: .vmMacOS, sandbox: g.box)
        e.onLog = { print("  \($0)") }
        e.ask = { q in
            Issue.record("Asked in a VM: \(q)"); return false
        }
        let t = Date(), answer = try await e.run(task)
        print("\(Int(-t.timeIntervalSinceNow)) s: \(answer)")
        await e.close()
        return answer
    }
    @Test func agentFillsInAFormAndPressesAButtonTwice() async throws {
        try await g.launch()
        _ = try await agent("In the app axon-testapp, type Alex into the Name field and then press the Increment button two times.")
        let log = try await g.events()
        #expect(log.contains("count 2") && !log.contains("count 3"))
        #expect(try await g.tree().text.contains("value=\"Alex\""))
    }
    @Test func agentWritesInTextEdit() async throws {
        try await g.fresh("TextEdit", "com.apple.TextEdit")
        let text = "Axon was here \(Int.random(in: 1000...9999))"
        _ = try await agent("Open TextEdit, make a new document and write \"\(text)\" in it.")
        #expect(try await g.tree("TextEdit").text.contains(text))
    }
    @Test func agentCalculatesInCalculator() async throws {
        try await g.fresh("Calculator", "com.apple.calculator")
        let a = Int.random(in: 12...98), b = Int.random(in: 3...9)
        #expect(try await agent("Use the Calculator app to work out \(a) times \(b) and tell me the result.").contains("\(a * b)"))
        // The model can multiply without the app, so check the display too.
        #expect(try await g.tree("Calculator").text.has("\\b\(a * b)\\b"))
    }
    /// Spoken requests as speech recognition writes them, with the rules for the person's own Mac.
    @MainActor
    @Test(arguments: [
        "Open Calculator and work out 12 times 7.", "open calculator and workout 58 x 6", "Axon 12 times 7 in calculator", "Open TextEdit and write buy milk", "open notes and tell me what you see",
    ])
    func agentStaysInTheNamedApp(_ said: String) async throws {
        try await g.fresh("Calculator", "com.apple.calculator"); try await g.fresh("TextEdit", "com.apple.TextEdit")
        let e = Engine(mode: .hostCurrent, sandbox: g.box) { _, _ in try await g.open() }
        var steps = 0
        e.onLog = {
            print("  \($0)"); steps += 1
        }
        var asked: [String] = []
        e.ask = {
            asked.append($0); return false
        }
        let t = Date(), answer = try await e.run(said)
        print("SPEED \(Config.model): \(String(format: "%.1f", -t.timeIntervalSinceNow)) s, \(steps - 1) actions: \(said) -> \(answer)")
        await e.close()
        #expect(!asked.contains { $0.contains("shell") })
        for (a, b) in [("12", "84"), ("58", "348")] where said.contains(a) {
            #expect(answer.contains(b))
            #expect(try await g.tree("Calculator").text.has("\\b\(b)\\b"))
        }
        if said.contains("milk") { #expect(try await g.tree("TextEdit").text.lowercased().contains("buy milk")) }
    }
    @Test func agentCreatesAFileWithTheShell() async throws {
        try await g.sh("rm -f ~/hello.txt")
        _ = try await agent("Use the shell to create a file called hello.txt in my home folder that contains the word hi.")
        #expect(try await g.sh("cat ~/hello.txt").trimmed == "hi")
    }
    @Test func agentReadsACanvasWithTheVisionModel() async throws {
        try await g.launch("--canvas")
        #expect(try await agent("Look at the axon-testapp window and tell me exactly what text it shows.").contains("42"))
    }
    @MainActor @Test func panicStopsTheTaskAndSuspendsTheVM() async throws {
        let e = Engine(mode: .vmMacOS, sandbox: g.box)
        let run = Task { try await e.run("Use the shell to run exactly this command: sleep 48.5") }
        try await until("the command", seconds: 90) { try await !g.sh("pgrep -f '^sleep 48.5' || true").trimmed.isEmpty }
        let t = Date()
        await e.panic()
        #expect(try await run.value == "Stopped.")
        print("panic: \(Int(-t.timeIntervalSinceNow * 1000)) ms until the VM was suspended")
        #expect(try await g.box.state() == .suspended)
        try await g.connect()
        #expect(try await g.sh("pgrep -f '^sleep 48.5' || true").trimmed.isEmpty)
    }

    /// Peek shows only the front window, and a click on it lands on the same spot in the guest.
    @Test func peekFollowsTheFrontWindow() async throws {
        try await g.launch()
        try await bringToFront()
        let front = try await g.call("frontmost_app"), part = try #require(front.structured?["window"] as? [Double])
        #expect(part.count == 4 && part[2] < 0.9 && part[3] < 0.9)
        let buttons = (try await g.tree()).structured?["elements"] as? [JSON] ?? []
        let f = try #require(buttons.first { $0["label"] as? String == "Increment" }?["frame"] as? [Int]).map(Double.init)
        // The same sums as PeekView, for a view of 560 by 350 and a screen of 1440 by 900 points, 2 pixels each.
        let w = part[2] * 1440, h = part[3] * 900, k = min(560 / w, 350 / h)
        let x = (560 - w * k) / 2 + (f[0] + f[2] / 2 - part[0] * 1440) * k, y = (350 - h * k) / 2 + (f[1] + f[3] / 2 - part[1] * 900) * k
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("axon-peek-window.png").path
        try await g.screen(["peekpart"] + part.map { "\($0)" } + ["wait", "500", "peekshot", file, "peekclick", "\(x / 560 * 2880)", "\(y / 350 * 1800)", "wait", "300"])
        try await until("the click") { try await g.events() == ["ready", "count 1"] }
        // Another window takes over.
        _ = try ok(try await g.call("open_app", ["name": "Calculator"]))
        try await until("Calculator's window") {
            let n = try await g.call("frontmost_app"); return n.text == "Calculator" && n.structured?["window"] as? [Double] != part
        }
    }
    @Test func y_suspendsAndResumesWithItsState() async throws {
        try await g.launch()
        _ = try await g.call("type", ["id": try id(try await g.tree(), "Name", "TextField"), "text": "before suspend"])
        await g.client.close()
        try await g.box.suspend()
        try await until("the suspended state", seconds: 60) { try await g.box.state() == .suspended }
        let t = Date()
        try await g.connect()
        print("resume: \(Int(-t.timeIntervalSinceNow * 1000)) ms")
        #expect(try await g.tree().text.contains("before suspend"))
        #expect(try await g.box.sharedFiles().contains("from-host.txt"))
        #expect(g.box.peekURL()?.hasPrefix("vnc://") == true)
    }
    @Test func z_resetLeavesNothingBehind() async throws {
        try await g.sh("echo leftover > ~/leftover.txt")
        let old = try await g.box.start().token
        try await g.box.reset()
        #expect(try await g.box.start().token != old)
        try await g.connect()
        #expect(try await g.call("run_shell", ["cmd": "ls ~/leftover.txt"]).isError)
        try await g.close()
    }
}
