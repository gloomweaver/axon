import Foundation
import Testing

@testable import AxonEngine

private let g = Guest("axon-mcp")
private let app = root.appendingPathComponent("menubar/dist/Axon.app")

/// `axon mcp` as a coding agent starts it. In the guest Axon.app works on the guest's own desktop as host_current,
/// without Ollama, speech models or the microphone.
@Suite(.serialized, .enabled(if: guestTests), .timeLimit(.minutes(6)))
struct McpTests {
    private func agent(_ target: String = "vm_macos") async throws -> MCPClient {
        try await MCPClient.stdio("tart", ["exec", "-i", g.name, "/Applications/Axon.app/Contents/Helpers/axon", "mcp", "--target", target])
    }
    /// Answers the question on the guest's screen with a real click. The panel has a fixed place, and grows by each line of text.
    private func answer(_ yes: Bool, lines: Int, _ shot: String) async throws {
        try await until("a question", seconds: 30) { try await g.sh("curl -s --unix-socket ~/.axon/control.sock http://axon/status || true").contains("\"question\":{") }
        try await g.screen("wait", "600", "shot", shots.appendingPathComponent(shot).path, "click", yes ? "1668" : "1487", "\(331 + 32 * lines)")
    }

    @Test func a_opensAxonAndSaysWhichPermissionIsMissing() async throws {
        try await g.boot()
        _ = try await Programs.run("rm", ["-rf", g.vm.workspace.appendingPathComponent("Axon.app").path])
        let r = try await Programs.run("cp", ["-Rc", app.path, g.vm.workspace.path])
        try #require(r.code == 0, "\(r.stderr)")
        try await g.sh("pkill -x Axon; sudo rm -rf /Applications/Axon.app; cp -R '/Volumes/My Shared Files/workspace/Axon.app' /Applications/; tccutil reset All dev.axon.app; true")
        let c = try await agent()
        #expect(try await c.listTools().count == 9)
        #expect(try await g.sh("pgrep -x Axon || echo none").contains("none")) // only a call opens Axon
        async let out = c.call("set_target", ["mode": "host_current"])
        try await answer(true, lines: 2, "mcp-leave-sandbox.png")
        let text = try await out.text
        #expect(text.contains("Axon needs the Accessibility permission"), "\(text)")
        await c.close()
    }
    @Test func b_worksInAnAppOnceThePersonAllowsIt() async throws {
        try await g.sh("pkill -x Axon; true")
        try await g.sh("bash", VMInit.grant("dev.axon.app"))
        try await g.sh("bash", VMInit.captureApproval("dev.axon.app"))
        let c = try await agent()
        async let moved = c.call("set_target", ["mode": "host_current"])
        try await answer(true, lines: 2, "mcp-allow.png")
        _ = try ok(try await moved)
        _ = try ok(try await c.call("open_app", ["name": "Calculator"]))
        let sum = try ok(try await c.call("type", ["text": "12*7="]))
        #expect(sum.text.contains("84"), "\(sum.text)")
        #expect(sum.images.isEmpty)
        #expect(try ok(try await c.call("screenshot", [:])).images.count == 1)
        #expect(try await c.call("run_shell", ["cmd": "id"]).text.contains("only in a sandbox"))
        // The panel itself is out of reach.
        #expect(try await c.call("get_ui_tree", ["app_name": "Axon"]).isError)
        await c.close()
    }
    @Test func c_aNoOnTheScreenStopsARiskyStep() async throws {
        let c = try await agent()
        async let moved = c.call("set_target", ["mode": "host_current"])
        try await answer(true, lines: 2, "mcp-allow-again.png")
        _ = try ok(try await moved)
        _ = try ok(try await c.call("open_app", ["name": "Terminal"]))
        async let typed = c.call("type", ["text": "touch ~/mcp-proof\n"])
        try await answer(false, lines: 1, "mcp-risky.png")
        #expect(try await typed.text.contains("declined"))
        #expect(try await g.sh("ls ~/mcp-proof 2>/dev/null || echo none").contains("none"))
        await c.close()
    }

    @MainActor @Test func d_worksInTheMacSandboxWithoutAsking() async throws {
        try await visit(mac: g.box, linux: LinuxSandbox(session: "axon-linux-mcp"), args: []) { c in
            let command = try ok(try await c.call("run_shell", ["cmd": "sw_vers -productName; whoami"]))
            #expect(command.text.contains("admin"))
            let opened = try ok(try await c.call("open_app", ["name": "TextEdit"]))
            #expect(opened.text.contains("The screen now:"))
        }
    }
    @Test func e_removesTheVM() async throws { try await g.close() }
    @MainActor @Test func f_worksInTheLinuxSandboxWithoutAsking() async throws {
        let linux = LinuxSandbox(session: "axon-linux-mcp", workspace: Config.state.appendingPathComponent("axon-linux-mcp-workspace"))
        try await linux.destroy()
        var failure: Error?
        do {
            try await visit(mac: g.box, linux: linux, args: ["--target", "linux"]) { c in
                let command = try ok(try await c.call("run_shell", ["cmd": "uname"]))
                #expect(command.text.contains("Linux"))
                let opened = try ok(try await c.call("open_app", ["name": "Calculator"]))
                #expect(opened.text.contains("The screen now:"))
            }
        } catch { failure = error }
        try await linux.destroy()
        try? FileManager.default.removeItem(at: linux.workspace)
        if let failure { throw failure }
    }

    /// The sandbox targets need this Mac, which has the VMs. The engine runs here without its windows, and must ask nothing.
    @MainActor private func visit(mac: Sandbox, linux: LinuxSandbox, args: [String], _ body: (MCPClient) async throws -> Void) async throws {
        let state = FileManager.default.temporaryDirectory.appendingPathComponent("axon-\(UInt32.random(in: 0...(.max)))")
        let engine = Engine(sandbox: mac, linux: linux), control = try await ControlServer(engine, path: state.appendingPathComponent("control.sock").path)
        defer { control.stop(); try? FileManager.default.removeItem(at: state) }
        engine.ask = {
            Issue.record("asked: \($0)"); return false
        }
        let c = try await MCPClient.stdio(app.appendingPathComponent("Contents/Helpers/axon").path, ["mcp"] + args, environment: ["AXON_STATE": state.path])
        do { try await body(c) } catch { await c.close(); await engine.close(); throw error }
        await c.close()
        try await until("the end of the visit") { !engine.visitors.present }
        #expect(engine.mode == .hostCurrent)
        await engine.close()
    }
}
