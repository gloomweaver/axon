import Foundation
import Network

/// A scripted model on Ollama's port, for tests of the app around the model. "shell: CMD" becomes one run_shell call.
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
                // Long enough to see the thinking state.
                DispatchQueue.global().asyncAfter(deadline: .now() + 1.2) {
                    let out = answer(body)
                    c.send(
                        content: Data("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close\r\nContent-Length: \(out.count)\r\n\r\n".utf8) + out,
                        completion: .contentProcessed { _ in c.cancel() })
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
    private static func answer(_ body: Data) -> Data {
        let last = ((try? JSONSerialization.jsonObject(with: body)) as? [String: Any])?["messages"].flatMap { $0 as? [[String: Any]] }?.last ?? [:]
        let text = last["content"] as? String ?? ""
        var m: [String: Any] = ["role": "assistant", "content": "Finished: \(text.prefix(60))"]
        if last["role"] as? String == "user", text.hasPrefix("shell: ") {
            m = ["role": "assistant", "content": "", "tool_calls": [["function": ["name": "run_shell", "arguments": ["cmd": String(text.dropFirst(7))]]]]]
        }
        return try! JSONSerialization.data(withJSONObject: ["message": m])
    }
}
