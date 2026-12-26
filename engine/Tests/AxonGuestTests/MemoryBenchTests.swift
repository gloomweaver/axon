// Whether memories help a real model in a VM: the same requests without them, and with what an earlier, different request taught.
//   AXON_MEMORY_BENCH=1 ./test.sh engine --filter MemoryBenchTests
import Foundation
import Testing

@testable import AxonEngine

private let g = Guest("axon-memory")

private final class Chain: KeyPlace, @unchecked Sendable {
    var key: Data?
    func read(ask: Bool) throws -> Data? { key }
    func write(_ k: Data) throws { key = k }
    func remove() throws { key = nil }
}

@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["AXON_MEMORY_BENCH"] == "1"), .timeLimit(.minutes(35)))
struct MemoryBenchTests {
    /// `teach` is what a person asked for before, and `ask` is what is measured. With `tell`, the person said something to remember.
    struct Case { let name: String, teach: String?, tell: String?, ask: String, app: String, match: String }
    static let cases: [Case] = [
        .init(
            name: "wikipedia", teach: "Search for Alan Turing on en.wikipedia.org in Safari.", tell: nil, ask: "Search for Marie Curie on en.wikipedia.org in Safari.", app: "Safari",
            match: "Window \"Marie Curie"),
        .init(name: "youtube", teach: "Search for dogs on youtube.com in Safari.", tell: nil, ask: "Search for cats on youtube.com in Safari.", app: "Safari", match: "Window \"cats - YouTube"),
        .init(name: "own", teach: nil, tell: "Remember that when I say my helper, I mean Calculator", ask: "Open my helper and work out 12 times 7.", app: "Calculator", match: "\\b84\\b"),
    ]

    @MainActor @Test func compares() async throws {
        try await g.boot()
        try await VMInit.deploy(g.tart, g.name)
        try await g.connect()
        try await g.sh("defaults write -g ApplePersistenceIgnoreState -bool true; defaults write -g NSQuitAlwaysKeepsWindows -bool false")
        let brain = Ollama()
        _ = try await brain.chat([Message(role: "user", content: "Say ok.")], tools: []) // loading is not part of the measurement
        for c in Self.cases {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("axon-memory-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: folder) }
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let store = MemoryStore(folder, keys: Keys(Chain(), mark: folder.appendingPathComponent("mark"))) { true }
            try store.unlock()
            for _ in 0..<5 { try await run(c, c.ask, nil) }
            if let t = c.teach { try await run(c, t, store, teaching: true) }
            if let t = c.tell { try await run(c, t, store, teaching: true) }
            for m in try store.list().all { print("MEMORY \(c.name): \(m.text) [\(m.about)]") }
            for _ in 0..<5 { try await run(c, c.ask, store) }
        }
        try await g.close()
    }
    @MainActor private func run(_ c: Case, _ say: String, _ store: MemoryStore?, teaching: Bool = false) async throws {
        try await g.sh("pkill -x Safari; rm -rf ~/Library/Containers/com.apple.Safari/Data/Library/Safari/LastSession.plist; true")
        for (app, bundle) in [("Calculator", "com.apple.calculator"), ("TextEdit", "com.apple.TextEdit")] { try await g.fresh(app, bundle) }
        _ = try await g.call("open_app", ["name": "Finder"])
        let e = Engine(mode: .vmMacOS, sandbox: g.box, brain: Ollama()) { _, _ in try await g.open() }
        e.memories = store
        _ = try await e.target()
        var steps: [String] = []
        e.onLog = { steps.append(String($0.prefix(110))) }
        let start = Date(),
            limit = Task {
                try await pause(120); e.cancel()
            }
        let answer = (try? await e.run(say)) ?? "Error"
        let took = -start.timeIntervalSinceNow
        limit.cancel()
        await e.close()
        let screen = teaching ? "" : try await g.call("get_ui_tree", ["app_name": c.app]).text
        let result = teaching ? "" : screen.has(c.match) ? "ok" : "FAIL"
        print("RUN \(c.name) \(teaching ? "teaching" : store == nil ? "without" : "with") \(result) \(String(format: "%.1f", took)) s, \(max(0, steps.count - 1)) steps: \(answer.prefix(120))")
        for s in steps.dropLast() { print("    \(s)") }
    }
}
