import Foundation
import Network

/// A scripted model on Ollama's port, for tests of the app around the model. "shell: CMD" becomes one run_shell call.
/// "press: 1, 2, Add in Calculator" opens the app and clicks the buttons one by one. Reasoning comes first, in pieces.
enum StubModel {
    static func run() -> Never {
        let p = NWParameters.tcp
        p.allowLocalEndpointReuse = true
        p.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: 11434)
        let l = try! NWListener(using: p)
        l.newConnectionHandler = { c in
            c.start(queue: .global()); receive(c, Data())
        }
        l.start(queue: .global())
        dispatchMain()
    }
    private static func receive(_ c: NWConnection, _ so: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { d, _, done, e in
            let all = so + (d ?? Data())
            if let body = complete(all) {
                let thought = thought(body)
                c.send(content: Data("HTTP/1.1 200 OK\r\nContent-Type: application/x-ndjson\r\nConnection: close\r\n\r\n".utf8), completion: .idempotent)
                for (i, t) in thought.enumerated() {
                    DispatchQueue.global().asyncAfter(deadline: .now() + 0.4 * Double(i + 1)) { c.send(content: line(["role": "assistant", "content": "", "thinking": t]), completion: .idempotent) }
                }
                // Long enough to see the thinking state.
                DispatchQueue.global().asyncAfter(deadline: .now() + 1.2) {
                    c.send(content: line(answer(body)), contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in c.cancel() })
                }
            } else if done || e != nil {
                c.cancel()
            } else {
                receive(c, all)
            }
        }
    }
    private static func complete(_ d: Data) -> Data? {
        guard let end = d.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: d[..<end.lowerBound], as: UTF8.self).lowercased()
        let n = head.split(separator: "\r\n").first { $0.hasPrefix("content-length:") }.flatMap { Int($0.dropFirst(15).trimmingCharacters(in: .whitespaces)) } ?? 0
        return d.count - end.upperBound >= n ? d[end.upperBound...] : nil
    }
    private static func line(_ m: [String: Any]) -> Data { try! JSONSerialization.data(withJSONObject: ["message": m]) + Data("\n".utf8) }
    private static func messages(_ body: Data) -> [[String: Any]] { ((try? JSONSerialization.jsonObject(with: body)) as? [String: Any])?["messages"] as? [[String: Any]] ?? [] }
    private static func call(_ name: String, _ args: [String: Any]) -> [String: Any] {
        ["role": "assistant", "content": "", "tool_calls": [["function": ["name": name, "arguments": args]]]]
    }
    /// The buttons and the app of a "press:" task, and how many calls it has made.
    private static func presses(_ all: [[String: Any]]) -> (keys: [String], app: String, done: Int)? {
        guard let i = all.lastIndex(where: { $0["role"] as? String == "user" }), let text = all[i]["content"] as? String, text.hasPrefix("press: "), let to = text.range(of: " in ") else { return nil }
        let keys = text[text.index(text.startIndex, offsetBy: 7)..<to.lowerBound].components(separatedBy: ", ")
        return (keys, String(text[to.upperBound...]), all[i...].filter { $0["role"] as? String == "tool" }.count)
    }
    private static func thought(_ body: Data) -> [String] {
        guard let p = presses(messages(body)) else { return [] }
        if p.done == 0 { return ["Okay, \(p.app) is not open yet. ", "I need to open \(p.app) first. "] }
        return p.done <= p.keys.count ? ["The next button is \(p.keys[p.done - 1]). "] : ["The display shows the result. "]
    }
    private static func answer(_ body: Data) -> [String: Any] {
        let all = messages(body), last = all.last ?? [:]
        if let p = presses(all) {
            if p.done == 0 { return call("open_app", ["name": p.app]) }
            guard p.done <= p.keys.count else { return ["role": "assistant", "content": "Pressed \(p.keys.count) buttons in \(p.app)."] }
            let screen = (last["content"] as? String ?? "").components(separatedBy: "\n").first { $0.contains("] Button \"\(p.keys[p.done - 1])\"") } ?? ""
            return call("click", ["id": screen.drop { $0 != "[" }.dropFirst().prefix { $0.isNumber }.description])
        }
        let text = last["content"] as? String ?? ""
        var m: [String: Any] = ["role": "assistant", "content": "Finished: \(text.prefix(60))"]
        if last["role"] as? String == "user", text.hasPrefix("shell: ") {
            m = call("run_shell", ["cmd": String(text.dropFirst(7))])
        }
        return m
    }
}
