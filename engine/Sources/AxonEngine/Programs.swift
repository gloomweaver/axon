import Darwin
import Foundation

public struct RunResult: Sendable {
    public var code: Int32, stdout: String, stderr: String
    public init(code: Int32, stdout: String, stderr: String) { self.code = code; self.stdout = stdout; self.stderr = stderr }
}

public enum Programs {
    /// Apps do not inherit the shell's PATH, so the usual places are searched directly.
    public static func path(_ name: String) throws -> String {
        if name.hasPrefix("/") { return name }
        for d in ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"] where access("\(d)/\(name)", X_OK) == 0 { return "\(d)/\(name)" }
        throw AxonError("\(name) is not installed.")
    }

    /// Runs a program to its end. Its output is read while it runs, so a full pipe never blocks it.
    public static func run(_ name: String, _ args: [String], input: Data? = nil) async throws -> RunResult {
        let p = Process(), out = Pipe(), err = Pipe(), inp = Pipe()
        p.executableURL = URL(fileURLWithPath: try path(name))
        p.arguments = args
        p.standardOutput = out; p.standardError = err
        p.standardInput = input == nil ? FileHandle.nullDevice : inp
        return try await withCheckedThrowingContinuation { k in
            DispatchQueue.global().async {
                do { try p.run() } catch { return k.resume(throwing: error) }
                let g = DispatchGroup()
                var o = Data(), e = Data()
                DispatchQueue.global().async(group: g) { o = out.fileHandleForReading.readDataToEndOfFile() }
                DispatchQueue.global().async(group: g) { e = err.fileHandleForReading.readDataToEndOfFile() }
                if let input {
                    _ = fcntl(inp.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
                    try? inp.fileHandleForWriting.write(contentsOf: input)
                    try? inp.fileHandleForWriting.close()
                }
                g.wait(); p.waitUntilExit()
                k.resume(returning: RunResult(code: p.terminationStatus, stdout: String(decoding: o, as: UTF8.self), stderr: String(decoding: e, as: UTF8.self)))
            }
        }
    }
}

/// A helper program that also ends when Axon crashes or is killed: a shell waits on a pipe that only Axon holds open.
public final class Helper: @unchecked Sendable {
    private let process = Process(), hold = Pipe()
    public init(_ name: String, _ args: [String]) throws {
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "\"$@\" </dev/null >/dev/null 2>&1 & cat >/dev/null; kill $!", "axon-helper", try Programs.path(name)] + args
        process.standardInput = hold
        try process.run()
    }
    public func stop() { try? hold.fileHandleForWriting.close() }
    deinit { stop() }
}
