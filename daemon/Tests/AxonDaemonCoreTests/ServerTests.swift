import Foundation
import Testing

@testable import AxonDaemonCore

final class Stub: ToolProvider {
    let definitions: [[String: Any]] = [["name": "echo", "inputSchema": ["type": "object"]]]
    var cancelled = false
    func call(_ name: String, _ args: [String: Any], cancel: Cancellation) throws -> ToolResult? {
        switch name {
        case "echo": return .text(args["t"] as? String ?? "")
        case "boom": throw ToolError("broken")
        case "wait":
            for _ in 0..<100 { if cancel.isCancelled { cancelled = true; return .text("cancelled") }; usleep(20_000) }
            return .text("finished")
        default: return nil
        }
    }
}
func json(_ d: Data?) -> [String: Any] { (try? JSONSerialization.jsonObject(with: d ?? Data())) as? [String: Any] ?? [:] }
func rpc(_ method: String, _ params: [String: Any] = [:], id: Any? = 1) -> Data {
    var m: [String: Any] = ["jsonrpc": "2.0", "method": method, "params": params]
    if let id { m["id"] = id }
    return try! JSONSerialization.data(withJSONObject: m)
}

@Suite struct MCPTests {
    let s = MCPServer(tools: Stub())
    @Test func negotiatesVersion() {
        func v(_ asked: String) -> String? { (json(s.handle(rpc("initialize", ["protocolVersion": asked]), scope: "a"))["result"] as? [String: Any])?["protocolVersion"] as? String }
        #expect(v("2025-06-18") == "2025-06-18")
        #expect(v("1999-01-01") == "2025-11-25")
    }
    @Test func toolFailureIsAResultUnknownToolIsAnError() {
        let r = json(s.handle(rpc("tools/call", ["name": "boom"]), scope: "a"))["result"] as? [String: Any]
        #expect(r?["isError"] as? Bool == true)
        #expect((json(s.handle(rpc("tools/call", ["name": "nope"]), scope: "a"))["error"] as? [String: Any])?["code"] as? Int == -32602)
    }
    @Test func notificationsAndGarbage() {
        #expect(s.handle(rpc("notifications/initialized", id: nil), scope: "a") == nil)
        #expect((json(s.handle(Data("{".utf8), scope: "a"))["error"] as? [String: Any])?["code"] as? Int == -32700)
    }
    @Test func cancelOnlyReachesItsOwnClient() async {
        let stub = Stub(), s = MCPServer(tools: stub)
        let t = Task.detached { s.handle(rpc("tools/call", ["name": "wait"], id: 7), scope: "a") }
        try? await Task.sleep(for: .milliseconds(100))
        _ = s.handle(rpc("notifications/cancelled", ["requestId": 7], id: nil), scope: "b")
        try? await Task.sleep(for: .milliseconds(100))
        #expect(!stub.cancelled)
        _ = s.handle(rpc("notifications/cancelled", ["requestId": 7], id: nil), scope: "a")
        _ = await t.value
        #expect(stub.cancelled)
    }
    @Test func aCallCancelledBeforeItStartsNeverRunsItsCourse() {
        let stub = Stub(), s = MCPServer(tools: stub)
        _ = s.handle(rpc("notifications/cancelled", ["requestId": 8], id: nil), scope: "a")
        _ = s.handle(rpc("tools/call", ["name": "wait"], id: 8), scope: "a")
        #expect(stub.cancelled)
    }
}

@Suite struct ShellTests {
    @Test func outputAndStatus() throws {
        let r = try Shell.run("echo hi; echo no >&2; exit 3", timeout: 10)
        #expect(r.stdout == "hi\n" && r.stderr == "no\n" && r.exitCode == 3)
    }
    @Test func timeoutKillsChildren() throws {
        let mark = "31.\(Int.random(in: 10_000...99_999))"
        let start = Date()
        let r = try Shell.run("sleep \(mark) & sleep \(mark)", timeout: 1)
        #expect(r.timedOut && Date().timeIntervalSince(start) < 5)
        usleep(200_000)
        #expect(try Shell.run("pgrep -f '^sleep \(mark)'", timeout: 5).exitCode == 1)
    }
    @Test func backgroundChildDoesNotHang() throws {
        let start = Date()
        #expect(try Shell.run("sleep 5 & echo done", timeout: 10).stdout == "done\n")
        #expect(Date().timeIntervalSince(start) < 3)
    }
    @Test func boundsOutput() throws {
        let r = try Shell.run("yes | head -c 5000000", timeout: 20)
        #expect(r.truncated && r.stdout.utf8.count == 64_000 && r.exitCode == 0)
    }
}

@Suite struct HTTPTests {
    static func request(_ port: UInt16, _ body: Data?, _ headers: [String: String], path: String = "/mcp") async throws -> (Int, String, HTTPURLResponse) {
        var r = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
        if let body { r.httpMethod = "POST"; r.httpBody = body }
        for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
        let (d, resp) = try await URLSession(configuration: .ephemeral).data(for: r)
        let h = resp as! HTTPURLResponse
        return (h.statusCode, String(decoding: d, as: UTF8.self), h)
    }
    @Test func authOriginAndFormats() async throws {
        var token = "one"
        let s = HTTPServer(server: MCPServer(tools: Stub()), address: .tcp(host: "127.0.0.1", port: 0)) { token }
        let port = try s.start()
        defer { s.stop() }
        let ping = rpc("ping")
        #expect(try await Self.request(port, ping, [:]).0 == 401)
        #expect(try await Self.request(port, ping, ["Authorization": "Bearer two"]).0 == 401)
        #expect(try await Self.request(port, ping, ["Authorization": "Bearer one", "Origin": "http://evil.example"]).0 == 403)
        #expect(try await Self.request(port, nil, ["Authorization": "Bearer one"]).0 == 405)
        #expect(try await Self.request(port, nil, [:], path: "/health").0 == 200)
        let plain = try await Self.request(port, ping, ["Authorization": "Bearer one", "Accept": "application/json"])
        #expect(plain.0 == 200 && plain.1.hasPrefix("{"))
        let sse = try await Self.request(port, ping, ["Authorization": "Bearer one", "Accept": "application/json, text/event-stream"])
        #expect(sse.1.hasPrefix("event: message\ndata: {") && sse.2.value(forHTTPHeaderField: "Content-Type") == "text/event-stream")
        #expect(try await Self.request(port, rpc("notifications/initialized", id: nil), ["Authorization": "Bearer one"]).0 == 202)
        token = ""
        #expect(try await Self.request(port, ping, ["Authorization": "Bearer "]).0 == 401)
    }
    @Test func hangUpCancels() async throws {
        let stub = Stub()
        let s = HTTPServer(server: MCPServer(tools: stub), address: .tcp(host: "127.0.0.1", port: 0)) { "t" }
        let port = try s.start()
        defer { s.stop() }
        let t = Task { try await Self.request(port, rpc("tools/call", ["name": "wait"]), ["Authorization": "Bearer t"]) }
        try await Task.sleep(for: .milliseconds(300))
        t.cancel()
        try await Task.sleep(for: .milliseconds(500))
        #expect(stub.cancelled)
    }
    @Test func unixSocketIsPrivateAndSparesFiles() throws {
        let dir = NSTemporaryDirectory()
        let path = dir + "ax\(Int.random(in: 0...99_999)).sock"
        let s = HTTPServer(server: MCPServer(tools: Stub()), address: .unix(path: path), token: nil)
        try s.start()
        defer { s.stop(); unlink(path) }
        var st = stat()
        #expect(lstat(path, &st) == 0 && st.st_mode & 0o777 == 0o600)
        #expect(try Shell.run("curl -s --unix-socket '\(path)' -d '{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}' http://x/mcp", timeout: 10).stdout.contains("\"result\""))
        let file = path + ".txt"
        try "keep".write(toFile: file, atomically: true, encoding: .utf8)
        defer { unlink(file) }
        #expect(throws: ToolError.self) { try HTTPServer(server: MCPServer(tools: Stub()), address: .unix(path: file), token: nil).start() }
        #expect(try String(contentsOfFile: file, encoding: .utf8) == "keep")
    }
}
