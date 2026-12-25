// A profile from setup to its end, in one VM at a time. All secrets are invented, and an echo server on this Mac stands in for the internet.
import Foundation
import Network
import Testing

@testable import AxonEngine

/// Answers every request with itself.
private final class Internet: @unchecked Sendable {
    private let listener: NWListener, lock = NSLock()
    private var seen: [String] = []
    var requests: [String] { lock.withLock { seen } }
    init() throws { listener = try NWListener(using: .tcp, on: .any) }
    deinit { listener.cancel() }
    func start() async -> UInt16 {
        listener.newConnectionHandler = { [weak self] c in
            Task {
                let w = Wire(c)
                try? await w.start()
                guard let d = try? await w.read(through: "\r\n\r\n", limit: 65_536) else { return w.close() }
                self?.lock.withLock { self?.seen.append(String(decoding: d, as: UTF8.self)) }
                try? await w.write(Data("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: \(d.count)\r\n\r\n".utf8) + d)
                w.end()
            }
        }
        return await withCheckedContinuation { k in
            listener.stateUpdateHandler = { [listener] in if case .ready = $0 { listener.stateUpdateHandler = nil; k.resume(returning: listener.port!.rawValue) } }
            listener.start(queue: .global())
        }
    }
}
private struct Values: SecretStore {
    final class Box: @unchecked Sendable { var all: [String: String] = ["key": "invented-proxy-value", "token": "invented-env-value"] }
    let box = Box()
    func get(_: String, _ a: String) -> String? { box.all[a] }
    func set(_: String, _ a: String, _ v: String) { box.all[a] = v }
    func remove(_: String, _ a: String) { box.all[a] = nil }
    func removeAll(_: String) { box.all = [:] }
}

@Suite(.enabled(if: guestTests), .serialized)
@MainActor
struct ProfileGuestTests {
    /// Sets a cookie that lasts, and writes down what comes back.
    static let site = #"""
        use IO::Socket::INET; my $s=IO::Socket::INET->new(LocalAddr=>'127.0.0.1',LocalPort=>8765,Listen=>9,ReuseAddr=>1) or die;
        $SIG{CHLD}="IGNORE"; while(my $c=$s->accept){ next if fork; my $h=''; while(<$c>){last if /^\r?\n$/;$h.=$_} open L,'>>/tmp/site.log'; print L $h; close L;
        print $c "HTTP/1.1 200 OK\r\nSet-Cookie: session=invented42; Max-Age=864000; Path=/\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello"; close $c; exit }
        """#

    /// For images from before profiles. AXON_TEST_CACHE is a folder with chrome.dmg and debs/ in it.
    static let installChrome: [Mode: String] = [
        .vmLinux: "command -v google-chrome >/dev/null || sudo dpkg -i /mnt/shared/workspace/debs/*.deb >/dev/null",
        .vmMacOS: """
        [ -d '/Applications/Google Chrome.app' ] && exit 0
        cp '/Volumes/My Shared Files/workspace/chrome.dmg' /tmp/c.dmg && hdiutil attach -nobrowse -quiet -mountpoint /tmp/c /tmp/c.dmg
        cp -R '/tmp/c/Google Chrome.app' /Applications/ && hdiutil detach -quiet /tmp/c
        """,
    ]

    @Test(arguments: [Mode.vmLinux, .vmMacOS])
    func aProfileFromSetupToItsEnd(_ target: Mode) async throws {
        let linux = target == .vmLinux, fm = FileManager.default, tart = Tart(), shell = linux ? "/bin/bash" : "/bin/zsh"
        let d = fm.temporaryDirectory.appendingPathComponent("axon-guest-\(UUID().uuidString.prefix(8))")
        try fm.createDirectory(at: d.appendingPathComponent("docs"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: d) }
        try "from the Mac".write(to: d.appendingPathComponent("docs/note.txt"), atomically: true, encoding: .utf8)
        try "[user]\n\tname = Invented\n".write(to: d.appendingPathComponent("gitconfig"), atomically: true, encoding: .utf8)
        let app = d.appendingPathComponent("Tiny.app/Contents/MacOS")
        try fm.createDirectory(at: app, withIntermediateDirectories: true)
        try fm.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: app.appendingPathComponent("Tiny"))

        let home = linux ? "/home/admin" : "/Users/admin", store = ProfileStore(root: d.appendingPathComponent("profiles"), secrets: Values())
        var p = Profile(name: "test", target: target)
        p.browser.enabled = true
        p.egressAllowlist = ["api.example.com"]
        p.mountsRO = [.init(host: d.path + "/gitconfig", guest: home + "/.gitconfig"), .init(host: d.path + "/docs", guest: "/opt/shared docs/here")]
        if !linux { p.apps = [d.path + "/Tiny.app"] }
        p.secrets = [.init(env: "KEY", mode: .proxy, allowDomains: ["api.example.com"]), .init(env: "TOKEN", mode: .env)]
        try store.save(p)

        let internet = try Internet(), port = await internet.start()
        var c = VMConfig()
        c.workspace = URL(fileURLWithPath: ProcessInfo.processInfo.environment["AXON_TEST_CACHE"] ?? d.path + "/workspace")
        let warnings = Warnings(), config = c
        func session() -> ProfileSession {
            let s = ProfileSession(p, store: store, tart: tart, vm: config) { warnings.add($0) }
            s.dial = { _, _, _ in
                let w = Wire(NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)); try await w.start(); return w
            }
            s.onGuest = { vm in
                try await tart.guest(vm, Self.installChrome[target]!, shell: shell)
                try await tart.guest(vm, "cat > /tmp/site.pl; (nohup perl /tmp/site.pl >/dev/null 2>&1 &)", input: Data(Self.site.utf8), shell: shell)
            }
            return s
        }
        func open(_ vm: String, _ url: String) async throws {
            let linuxOpen = "set -a; . ~/.config/environment.d/axon.conf; set +a; (nohup google-chrome --no-first-run '\(url)' >/dev/null 2>&1 </dev/null &)"
            let macOpen = "open -a '/Applications/Google Chrome.app' --args --no-first-run; sleep 2; open -a '/Applications/Google Chrome.app' '\(url)'"
            try await tart.guest(vm, linux ? linuxOpen : macOpen, shell: shell)
        }
        func visited(_ vm: String, _ what: String) async throws {
            do { try await until(what, seconds: 60) { try await tart.guest(vm, "cat /tmp/site.log 2>/dev/null; true", shell: shell).contains(what) } } catch {
                // What the guest looks like, since its VM is deleted right after this.
                print(
                    try await tart.guest(
                        vm,
                        "which perl; pgrep -fl 'perl|hrome' | cut -c1-200 | head; curl -sS -m 3 http://127.0.0.1:8765/check 2>&1; ls -la ~/Library/Application\\ Support/Google /Applications 2>&1; true",
                        shell: shell))
                if !linux {
                    let r = try await tart.guest(vm, "screencapture -x /tmp/s.png; sips -Z 1200 -s format jpeg /tmp/s.png --out /tmp/s.jpg >/dev/null; base64 -i /tmp/s.jpg", shell: shell)
                    try Data(base64Encoded: r, options: .ignoreUnknownCharacters)?.write(to: shots.appendingPathComponent("profile.jpg"))
                }
                throw error
            }
        }

        let first = session()
        try await first.setUp(headless: true) {
            let vm = first.session!
            try await open(vm, "http://127.0.0.1:8765/first")
            try await visited(vm, "GET /first")
        }
        #expect(first.session == nil)
        let saved = try Data(contentsOf: store.browser("test").appendingPathComponent("Default/Cookies"))
        #expect(saved.range(of: Data("invented42".utf8)) == nil)

        let s = session()
        let t = try await s.connect(), vm = s.session!
        do {
            // Signed in, although this VM has never been on the site.
            try await open(vm, "http://127.0.0.1:8765/second")
            try await visited(vm, "Cookie: session=invented42")
            try await open(vm, "https://api.example.com/from-the-browser")
            try await until("the browser's request", seconds: 30) { internet.requests.contains { $0.hasPrefix("GET /from-the-browser") } }

            func sh(_ cmd: String) async throws -> String { try await t.call("run_shell", ["cmd": cmd]).text }
            let echo = try await sh("curl -sS -m 20 -H \"Authorization: Bearer $KEY\" https://api.example.com/v1; echo; echo $KEY")
            #expect(internet.requests.last?.contains("Authorization: Bearer invented-proxy-value") == true, "\(echo)")
            #expect(echo.contains("Bearer ********************") && echo.contains("AXON_SECRET_KEY_") && !echo.contains("invented"))
            #expect(try await sh("curl -sS -m 20 https://example.org 2>&1").contains("403"))
            #expect(warnings.all.contains { $0.contains("example.org") })
            // Around the proxy there is nothing.
            #expect(try await sh("curl -sS -m 5 --noproxy '*' http://1.1.1.1 2>&1; ping -c 1 -t 3 192.168.64.1 2>&1").contains("exit code 0") == false)

            #expect(try await sh("printf %s \"$TOKEN\" | wc -c; echo $TOKEN").contains("18\n******************"))
            let files = "~/.zshrc ~/.zprofile ~/.profile ~/.bashrc /etc/environment"
            #expect(try await tart.guest(vm, "echo \"[$TOKEN$KEY]\"; cat \(files) 2>/dev/null | grep -c invented; true", shell: shell).trimmed == "[]\n0")

            #expect(try await sh("git config --global user.name; cat '/opt/shared docs/here/note.txt'").contains("Invented\nfrom the Mac"))
            #expect(try await sh("echo x >> ~/.gitconfig; touch '/opt/shared docs/here/new'").hasSuffix("exit code 1"))
            #expect(try String(contentsOf: d.appendingPathComponent("gitconfig"), encoding: .utf8).hasSuffix("Invented\n") && !fm.fileExists(atPath: d.path + "/docs/new"))
            if !linux { #expect(try await sh("/Applications/Tiny.app/Contents/MacOS/Tiny").hasSuffix("exit code 0")) }
            #expect(try ok(try await t.call("open_app", ["name": "Google Chrome"])).text.contains("is open"))
        } catch { await t.close(); await s.end(); throw error }
        await t.close()
        await s.end()
        #expect(try await tart.info(vm) == nil)
        #expect(try fm.contentsOfDirectory(atPath: "/tmp").contains { $0.hasPrefix("axon-profile-") && $0.contains(vm.suffix(8)) } == false)
        #expect(try Data(contentsOf: store.browser("test").appendingPathComponent("Default/Cookies")) == saved)
    }
    final class Warnings: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        var all: [String] { lock.withLock { lines } }
        func add(_ s: String) { lock.withLock { lines.append(s) } }
    }
}
