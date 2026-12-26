// The requests that skip the model, with real apps, web pages and sound settings. The VM's sound goes nowhere.
import Foundation
import Testing

@testable import AxonEngine

private let g = Guest("axon-shortcuts")

/// Fails when a request needs the model after all.
private struct NoModel: Brain {
    func chat(_: [Message], tools _: [Tool]) async throws -> Message { throw AxonError("asked the model") }
    func look(_: String, _: String) async throws -> String { throw AxonError("asked the model") }
}

@Suite(.serialized, .enabled(if: guestTests), .timeLimit(.minutes(8)))
struct ShortcutGuestTests {
    @MainActor private func say(_ text: String) async throws -> String {
        let e = Engine(mode: .vmMacOS, sandbox: g.box, brain: NoModel()) { _, _ in try await g.open() }
        _ = try await e.target()
        let start = Date()
        defer { print("SHORTCUT \(String(format: "%.2f s", -start.timeIntervalSinceNow)) \(text)") }
        do { let r = try await e.run(text); print("   -> \(r)"); await e.close(); return r } catch { await e.close(); return "Error: \(error.localizedDescription)" }
    }
    private func volume() async throws -> String { try await g.sh("osascript -e 'get volume settings'").trimmed }

    @Test func a_boots() async throws { try await g.boot() }

    @Test func searchesInTheNamedBrowserAndSwitchesApps() async throws {
        #expect(try await say("Search Wikipedia for Alan Turing in Safari.").hasPrefix("Safari is open"))
        try await until("the article", seconds: 40) { try await g.tree("Safari").text.contains("Alan Turing") }
        #expect(try await say("Search YouTube for lofi in Safari").hasPrefix("Safari is open"))
        try await until("the results", seconds: 40) { try await g.tree("Safari").text.contains("lofi - YouTube") }
        _ = try await say("switch to Finder")
        #expect(try await g.front() == "Finder")
        _ = try await say("switch to Safari")
        #expect(try await g.front() == "Safari")
    }
    @Test func findsAppsByShortAndRussianNames() async throws {
        // A second browser whose full name is longer than the one people say.
        try await g.sh("rm -rf '/Applications/Quill Browser.app'; mkdir -p '/Applications/Quill Browser.app/Contents/MacOS'")
        try await g.sh("cat > '/Applications/Quill Browser.app/Contents/Info.plist'", Self.quill)
        try await g.sh("cat > '/Applications/Quill Browser.app/Contents/MacOS/quill' && chmod +x '/Applications/Quill Browser.app/Contents/MacOS/quill'", Data(contentsOf: root.appendingPathComponent("daemon/.build/release/axon-testapp")))
        try await g.sh("/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f '/Applications/Quill Browser.app'")
        for (said, app) in [("open quill", "Quill Browser"), ("switch to Finder", "Finder"), ("Open example.com in Quill", "Quill Browser"), ("открой калькулятор", "Calculator"), ("open the browser", "Safari")] {
            #expect(try await say(said).hasPrefix("\(app) is open"), "\(said)")
        }
        let apps = try await g.call("list_apps").text
        #expect(apps.contains("Quill Browser") && apps.contains("Default browser: Safari"))
        #expect(try await g.call("open_app", ["name": "Firefox"]).text.contains("The browser here is Safari"))
        try await g.sh("pkill -x quill; rm -rf '/Applications/Quill Browser.app'")
    }
    @Test func findsThingsOnTheWeb() async throws {
        let online = await Online()
        func find(_ kind: String, _ query: String) async throws -> String {
            let start = Date(), out = try ok(try await online.open(["kind": kind, "query": query], on: g.client))
            print("ONLINE \(String(format: "%.2f s", -start.timeIntervalSinceNow)) \(kind): \(out.text)")
            return out.text
        }
        let first = try await find("video", "tall waterfall"), another = try await find("video", "tall waterfall")
        #expect(first.hasSuffix("It is playing.") && another.hasSuffix("It is playing.") && first != another)
        #expect(try await find("music", "спокойный джаз").hasSuffix("It is playing."))
        try await g.sh("pkill -x Safari; sleep 1; true")
        for (kind, query) in [("weather", "Lisbon"), ("map", "coffee in Lisbon"), ("pictures", "red panda"), ("news", "space telescope"), ("product", "desk lamp"), ("other", "highest mountain")] {
            _ = try await find(kind, query)
            // The title has the words that were looked for once the page is there. A check for robots has only the address.
            try await until("\(kind) results", seconds: 20) { try await g.tree("Safari").text.has("WebArea \"[^\"]*\(query)") }
        }
    }
    @Test func showsAVideoAndAWindowInFullScreen() async throws {
        let online = await Online()
        for _ in 0..<3 {
            let start = Date(), out = try ok(try await online.open(["kind": "video", "query": "calm sea", "full_screen": true, "only_wish": true], on: g.client))
            print("ONLINE \(String(format: "%.2f s", -start.timeIntervalSinceNow)) full screen: \(out.text)")
            #expect(out.structured?["answer"] as? String == "The video is playing in full screen.")
            #expect(try await g.tree("Safari").text.has("(?i)button \"exit full screen"))
            #expect(try await say("exit full screen") == "The video is no longer in full screen.")
        }
        #expect(try await say("make it full screen") == "The video is in full screen.")
        #expect(try await say("exit full screen") == "The video is no longer in full screen.")
        try await g.sh("pkill -x Safari; echo hello > /tmp/a.txt; open -a TextEdit /tmp/a.txt; sleep 2")
        #expect(try await say("full screen") == "TextEdit is in full screen.")
        #expect(try await say("exit full screen") == "TextEdit is no longer in full screen.")
    }
    @Test func changesTheVolume() async throws {
        #expect(try await say("set the volume to 40") == "The volume is at 40%.")
        #expect(try await volume().contains("output volume:40"))
        #expect(try await say("turn the volume up") == "The volume is at 50%.")
        #expect(try await say("turn the volume down a little") == "The volume is at 45%.")
        #expect(try await say("mute") == "The sound is off.")
        #expect(try await volume().contains("output muted:true"))
        #expect(try await say("louder") == "The volume is at 55%.")
        #expect(try await volume().contains("output muted:false"))
    }
    @Test func pausesAndPlaysAVideo() async throws {
        try await g.sh("pkill -x Safari; sleep 2; true")
        // With nothing to play, the play key would open Music.
        for said in ["pause", "play", "turn it down"] { #expect(try await say(said) == "Error: asked the model") }
        #expect(try await g.sh("pgrep -x Music; true").trimmed.isEmpty)
        try await g.sh("cat > /tmp/tone.wav", Self.tone)
        try await g.sh(
            #"cat > /tmp/p.html"#,
            "<title>tone</title><audio id=a loop src=tone.wav></audio><button onclick='a.play()'>Begin tone</button><p id=s>new</p><script>a.onplay=a.onpause=()=>s.textContent=a.paused?'is paused':'is playing'</script>"
        )
        try await g.sh("open -a Safari /tmp/p.html")
        try await until("the page", seconds: 20) { try await g.tree("Safari").text.contains("Button \"Begin tone\"") }
        _ = try ok(try await g.call("click", ["id": try id(try await g.tree("Safari"), "Begin tone")]))
        try await until("sound") { try await g.tree("Safari").text.contains("is playing") }
        #expect(try await say("turn it down").hasPrefix("The volume is at"))
        for _ in 0..<2 {
            #expect(try await say("Pause the music.") == "Paused.")
            #expect(try await g.tree("Safari").text.contains("is paused"))
            #expect(try await say("play") == "Playing.")
            #expect(try await g.tree("Safari").text.contains("is playing"))
        }
    }
    @Test func z_closes() async throws { try await g.close() }

    private static let quill = """
        <?xml version="1.0" encoding="UTF-8"?>
        <plist version="1.0"><dict><key>CFBundleIdentifier</key><string>dev.axon.quill</string><key>CFBundleName</key><string>Quill Browser</string>
        <key>CFBundleExecutable</key><string>quill</string><key>CFBundlePackageType</key><string>APPL</string>
        <key>CFBundleURLTypes</key><array><dict><key>CFBundleURLName</key><string>web</string><key>CFBundleURLSchemes</key><array><string>http</string><string>https</string></array></dict></array>
        </dict></plist>
        """
    /// Twenty seconds of a quiet tone.
    private static let tone: Data = {
        let rate = 8000, n = rate * 20
        func le<T: FixedWidthInteger>(_ v: T) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
        var d = Data("RIFF".utf8) + le(UInt32(36 + n * 2)) + Data("WAVEfmt ".utf8) + le(UInt32(16)) + le(UInt16(1)) + le(UInt16(1))
        d += le(UInt32(rate)) + le(UInt32(rate * 2)) + le(UInt16(2)) + le(UInt16(16)) + Data("data".utf8) + le(UInt32(n * 2))
        for i in 0..<n { d += le(Int16(1000 * sin(Double(i) * 440 * 2 * .pi / Double(rate)))) }
        return d
    }()
}
