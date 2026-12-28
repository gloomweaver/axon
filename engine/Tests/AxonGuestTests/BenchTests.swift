// Compares models and settings on a fixed set of spoken tasks, in a VM of its own.
// "+think" after a model name lets it think before every step.
//   AXON_BENCH=tasks.json AXON_BENCH_MODELS="qwen3:8b+think,qwen3.5:9b" ./test.sh engine --filter BenchTests
// The tasks are in tasks.json. Do not tune anything on those marked "unseen": they show whether a gain is real.
// loose.json has requests worded the way people talk. Those whose ids start with "apart" were not used to tune the prompt.
// AXON_BENCH_RUNS sets the repeats, AXON_BENCH_ONLY picks task ids, and AXON_BENCH_OUT collects one JSON line per run.
import Foundation
import Testing

@testable import AxonEngine

private func setting(_ name: String) -> String? { ProcessInfo.processInfo.environment[name].flatMap { $0.isEmpty ? nil : $0 } }
private func names(_ name: String) -> [String] { (setting(name) ?? "").split(separator: ",").map { String($0).trimmed } }

private struct Task: Decodable {
    struct Check: Decodable { var front: String?, tree: String?, shell: String?, match: String?, answer: String? }
    var id: String, say: String, before: String?, prior: String?, fresh: [String]?, testapp: Bool?, args: String?, check: [Check]
}
private struct TaskSet: Decodable { var tasks: [Task] }

@Suite(.serialized, .enabled(if: setting("AXON_BENCH") != nil), .timeLimit(.minutes(120)))
struct BenchTests {
    private static let acts: Set<String> = ["click", "type", "hotkey", "open_app", "run_shell"]

    @MainActor @Test func compares() async throws {
        let g = Guest("axon-bench")
        try await g.boot()
        try await g.sh("defaults write -g ApplePersistenceIgnoreState -bool true; defaults write -g NSQuitAlwaysKeepsWindows -bool false")
        let only = names("AXON_BENCH_ONLY")
        let tasks = try JSONDecoder().decode(TaskSet.self, from: Data(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("tasks.json"))).tasks.filter {
            only.isEmpty || only.contains($0.id)
        }
        for spec in names("AXON_BENCH_MODELS") {
            var brain = makeBrain(String(spec.prefix { $0 != "+" }))
            if var o = brain as? Ollama {
                o.think = spec.hasSuffix("+think")
                brain = o
            }
            _ = try await brain.chat([Message(role: "user", content: "Say ok.")], tools: []) // loading is not part of the measurement
            for run in 1...(Int(setting("AXON_BENCH_RUNS") ?? "") ?? 3) {
                for t in tasks { try await measure(t, spec, run, brain, g) }
            }
        }
        try await g.close()
    }

    @MainActor private func measure(_ t: Task, _ spec: String, _ run: Int, _ brain: Brain, _ g: Guest) async throws {
        try await prepare(t, g)
        let e = Engine(mode: .vmMacOS, sandbox: g.box, brain: brain) { _, _ in try await g.open() }
        _ = try await e.target() // so is connecting
        if let p = t.prior { _ = try? await e.run(p) } // what was asked just before, which is not measured
        let start = Date()
        var first: Double?, steps: [String] = []
        e.onLog = {
            steps.append(String(format: "%.1f ", -start.timeIntervalSinceNow) + $0)
            if first == nil, Self.acts.contains(String($0.prefix { $0 != " " })) { first = -start.timeIntervalSinceNow }
        }
        let limit = _Concurrency.Task {
            try await pause(180); e.cancel()
        }
        let answer: String
        do { answer = try await e.run(t.say) } catch { answer = "Error: \(error.localizedDescription)" }
        let total = -start.timeIntervalSinceNow
        limit.cancel()
        await e.close()
        var failed: [String] = []
        for c in t.check { if let why = try await problem(c, answer, g) { failed.append(why) } }
        let line = json([
            "task": t.id, "model": spec, "run": run, "first": first.map { ($0 * 100).rounded() / 100 } as Any? ?? NSNull(), "total": (total * 100).rounded() / 100, "ok": failed.isEmpty,
            "failed": failed, "steps": steps, "answer": answer,
        ])
        print("BENCH \(failed.isEmpty ? "ok  " : "FAIL") \(spec) \(t.id) \(String(format: "%.1f / %.1f s", first ?? -1, total)) \(answer.prefix(90))")
        guard let out = setting("AXON_BENCH_OUT") else { return }
        if !FileManager.default.fileExists(atPath: out) { FileManager.default.createFile(atPath: out, contents: nil) }
        let h = try FileHandle(forWritingTo: URL(fileURLWithPath: out))
        try h.seekToEnd(); try h.write(contentsOf: Data((line + "\n").utf8)); try h.close()
    }

    /// Every task starts from the same desktop: Finder in front and no app left over from the task before.
    private func prepare(_ t: Task, _ g: Guest) async throws {
        try await g.sh("pkill -x Safari; rm -rf ~/Library/Containers/com.apple.Safari/Data/Library/Safari/LastSession.plist; pkill -x axon-testapp; true")
        for (app, bundle) in [("Calculator", "com.apple.calculator"), ("TextEdit", "com.apple.TextEdit")] { try await g.fresh(app, bundle) }
        if let b = t.before { try await g.sh("setopt null_glob; \(b)") }
        if t.testapp == true { try await g.launch(t.args ?? "") }
        try await g.sh("open ~/Desktop") // new folders in some other places need a password
        _ = try await g.call("open_app", ["name": "Finder"])
        try await pause(1)
    }

    /// What is wrong, or nil. Screens get a moment to settle.
    private func problem(_ c: Task.Check, _ answer: String, _ g: Guest) async throws -> String? {
        if let a = c.answer { return answer.has(a) ? nil : "answer" }
        var seen = ""
        for _ in 0..<25 { // web pages take a while
            if let f = c.front {
                seen = try await g.front()
                if seen == f { return nil }
            } else if let app = c.tree {
                seen = try await g.call("get_ui_tree", ["app_name": app]).text
                if seen.has(c.match ?? "") { return nil }
            } else if let s = c.shell {
                seen = (try? await g.sh(s)) ?? ""
                if seen.has(c.match ?? "") { return nil }
            }
            try await pause(0.3)
        }
        return "\(c.front ?? c.tree ?? c.shell ?? "") showed: \(seen.prefix(300))"
    }
}
