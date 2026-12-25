import Foundation

/// Runs commands in a guest over SSH. Variables travel over stdin into the environment of that one command, so they are
/// in no command line, no log and no file.
final class RemoteShell: Sendable {
    private let program: String, args: [String], shell: String
    init(program: String = "/usr/bin/ssh", args: [String], shell: String) { self.program = program; self.args = args; self.shell = shell }

    /// The command gets a process group of its own. When stdin ends, because the caller gave up, the whole group is killed.
    private static let script = #"""
        while read -r k v && [ -n "$k" ]; do export "$k=$(printf %s "$v" | base64 -d)"; done
        set -m
        exec 3<&0
        "$1" -lc "$2" </dev/null 3<&- & p=$!
        (cat <&3 >/dev/null; kill -KILL -- -$p) >/dev/null 2>&1 & w=$!
        set +m
        wait $p 2>/dev/null; c=$?
        printf '\n%s %s\n' "$3" "$c" >&2
        exec 2>/dev/null
        kill -- -$w
        """#

    func run(_ cmd: String, environment: [(name: String, value: String)], timeout: Double, limit: Int = 64_000) async throws -> ToolOutput {
        let p = Process(), i = Pipe(), o = Pipe(), e = Pipe(), end = "axon-end-\(UUID().uuidString)"
        p.executableURL = URL(fileURLWithPath: program)
        p.arguments = args + [(["/bin/bash", "-c", Self.script, "axon", shell, cmd, end]).map(shellQuote).joined(separator: " ")]
        p.standardInput = i; p.standardOutput = o; p.standardError = e
        _ = fcntl(i.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try p.run()
        let out = Collected(limit), err = Collected(limit)
        o.fileHandleForReading.readabilityHandler = { out.add($0) }
        e.fileHandleForReading.readabilityHandler = { err.add($0) }
        defer { o.fileHandleForReading.readabilityHandler = nil; e.fileHandleForReading.readabilityHandler = nil }
        try? i.fileHandleForWriting.write(contentsOf: Data((environment.map { "\($0.name) \(Data($0.value.utf8).base64EncodedString())\n" }.joined() + "\n").utf8))

        let deadline = Date(timeIntervalSinceNow: timeout), mark = Data("\n\(end) ".utf8)
        var code: Int?, late = false, grace: Date?
        while true {
            if code == nil, let c = err.number(after: mark) { code = c; grace = Date(timeIntervalSinceNow: 0.3) }
            // A background child may hold the output open. It is not waited for.
            if out.ended && err.ended || grace.map({ Date() > $0 }) == true { break }
            if Task.isCancelled || Date() > deadline { late = code == nil; break }
            try? await Task.sleep(for: .milliseconds(20))
        }
        try? i.fileHandleForWriting.close()
        if late { for _ in 0..<50 where p.isRunning { try? await Task.sleep(for: .milliseconds(20)) } } // gives the kill time to arrive
        if p.isRunning { p.terminate() }
        try Task.checkCancellation()
        var stderr = err.text(before: mark)
        if code == nil, !late { stderr += "\nThe connection to the sandbox ended." }
        var text = out.text()
        if !stderr.isEmpty { text += (text.isEmpty || text.hasSuffix("\n") ? "" : "\n") + "stderr:\n" + stderr }
        if out.full || err.full { text += "\n(output truncated)" }
        text += (text.isEmpty || text.hasSuffix("\n") ? "" : "\n") + (late ? "Timed out after \(Int(timeout)) s and was killed." : "exit code \(code ?? 255)")
        return ToolOutput(text, structured: ["stdout": out.text(), "stderr": stderr, "exit_code": code.map { $0 as Any } ?? NSNull(), "timed_out": late], isError: code != 0)
    }

    private final class Collected: @unchecked Sendable {
        private let lock = NSLock(), limit: Int
        private var data = Data(), tail = Data(), done = false, over = false
        init(_ limit: Int) { self.limit = limit }
        var ended: Bool { lock.withLock { done } }
        var full: Bool { lock.withLock { over } }
        func add(_ h: FileHandle) {
            let d = h.availableData
            lock.withLock {
                if d.isEmpty { done = true; h.readabilityHandler = nil }
                if data.count + d.count > limit { over = true }
                data += d.prefix(max(0, limit - data.count))
                tail = Data((tail + d).suffix(200)) // the end marker is here even when the output was cut
            }
        }
        func number(after mark: Data) -> Int? {
            lock.withLock {
                guard let r = tail.range(of: mark), case let rest = tail[r.upperBound...], rest.last == 0x0A else { return nil }
                return Int(String(decoding: rest, as: UTF8.self).trimmed)
            }
        }
        func text(before mark: Data? = nil) -> String {
            lock.withLock { String(decoding: mark.flatMap { data.range(of: $0) }.map { data[..<$0.lowerBound] } ?? data[...], as: UTF8.self) }
        }
    }
}
