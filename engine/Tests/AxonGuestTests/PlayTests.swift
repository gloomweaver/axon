// Gives Axon each request, one a line, several times, in a VM of its own, and keeps what it did: the steps, the programs it wrote and pictures.
// AXON_PLAY_PAGES is a folder of web pages, which the VM then offers at http://localhost:8000.
// With AXON_PLAY_FRESH=1 every run writes its own program instead of using the one saved by the run before.
//   AXON_PLAY="Open example.com and win the game" AXON_PLAY_RUNS=2 AXON_PLAY_OUT=folder ./test.sh engine --filter PlayTests
import Foundation
import Testing

@testable import AxonEngine

private func setting(_ name: String) -> String? { ProcessInfo.processInfo.environment[name].flatMap { $0.isEmpty ? nil : $0 } }

/// Writes down every program and answer of the model.
private final class Notes: Brain {
    let brain: Brain, out: URL, name: String; var n = 0
    init(_ b: Brain, _ o: URL, _ name: String) { brain = b; out = o; self.name = name }
    func chat(_ m: [Message], tools: [Tool]) async throws -> Message {
        let start = Date(), r = try await brain.chat(m, tools: tools)
        n += 1
        let file = String(format: "%@-%02d", name, n)
        for (i, p) in (m.last?.images ?? []).enumerated() { try Data(base64Encoded: p)?.write(to: out.appendingPathComponent("\(file)-\(i).png")) }
        let calls = r.calls.map { "\($0.name) \(json($0.args))" }.joined(separator: "\n")
        try Data("ASKED:\n\(m.last?.content ?? "")\n\nANSWERED in \(Int(-start.timeIntervalSinceNow)) s:\n\(r.content)\n\(calls)\n".utf8).write(to: out.appendingPathComponent("\(file).txt"))
        return r
    }
    func look(_ i: String, _ q: String) async throws -> String { try await brain.look(i, q) }
    func brief(_ limit: Int) -> Brain { Notes(brain.brief(limit), out, "\(name)-check\(n)") }
}

/// The key of a test stays in memory.
private final class NoKeychain: KeyPlace, @unchecked Sendable {
    var key: Data?
    func read(ask _: Bool) throws -> Data? { key }
    func write(_ k: Data) throws { key = k }
    func remove() throws { key = nil }
}

@Suite(.enabled(if: setting("AXON_PLAY") != nil))
struct PlayTests {
    @MainActor @Test func plays() async throws {
        let g = Guest("axon-play"), out = URL(fileURLWithPath: setting("AXON_PLAY_OUT")!)
        try await g.boot()
        try await g.sh("defaults write -g ApplePersistenceIgnoreState -bool true; defaults write -g NSQuitAlwaysKeepsWindows -bool false")
        // Notifications that stay, or a display that goes to sleep, would hide the window for the whole test.
        try await g.sh("launchctl bootout gui/$(id -u)/com.apple.notificationcenterui.agent; pkill -x NotificationCenter; (nohup caffeinate -d -u -t 7200 >/dev/null 2>&1 &); true")
        if let pages = setting("AXON_PLAY_PAGES") {
            try await g.sh("mkdir -p ~/pages")
            for f in try FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: pages), includingPropertiesForKeys: nil) { try await g.sh("cat > ~/pages/\(f.lastPathComponent)", try Data(contentsOf: f)) }
            let server = #"use IO::Socket; my $s = IO::Socket::INET->new(LocalAddr => "127.0.0.1", LocalPort => 8000, Listen => 9, ReuseAddr => 1) or die; while (my $c = $s->accept) { my ($f) = (<$c> // "") =~ m{^GET /([\w.]+)}; while (<$c>) { last if /^\s*$/ } local $/; my ($h, $b) = (undef, ""); $b = <$h> if $f && open($h, "<", $f); print $c "HTTP/1.0 200 OK\r\nContent-Type: text/html\r\nContent-Length: " . length($b) . "\r\n\r\n$b"; close $c }"#
            try await g.sh("cat > ~/pages/server.pl; cd ~/pages; (nohup perl server.pl >/dev/null 2>&1 &); true", server)
        }
        func programs(_ folder: URL) throws -> ProgramStore {
            let keys = Keys(NoKeychain(), mark: folder.appendingPathComponent("mark"))
            try keys.make()
            return ProgramStore(folder.appendingPathComponent("programs"), keys: keys)
        }
        var store = try programs(out)
        let asks = setting("AXON_PLAY")!.components(separatedBy: "\n"), runs = Int(setting("AXON_PLAY_RUNS") ?? "") ?? 1
        for (n, ask) in asks.flatMap({ Array(repeating: $0, count: runs) }).enumerated() {
            let run = "\(n / runs + 1).\(n % runs + 1)", here = out.appendingPathComponent(run)
            try FileManager.default.createDirectory(at: here, withIntermediateDirectories: true)
            if setting("AXON_PLAY_FRESH") != nil { store = try programs(here) }
            try await g.sh("pkill -x Safari; rm -rf ~/Library/Containers/com.apple.Safari/Data/Library/{Safari/LastSession.plist,WebKit/WebsiteData}; true")
            let e = Engine(mode: .vmMacOS, sandbox: g.box, brain: Notes(makeBrain(), here, "step"), coder: Notes(makeCoder(), here, "code"), programs: store) { _, _ in try await g.open() }
            _ = try await e.target()
            let start = Date()
            func note(_ s: String) {
                let line = "PLAY \(run) \(String(format: "%6.1f", -start.timeIntervalSinceNow)) \(s.prefix(400))\n", file = out.appendingPathComponent("steps.txt")
                try? Data(((try? String(contentsOf: file, encoding: .utf8)) ?? "").appending(line).utf8).write(to: file)
            }
            e.onLog = note
            let limit = Task { try await pause((Double(setting("AXON_PLAY_MINUTES") ?? "") ?? 15) * 60); e.cancel() }
            let answer = (try? await e.run(ask)) ?? "failed"
            limit.cancel()
            note("ANSWER \(answer)")
            await e.close()
            try? await g.screen("shot", here.appendingPathComponent("end.png").path)
        }
        try await g.close()
    }
}
