// End-to-end tests inside real Tart VMs. Nothing here touches this Mac's own desktop.
//   AXON_GUEST_TESTS=1 ./test.sh engine --filter AxonGuestTests
// AXON_KEEP_VM=1 reuses running VMs between runs, to shorten the edit loop.
import Foundation
import ImageIO
import Testing

@testable import AxonEngine

let guestTests = ProcessInfo.processInfo.environment["AXON_GUEST_TESTS"] == "1"
private let lineByLine: Void = { setvbuf(stdout, nil, _IOLBF, 0) }() // shows progress when the output goes to a file
let keep = ProcessInfo.processInfo.environment["AXON_KEEP_VM"] == "1"
let root = Config.checkout!
let shots: URL = {
    let d = root.appendingPathComponent("dist/shots"); try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true); return d
}()

func pause(_ seconds: Double) async throws { try await Task.sleep(for: .seconds(seconds)) }
func until(_ what: String, seconds: Double = 8, _ ok: () async throws -> Bool) async throws {
    let end = Date(timeIntervalSinceNow: seconds)
    while Date() < end { if try await ok() { return }; try await pause(0.15) }
    throw AxonError("Never saw: \(what)")
}
func ok(_ r: ToolOutput) throws -> ToolOutput { if r.isError { throw AxonError(r.text) }; return r }
func id(_ t: ToolOutput, _ label: String?, _ role: String? = nil) throws -> Int {
    for e in t.structured?["elements"] as? [JSON] ?? [] where (label == nil || e["label"] as? String == label) && (role == nil || e["role"] as? String == role) { return elementID(e["id"]) }
    throw AxonError("No \(label ?? "") \(role ?? "") in:\n\(t.text)")
}

/// One VM with the daemon and the test app in it.
final class Guest: @unchecked Sendable {
    let name: String, vm: VMConfig, tart = Tart(), box: Sandbox
    private(set) var client: MCPClient!
    init(_ name: String) {
        _ = lineByLine
        self.name = name
        var c = VMConfig()
        c.session = name
        c.workspace = Config.state.appendingPathComponent("\(name)-workspace")
        vm = c; box = Sandbox(tart: tart, vm: c)
    }
    @discardableResult func sh(_ cmd: String, _ input: String? = nil) async throws -> String { try await tart.guest(name, cmd, input: input.map { Data($0.utf8) }) }
    @discardableResult func sh(_ cmd: String, _ input: Data) async throws -> String { try await tart.guest(name, cmd, input: input) }
    func boot() async throws {
        try FileManager.default.createDirectory(at: vm.workspace, withIntermediateDirectories: true) // a running VM loses the share if this is replaced
        if !keep { try await box.destroy() }
        _ = try await box.start()
        try await VMInit.deploy(tart, name) // the base image has the daemon from the day it was made
        try await connect()
        try await installTestApp()
    }
    func installTestApp() async throws {
        try await tart.guest(
            name, "rm -f /tmp/axon-testapp; cat > /tmp/axon-testapp && chmod +x /tmp/axon-testapp", input: Data(contentsOf: root.appendingPathComponent("daemon/.build/release/axon-testapp")))
    }
    func connect() async throws { await client?.close(); client = try await open() }
    func open() async throws -> MCPClient { let e = try await box.start(); return try await MCPClient.http(e.url, token: e.token) }
    func close() async throws { await client?.close(); if !keep { try await box.destroy() } }

    func call(_ tool: String, _ args: JSON = [:]) async throws -> ToolOutput { try await client.call(tool, args) }
    func tree(_ app: String = "axon-testapp") async throws -> ToolOutput { try ok(try await call("get_ui_tree", ["app_name": app])) }
    func front() async throws -> String { try await call("frontmost_app").text }
    func events() async throws -> [String] { try await sh("cat /tmp/axon-testapp.log").trimmed.components(separatedBy: "\n") }
    /// Where the person's cursor is.
    func pointer() async throws -> String {
        try await sh("osascript -l JavaScript -e 'ObjC.import(\"CoreGraphics\"); const p = $.CGEventGetLocation($.CGEventCreate(null)); Math.round(p.x) + \",\" + Math.round(p.y)'")
    }
    func launch(_ args: String = "") async throws {
        try await sh(
            "pkill -x axon-testapp; rm -f /tmp/axon-testapp.log; (nohup /tmp/axon-testapp \(args) >/dev/null 2>&1 &); for i in {1..80}; do grep -q ready /tmp/axon-testapp.log 2>/dev/null && exit 0; sleep 0.1; done; exit 1"
        )
    }
    /// Quits an app and removes its saved windows and unsaved documents.
    func fresh(_ app: String, _ bundle: String) async throws {
        try await sh(
            "pkill -9 -x \(app); rm -rf ~/Library/Saved\\ Application\\ State/\(bundle).savedState ~/Library/Containers/\(bundle)/Data/Library/{Saved\\ Application\\ State,Autosave\\ Information}/*(N) ~/Library/Autosave\\ Information/*(N); true"
        )
    }
    /// Real input and pictures through the VM's screen.
    func screen(_ steps: String...) async throws { try await screen(steps) }
    func screen(_ steps: [String]) async throws {
        guard let u = box.peekURL() else { throw AxonError("No VNC address") }
        let r = try await Programs.run(root.appendingPathComponent("menubar/.build/release/axon-vnc").path, [u] + steps)
        if r.code != 0 { throw AxonError(r.stderr) }
    }
}

/// The RGBA bytes of a picture.
func pixels(_ file: URL) throws -> (bytes: [UInt8], width: Int, height: Int) {
    guard let s = CGImageSourceCreateWithURL(file as CFURL, nil), let i = CGImageSourceCreateImageAtIndex(s, 0, nil) else { throw AxonError("Not a picture: \(file.path)") }
    var b = [UInt8](repeating: 0, count: i.width * i.height * 4)
    let c = CGContext(
        data: &b, width: i.width, height: i.height, bitsPerComponent: 8, bytesPerRow: i.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    c?.draw(i, in: CGRect(x: 0, y: 0, width: i.width, height: i.height))
    return (b, i.width, i.height)
}
