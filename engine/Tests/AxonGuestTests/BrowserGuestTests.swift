import Foundation
import Testing

@testable import AxonEngine

/// The browser inside the sandboxes: the saved pages, then the real sites.
/// AXON_BROWSER_VM=linux or macos runs only one of them, and AXON_SITES=0 leaves out the real sites.
/// AXON_TEST_CACHE is a folder with chrome.dmg and debs/ in it, for images that were built without Chrome.
@Suite(.serialized, .enabled(if: guestTests), .timeLimit(.minutes(15)))
struct BrowserGuestTests {
    static let only = ProcessInfo.processInfo.environment["AXON_BROWSER_VM"] ?? ""
    static let install: [Mode: String] = [
        .vmLinux: "command -v google-chrome >/dev/null || sudo dpkg -i /mnt/shared/workspace/debs/*.deb >/dev/null",
        .vmMacOS: """
        [ -d '/Applications/Google Chrome.app' ] && exit 0
        hdiutil attach -nobrowse -quiet -readonly -mountpoint /tmp/c '/Volumes/My Shared Files/workspace/chrome.dmg'
        codesign --verify --deep -R '=anchor apple generic and certificate leaf[subject.OU] = "EQHXZ8M8AV"' '/tmp/c/Google Chrome.app' || exit 1
        cp -R '/tmp/c/Google Chrome.app' /Applications/ && hdiutil detach -quiet /tmp/c
        """,
    ]

    @MainActor @Test(arguments: [Mode.vmLinux, .vmMacOS].filter { only.isEmpty || $0.rawValue.hasSuffix(only) })
    func theBrowserInTheSandbox(_ mode: Mode) async throws {
        let linux = mode == .vmLinux, name = linux ? "axon-linux-web" : "axon-web", shell = linux ? "/bin/bash" : "/bin/zsh"
        let shared = Config.state.appendingPathComponent("\(name)-workspace"), tart = Tart()
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
        if let cache = ProcessInfo.processInfo.environment["AXON_TEST_CACHE"] {
            let r = try await Programs.run("cp", ["-cR", "\(cache)/\(linux ? "debs" : "chrome.dmg")", shared.path + "/"])
            #expect(r.code == 0, "\(r.stderr)")
        }
        var vm = VMConfig()
        vm.session = name; vm.workspace = shared
        let mac = Sandbox(tart: tart, vm: vm), tux = LinuxSandbox(tart: tart, session: name, workspace: shared)
        let box: SandboxControl = linux ? tux : mac
        func clean() async { try? await tart.remove(name); try? FileManager.default.removeItem(at: shared) }
        await { if !keep { try? await tart.remove(name) } }()
        do {
            let t = try #require(try await box.connect() as? BrowserTools), s = Surfer(tools: t)
            #expect(try await t.listTools().filter { $0.name.hasPrefix("browser_") }.count == 1)
            try await tart.guest(name, Self.install[mode]!, shell: shell)

            // The saved pages live on this Mac. The guest sees them at the same address through a tunnel.
            let web = try PageServer()
            try await web.start()
            let way = try Helper("ssh", ["-N", "-R", "127.0.0.1:\(web.port):127.0.0.1:\(web.port)"] + (try await tart.ssh(name, shell: shell)))
            defer { way.stop(); web.stop() }
            try await pause(2)
            let start = Date()
            _ = try await s.call("navigate", ["url": "http://127.0.0.1:\(web.port)/other"])
            print("\(mode.rawValue): \(Int(-start.timeIntervalSinceNow * 1000)) ms to start the browser and read the first page")
            #expect(try await t.listTools().filter { $0.name.hasPrefix("browser_") }.count == 5)
            try await checkPages(s, "http://127.0.0.1:\(web.port)")

            // Nobody on the network can reach the debugging port, not even this Mac.
            let ip = try await tart.ok(["ip", name]).trimmed
            #expect(try await Programs.run("curl", ["-s", "-m", "3", "http://\(ip):\(GuestBrowser.port)/json/version"]).code != 0)

            if ProcessInfo.processInfo.environment["AXON_SITES"] != "0" { await visitSites(s, mode.rawValue) }

            // The browser and its page outlive the connection, and a new one finds them again.
            _ = try await s.call("navigate", ["url": "http://127.0.0.1:\(web.port)/form"])
            await t.close()
            if !linux { try await box.suspend() }
            let again = Surfer(tools: try #require(try await box.connect() as? BrowserTools))
            #expect(try await again.tools.listTools().filter { $0.name.hasPrefix("browser_") }.count == 5)
            #expect(try await again.call("snapshot").contains("# Order a pizza"))
            // The sandbox's own tools still see the window, for what is not a web page.
            let window = try ok(try await again.tools.call("get_ui_tree", ["app_name": "Google Chrome"]))
            #expect(window.text.count > 50, "\(window.text)")
            let shot = try await again.tools.call("screenshot", ["app_name": "Google Chrome"])
            if let i = shot.images.first { try Data(base64Encoded: i)?.write(to: shots.appendingPathComponent("browser-\(mode.rawValue).png")) }
            await again.tools.close()
        } catch { if !keep { await clean() }; throw error }
        if !keep { await clean() }
    }
}
