import CoreGraphics
import Foundation
import ImageIO
import Testing

@testable import AxonEngine

/// These use the real model, so they run only with AXON_APPLE_TESTS=1 on a Mac with Apple Intelligence.
private let live = ProcessInfo.processInfo.environment["AXON_APPLE_TESTS"] == "1"

struct FitTests {
    private func fit(_ m: [Message], _ limit: Int) async throws -> [Message] { try await Script.fit(m, limit: limit) { $0.reduce(0) { $0 + $1.content.count } } }
    private let system = Message(role: "system", content: "rules")
    private func step(_ name: String, _ result: String) -> [Message] {
        [Message(role: "assistant", content: "", calls: [ToolCall(name, [:])]), Message(role: "tool", content: result, toolName: name)]
    }

    @Test func aShortConversationStaysWhole() async throws {
        let m = [system, Message(role: "user", content: "go")] + step("click", "ok")
        #expect(try await fit(m, 100).count == 4)
    }
    @Test func earlierRequestsGoBeforeStepsOfThisOne() async throws {
        let old = [Message(role: "user", content: String(repeating: "o", count: 300))] + step("click", "old")
        let m = [system] + old + [Message(role: "user", content: "new")] + step("click", "first") + step("type", "second")
        #expect(try await fit(m, 100).map(\.content) == ["rules", "new", "", "first", "", "second"])
    }
    @Test func theOldestStepGoesWithItsResult() async throws {
        let m = [system, Message(role: "user", content: "new")] + step("click", String(repeating: "x", count: 200)) + step("type", "second")
        let r = try await fit(m, 100)
        #expect(r.map(\.content) == ["rules", "new", "", "second"])
        #expect(r[2].calls.first?.name == "type")
    }
    @Test func aHugeScreenIsCutButTheRequestStays() async throws {
        let m = [system, Message(role: "user", content: "new")] + step("get_ui_tree", String(repeating: "x", count: 9000))
        let r = try await fit(m, 1000)
        #expect(r.count == 4 && r[1].content == "new" && r[3].content.hasSuffix("(cut, too long)"))
    }
    @Test func tooMuchTextIsAnErrorInsteadOfALoop() async throws {
        await #expect(throws: AxonError.self) { try await fit([system, Message(role: "user", content: "new")], 1) }
    }
}

struct UsableTests {
    @Test(arguments: [("[", "]"), ("#", "")])
    func offersWhatIsOnTheScreenExceptPasswords(_ open: String, _ close: String) throws {
        let lines = ["TextField \"Name\"", "Button \"Save\"", "Button \"Old\" (disabled)", "SecureTextField \"Password\""]
        let screen = lines.enumerated().map { "\(open)\($0 + 1)\(close) \($1)" }.joined(separator: "\n")
        guard #available(macOS 27, *) else { return }
        let click = Tool(name: "click", description: "", schema: ["properties": ["id": ["type": "integer"]] as JSON, "required": ["id"]])
        let t = AppleBrain.usable([click], on: screen)
        let ids = ((t.first?.schema["properties"] as? JSON)?["id"] as? JSON)?["enum"] as? [String]
        #expect(ids?.count == 3 && ids?[1].hasPrefix("2 ") == true && ids?[1].hasSuffix("Button Save") == true)
        #expect(AppleBrain.usable([click], on: nil).isEmpty)
    }
}

@Suite(.enabled(if: live), .serialized)
@MainActor
struct AppleBrainTests {
    let brain = makeBrain("apple")
    private let system = Message(role: "system", content: Agent.system(.vmMacOS))
    private let tools = LocalTools(highlight: false)
    private func allTools() async throws -> [AxonEngine.Tool] { try await tools.listTools().filter { !["frontmost_app", "type_focused", "move_window"].contains($0.name) } }

    @Test func asksForAToolWithoutRunningIt() async throws {
        let r = try await brain.chat([system, Message(role: "user", content: "Open Calculator.")], tools: try await allTools())
        #expect(r.calls.first?.name == "open_app" && r.calls.first?.args["name"] as? String == "Calculator")
    }
    @Test func goesOnAfterAToolResult() async throws {
        let m = [
            system, Message(role: "user", content: "Open Calculator and work out 61 times 3."),
            Message(role: "assistant", content: "", calls: [ToolCall("open_app", ["name": "Calculator"]), ToolCall("type", ["text": "61*3="])]),
            Message(role: "tool", content: "Calculator is open and in front.", toolName: "open_app"),
            Message(role: "tool", content: "Typed.\n\nThe screen now:\nApp: Calculator\n[1] Text \"61×3\"\n[2] Text \"183\"", toolName: "type"),
        ]
        let r = try await brain.chat(m, tools: try await allTools())
        #expect(r.calls.isEmpty && r.content.contains("183"), "\(r)")
    }
    @Test func aScreenLargerThanTheContextStillGetsAnAnswer() async throws {
        let tree = (1...3000).map { "[\($0)] Button \"Item \($0)\"" }.joined(separator: "\n")
        let m = [
            system, Message(role: "user", content: "Click Item 7."), Message(role: "assistant", content: "", calls: [ToolCall("get_ui_tree", [:])]),
            Message(role: "tool", content: tree, toolName: "get_ui_tree"),
        ]
        let r = try await brain.chat(m, tools: try await allTools())
        #expect(r.calls.first?.name == "click" && elementID(r.calls.first?.args["id"]) == 7, "\(r)")
    }
    @Test func seesAnImage() async throws {
        let c = CGContext(
            data: nil, width: 400, height: 300, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        c.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1)); c.fill(CGRect(x: 0, y: 0, width: 400, height: 300))
        let d = NSMutableData(), out = CGImageDestinationCreateWithData(d, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(out, c.makeImage()!, nil); CGImageDestinationFinalize(out)
        let r = try await brain.look((d as Data).base64EncodedString(), "What color is this picture? One word.")
        #expect(r.lowercased().contains("red"), "\(r)")
    }
}
