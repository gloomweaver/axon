import Foundation
import Testing

@testable import AxonEngine

final class MemorySecrets: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var all: [String: [String: String]] = [:]
    func get(_ s: String, _ a: String) -> String? { lock.withLock { all[s]?[a] } }
    func set(_ s: String, _ a: String, _ v: String) { lock.withLock { all[s, default: [:]][a] = v } }
    func remove(_ s: String, _ a: String) { lock.withLock { _ = all[s]?.removeValue(forKey: a) } }
    func removeAll(_ s: String) { lock.withLock { all[s] = nil } }
}

/// A folder that goes away with the test.
final class Scratch {
    let url: URL
    init() throws {
        url = URL(fileURLWithPath: HostPath.real("/tmp")!).appendingPathComponent("axon-test-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
    deinit { try? FileManager.default.removeItem(at: url) }
    func write(_ path: String, _ text: String = "x") throws {
        let u = url.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: u, atomically: true, encoding: .utf8)
    }
    func read(_ path: String) -> String? { try? String(contentsOf: url.appendingPathComponent(path), encoding: .utf8) }
}

struct ProfileTests {
    let full = """
        {"name":"billing","target":"vm_macos","browser":{"enabled":true,"engine":"chromium"},
         "mounts_ro":[{"host":"~/.gitconfig","guest":"/Users/admin/.gitconfig"}],"apps":["/Applications/SomeTool.app"],
         "secrets":[{"env":"STRIPE_API_KEY","keychain_account":"stripe_api_key","mode":"proxy","allow_domains":["api.stripe.com"]},
                    {"env":"GH_TOKEN","keychain_account":"gh_token","mode":"env"}],
         "egress_allowlist":["api.stripe.com","dashboard.stripe.com"]}
        """
    func parse(_ changes: (String, String)...) throws -> Profile {
        var t = full
        for (a, b) in changes { #expect(t.contains(a)); t = t.replacingOccurrences(of: a, with: b) }
        return try Profile.parse(Data(t.utf8), home: "/Users/someone")
    }
    func refused(_ part: String, _ changes: (String, String)...) {
        var t = full
        for (a, b) in changes { #expect(t.contains(a)); t = t.replacingOccurrences(of: a, with: b) }
        #expect { try Profile.parse(Data(t.utf8), home: "/Users/someone") } throws: { "\($0)".contains(part) }
    }

    @Test func readsTheWholeManifest() throws {
        let p = try parse()
        #expect(p.target == .vmMacOS && p.browser.enabled && p.mountsRO[0].guest == "/Users/admin/.gitconfig" && p.secrets[1].mode == .env)
        #expect(try Profile.parse(try JSONEncoder().encode(p), home: "/Users/someone") == p)
        #expect(try Profile.parse(Data(#"{"name":"a","target":"vm_linux"}"#.utf8)) == Profile(name: "a", target: .vmLinux))
    }
    @Test func refusesWhatItDoesNotUnderstand() {
        refused("Unknown key \"egress_alowlist\"", ("egress_allowlist", "egress_alowlist"))
        refused("Unknown key", ("allow_domains", "domains"))
        refused("letters, digits", ("\"billing\"", "\"../x\""))
        refused("letters, digits", ("\"billing\"", "\"a\\n\""))
        refused("vm_macos or vm_linux", ("\"vm_macos\"", "\"host_current\""))
        refused("apps only", ("\"vm_macos\"", "\"vm_linux\""))
        refused("\"target\" is missing", ("\"target\":\"vm_macos\",", ""))
        refused("not an app", ("SomeTool.app", "SomeTool"))
        refused("full path", ("/Users/admin/.gitconfig", "/Users/admin/../x"))
    }
    @Test func aProxySecretNeedsDomains() {
        refused("needs allow_domains", (",\"allow_domains\":[\"api.stripe.com\"]", ""))
        refused("needs allow_domains", ("[\"api.stripe.com\"]", "[]"))
        refused("is not a domain", ("\"allow_domains\":[\"api.stripe.com\"]", "\"allow_domains\":[\"*.stripe.com\"]"))
        refused("is not a domain", ("\"allow_domains\":[\"api.stripe.com\"]", "\"allow_domains\":[\"127.0.0.1\"]"))
        refused("not in egress_allowlist", ("\"allow_domains\":[\"api.stripe.com\"]", "\"allow_domains\":[\"api.example.com\"]"))
        refused("cannot be the name", ("GH_TOKEN", "HTTPS_PROXY"))
        refused("cannot be the name", ("GH_TOKEN", "A=B"))
        refused("same name", ("GH_TOKEN", "STRIPE_API_KEY"))
    }
    @Test func refusesSensitivePathsAndTheFoldersAroundThem() throws {
        for p in [
            "~/.ssh", "~/.ssh/id_ed25519", "~/.SSH/config", "~/Library/Keychains", "~/Library/Safari/History.db", "~/Library/Application Support/Google/Chrome/Default", "~/.aws/credentials",
            "~/.gnupg", "~/.axon", "~/.axon/profiles/x/browser", "~", "~/", "~/Library", "/Users", "/", "/Users/someone/Documents/../.ssh", "~/./.ssh//", "/Library/Keychains",
        ] { refused("passwords or signed-in", ("~/.gitconfig", p)) }
        refused("full path", ("~/.gitconfig", "~root/x"))
        refused("full path", ("~/.gitconfig", "a/b"))
        #expect(try parse(("~/.gitconfig", "~/.sshfoo")).mountsRO[0].host == "~/.sshfoo")
        #expect(try parse(("\"~/.gitconfig\"", "\"~/.ssh/known_hosts\",\"allow_sensitive\":true")).mountsRO[0].allowSensitive == true)
        refused("passwords or signed-in", ("~/.gitconfig", "~/.ssh/x"), ("\"/Users/admin/.gitconfig\"", "\"/x\",\"allow_sensitive\":false"))
    }
    @Test func followsLinksBeforeItDecides() throws {
        let d = try Scratch(), home = d.url.path
        try d.write(".ssh/id"); try d.write("dotfiles/aws/credentials"); try d.write("docs/a.txt")
        let fm = FileManager.default
        try fm.createSymbolicLink(atPath: home + "/docs/keys", withDestinationPath: home + "/.ssh")
        try fm.createSymbolicLink(atPath: home + "/.aws", withDestinationPath: home + "/dotfiles/aws")
        try fm.createSymbolicLink(atPath: home + "/innocent", withDestinationPath: "docs/keys/id")
        // Through a link, to the target of a sensitive link, and with ".." behind a link.
        for p in ["~/docs/keys", "~/innocent", "~/dotfiles/aws/credentials", "~/dotfiles", "~/docs/keys/../.ssh/id"] { #expect(throws: AxonError.self, "\(p)") { try HostPath.check(p, home: home) } }
        #expect(try HostPath.check("~/docs", home: home) == home + "/docs")
        #expect(try HostPath.check("~/innocent", allowSensitive: true, home: home) == home + "/.ssh/id")
    }
    @Test func theAllowlistKnowsSubdomains() {
        var p = Profile(name: "a")
        #expect(p.allows("anything.example"))
        p.egressAllowlist = ["a.example", "*.b.example"]
        #expect(p.allows("a.example") && p.allows("x.b.example") && p.allows("x.y.b.example"))
        #expect(!p.allows("x.a.example") && !p.allows("b.example") && !p.allows("xb.example"))
    }

    @Test func storesProfilesWithoutValues() throws {
        let d = try Scratch(), secrets = MemorySecrets(), store = ProfileStore(root: d.url, secrets: secrets)
        try store.create("My-Bank", target: .vmLinux)
        #expect(throws: AxonError.self) { try store.create("mybank") }
        try store.setSecret("My-Bank", .init(env: "API_KEY", mode: .proxy, allowDomains: ["api.example.com"]), value: "invented-value")
        #expect(throws: AxonError.self) { try store.setSecret("My-Bank", .init(env: "B", mode: .proxy), value: "never-stored") }
        #expect(secrets.get("dev.axon.profile.My-Bank", "b") == nil)
        let p = try store.load("My-Bank")
        #expect(try store.value(p, p.secrets[0]) == "invented-value")
        #expect(d.read("My-Bank/profile.json")?.contains("api_key") == true && d.read("My-Bank/profile.json")?.contains("invented") == false)
        #expect(try FileManager.default.attributesOfItem(atPath: d.url.path + "/My-Bank")[.posixPermissions] as? Int == 0o700)
        #expect(store.find("my bank") == "My-Bank" && store.find("bank") == nil && store.find("../x") == nil)
        #expect { try store.load("nope") } throws: { "\($0)".contains("Available: My-Bank") }
        try store.deleteSecret("My-Bank", "API_KEY")
        #expect(secrets.get("dev.axon.profile.My-Bank", "api_key") == nil)
        secrets.set("dev.axon.profile.My-Bank", "left", "x")
        try store.delete("My-Bank")
        #expect(store.names().isEmpty && secrets.get("dev.axon.profile.My-Bank", "left") == nil)
    }
    /// The real Keychain, under a service that no profile can have.
    @Test func keepsValuesInTheKeychain() throws {
        let k = Keychain(), service = "dev.axon.test.\(UUID().uuidString)"
        defer { try? k.removeAll(service) }
        #expect(try k.get(service, "a") == nil)
        try k.set(service, "a", "invented 1"); try k.set(service, "b", "zwei ü"); try k.set(service, "a", "invented 2")
        #expect(try k.get(service, "a") == "invented 2")
        #expect(try k.get(service, "b") == "zwei ü")
        try k.remove(service, "a"); try k.remove(service, "a")
        #expect(try k.get(service, "a") == nil)
        try k.set(service, "c", "x")
        try k.removeAll(service)
        #expect(try k.get(service, "b") == nil && k.get(service, "c") == nil)
    }
}

struct ProfileFolderTests {
    /// Stands in for tart: it has one VM and writes down what it is told.
    func tart(_ d: Scratch, vm: String = "$(cat \"$D/vm\")") throws -> String {
        try d.write("tart", "#!/bin/sh\nD=\(d.url.path)\n[ \"$1\" = list ] && echo \"\(vm)\"\necho \"$1 $2\" >> \"$D/calls\"\n")
        chmod(d.url.path + "/tart", 0o755)
        return d.url.path + "/tart"
    }
    func saved(_ d: Scratch) throws -> URL {
        try d.write("p/browser/Default/Cookies", "saved")
        try FileManager.default.createSymbolicLink(atPath: d.url.path + "/p/browser/SingletonLock", withDestinationPath: "host-1")
        return d.url.appendingPathComponent("p/browser")
    }

    @Test func nothingDoneToTheCopyReachesTheSavedBrowser() async throws {
        let d = try Scratch(), f = try ProfileFolder(target: .vmLinux, root: d.url, tart: tart(d))
        try f.cloneBrowser(saved(d))
        let mode = try FileManager.default.attributesOfItem(atPath: f.url.path)[.posixPermissions] as? Int
        #expect(mode == 0o700)
        try "changed".write(to: f.browser.appendingPathComponent("Default/Cookies"), atomically: false, encoding: .utf8)
        #expect(!FileManager.default.fileExists(atPath: f.browser.path + "/SingletonLock"))
        #expect(d.read("p/browser/Default/Cookies") == "saved")
        try d.write("vm", f.vm)
        chmod(f.browser.path + "/Default", 0) // a guest could try this to keep its files
        await f.remove()
        #expect(!FileManager.default.fileExists(atPath: f.url.path))
        #expect(d.read("p/browser/Default/Cookies") == "saved")
        #expect(d.read("calls") == "list --source\nstop \(f.vm)\ndelete \(f.vm)\n")
    }
    @Test func theCopyIsGoneAfterAnErrorOrACancelledTask() async throws {
        let d = try Scratch(), t = try tart(d), browser = try saved(d)
        for cancel in [false, true] {
            // Nothing here calls remove(). The folder only loses its owner, as in a crash.
            let work = Task {
                let f = try ProfileFolder(target: .vmMacOS, root: d.url, tart: t)
                try f.cloneBrowser(browser)
                if cancel { try await Task.sleep(for: .seconds(60)) }
                throw AxonError("stop")
            }
            if cancel { try await Task.sleep(for: .milliseconds(200)); work.cancel() }
            _ = try? await work.value
            func left() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: d.url.path).filter { $0.hasPrefix("axon-profile-") } }
            for _ in 0..<200 where try !left().isEmpty { try await Task.sleep(for: .milliseconds(20)) }
            #expect(try left().isEmpty)
        }
    }
    @Test func aSweepRemovesOnlyWhatHasNoOwner() async throws {
        let d = try Scratch(), live = try ProfileFolder(target: .vmLinux, root: d.url, tart: tart(d))
        let dead = "axon-profile-\(UUID().uuidString.lowercased())"
        try d.write(dead + "/lock"); try d.write(dead + "/browser/Cookies"); try d.write("axon-profile-mine/file")
        let names = [live.vm, "axon-profile-mac-0123abcd", "axon-profile-notes", "axon-session"], calls = Calls()
        await ProfileFolder.sweep(
            Tart(state: d.url) { a, _ in
                await calls.add(a)
                return RunResult(
                    code: 0, stdout: a[0] == "list" ? "[" + names.map { "{\"Name\":\"\($0)\",\"Running\":false,\"State\":\"stopped\",\"Source\":\"local\"}" }.joined(separator: ",") + "]" : "",
                    stderr: "")
            }, root: d.url)
        #expect(await calls.all.filter { $0[0] == "delete" } == [["delete", "axon-profile-mac-0123abcd"]])
        #expect(d.read(dead + "/lock") == nil && d.read("axon-profile-mine/file") != nil && FileManager.default.fileExists(atPath: live.url.path))
        await live.remove()
    }
    actor Calls { var all: [[String]] = []; func add(_ a: [String]) { all.append(a) } }
    @Test func setupAndTasksDoNotShareTheSavedBrowser() async throws {
        let d = try Scratch(), browser = try saved(d), f = try ProfileFolder(target: .vmLinux, root: d.url, tart: tart(d))
        let setup = try BrowserLock(browser, alone: true)
        #expect { try f.cloneBrowser(browser) } throws: { "\($0)".contains("being set up") }
        withExtendedLifetime(setup) {}
        await f.remove()
    }
}

struct RemoteShellTests {
    let shell = RemoteShell(program: "/bin/bash", args: ["-c"], shell: "/bin/bash")

    @Test func givesVariablesToTheCommandAndNowhereElse() async throws {
        let r = try await shell.run("echo \"$A|$B\"; echo no >&2; ps -ww -o args= -p $PPID; exit 3", environment: [("A", "in vented'\"$x"), ("B", "two\nlines")], timeout: 10)
        #expect(r.structured?["exit_code"] as? Int == 3 && r.isError)
        #expect((r.structured?["stdout"] as? String)?.hasPrefix("in vented'\"$x|two\nlines\n") == true)
        #expect(r.structured?["stderr"] as? String == "no\n")
        #expect(r.text.components(separatedBy: "in vented").count == 2 && !r.text.contains(Data("two\nlines".utf8).base64EncodedString()))
    }
    @Test func doesNotWaitForABackgroundChild() async throws {
        let start = Date(), r = try await shell.run("sleep 30 & echo started", environment: [], timeout: 20)
        #expect(r.text == "started\nexit code 0" && Date().timeIntervalSince(start) < 5)
    }
    @Test func killsEverythingAtTheTimeLimitAndWhenCancelled() async throws {
        let d = try Scratch(), f = d.url.path
        let r = try await shell.run("(sleep 2; touch \(f)/late) & sleep 30", environment: [], timeout: 1)
        #expect(r.text.contains("Timed out after 1 s"))
        let work = Task { try await shell.run("(sleep 2; touch \(f)/late) & sleep 30", environment: [], timeout: 60) }
        try await Task.sleep(for: .milliseconds(500))
        work.cancel()
        await #expect(throws: CancellationError.self) { try await work.value }
        try await Task.sleep(for: .seconds(2.5))
        #expect(d.read("late") == nil)
    }
    @Test func cutsLongOutputButKeepsTheExitCode() async throws {
        let r = try await shell.run("head -c 200000 /dev/zero | tr '\\0' x; head -c 200000 /dev/zero | tr '\\0' y >&2; exit 7", environment: [], timeout: 10)
        #expect(r.structured?["exit_code"] as? Int == 7 && r.text.contains("(output truncated)") && r.text.count < 140_000)
    }
    @Test func hidesValuesInWhateverComesBack() async throws {
        let target = FakeTarget()
        let c = ProfileClient(target, shell: shell, names: ["K"]) { ([("K", "invented-1")], Mask.forms("invented-1")) }
        let r = try await c.call("run_shell", ["cmd": "echo $K; printf %s $K | base64 >&2"])
        #expect(r.text == "**********\nstderr:\n\(String(repeating: "*", count: 16))\nexit code 0")
        #expect(r.structured?["stdout"] as? String == "**********\n")
        #expect(target.calls.isEmpty) // the guest's own tool, which has no variables, was not used
        #expect(try await c.listTools().first { $0.name == "run_shell" }?.description.contains("K") == true)
    }
}

@MainActor
struct ProfileRoutingTests {
    let known = { (s: String) -> String? in s.lowercased() == "billing" ? "billing" : nil }

    @Test func hearsTheProfileInTheRequest() {
        for (text, name, task) in [
            ("using the billing profile, refund order 7", "billing", "refund order 7"),
            ("Using my work stuff profile open the mail", "work stuff", "open the mail"),
            ("please use the billing profile", "billing", ""),
            ("Refund order 7, using the Billing profile.", "Billing", "Refund order 7"),
            ("refund order 7 with the billing profile and tell me", "billing", "refund order 7 and tell me"),
        ] {
            let i = Intent.parse(text, profile: known)
            #expect(i.profile == name && i.task == task && i.mode == nil, "\(text) → \(i)")
        }
        for text in ["open my LinkedIn profile", "In the LinkedIn profile, change the title", "save the page with the new profile"] {
            #expect(Intent.parse(text, profile: known) == Intent(mode: nil, task: text))
        }
        #expect(Intent.parse("in the sandbox, open the billing page", profile: known).mode == .vmMacOS)
    }

    final class Rig {
        var opened: [(Mode, SandboxControl)] = [], attached: [String] = []; let vm = FakeSandbox(), box = FakeSandbox(), target = FakeTarget(), folder: Scratch; var engine: Engine!;
        init(_ d: Scratch) { folder = d }
    }
    func rig(_ d: Scratch, _ steps: [Step] = []) throws -> Rig {
        let store = ProfileStore(root: d.url, secrets: MemorySecrets()), r = Rig(d)
        try store.create("billing", target: .vmLinux); try store.create("work")
        r.engine = Engine(
            sandbox: r.vm, linux: r.vm, brain: Script(steps), profiles: store,
            open: { [unowned r] m, s in
                r.opened.append((m, s)); return r.target
            },
            attach: { [unowned r] p in
                r.attached.append(p.name); return r.box
            })
        return r
    }
    @Test func runsTheTaskInTheProfilesOwnVM() async throws {
        let r = try rig(Scratch())
        try await r.engine.run("using the billing profile, go")
        #expect(r.engine.mode == .vmLinux && r.engine.profileName == "billing")
        #expect(r.opened.count == 1 && r.opened[0].0 == .vmLinux && r.opened[0].1 === r.box)
        try await r.engine.run("go on")
        #expect(r.opened.count == 1 && r.box.log.isEmpty)
        // The plain sandbox of the same kind is another VM.
        try await r.engine.run("in the linux vm, go")
        #expect(r.box.log == ["suspend"] && r.target.closed && r.engine.profileName == nil && r.opened.last?.1 === r.vm)
    }
    @Test func anUnknownProfileStopsTheTask() async throws {
        let r = try rig(Scratch())
        await #expect { try await r.engine.run("using the bilking profile, pay the invoice") } throws: { "\($0)".contains("no profile named bilking") && "\($0)".contains("Available: billing, work") }
        #expect(r.opened.isEmpty && r.attached.isEmpty && r.engine.mode == .hostCurrent)
    }
    @Test func theProfilesVMGoesWhenIdleAndAtTheEnd() async throws {
        let r = try rig(Scratch())
        r.engine.idleSuspend = 0.1
        try await r.engine.run("using the work profile, go")
        for _ in 0..<200 where r.box.log.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(r.box.log == ["suspend"] && r.vm.log.isEmpty && r.engine.profileName == "work")
        await r.engine.close()
        #expect(r.box.log.count == 2)
    }
}

@Test func aProfileVMIsReachedWithoutANetwork() {
    var e = VMExtras()
    e.shares = ["browser:/b", "mount0:/m:ro"]; e.viaSocket = true; e.offline = true
    #expect(
        Tart.runArgs("s", headless: false, suspendable: false, extras: e) == [
            "run", "s", "--no-clipboard", "--no-audio", "--dir=browser:/b", "--dir=mount0:/m:ro", "--vsock-socket", "7392", "--net-fd", "0",
        ])
}

@Test func theCutOffCableGivesAnAddressAndNothingElse() throws {
    let me: [UInt8] = [2, 0, 0, 0, 0, 9], id: [UInt8] = [1, 2, 3, 4]
    func dhcp(_ kind: UInt8) -> [UInt8] {
        let q = [1, 1, 6, 0] + id + [UInt8](repeating: 0, count: 20) + me + [UInt8](repeating: 0, count: 202) + [99, 130, 83, 99, 53, 1, kind, 255]
        return [UInt8](repeating: 255, count: 6) + me + [8, 0, 0x45, 0, 0, 0, 0, 0, 0, 0, 64, 17, 0, 0] + [UInt8](repeating: 0, count: 8) + [0, 68, 0, 67, 0, 0, 0, 0] + q
    }
    for (kind, reply) in [(UInt8(1), UInt8(2)), (3, 5)] {
        let a = try #require(Cable.answer(dhcp(kind)))
        #expect(Array(a[0..<6]) == me && Array(a[46..<50]) == id && Array(a[58..<62]) == Cable.guest && Array(a[70..<76]) == me && a[284] == reply)
        let sum = stride(from: 14, to: 34, by: 2).reduce(0) { $0 + Int(a[$1]) << 8 + Int(a[$1 + 1]) }
        #expect(sum & 0xFFFF + sum >> 16 == 0xFFFF)
    }
    func arp(_ ip: [UInt8]) -> [UInt8] { [UInt8](repeating: 255, count: 6) + me + [8, 6, 0, 1, 8, 0, 6, 4, 0, 1] + me + [192, 0, 2, 2] + [0, 0, 0, 0, 0, 0] + ip }
    #expect(Cable.answer(arp(Cable.router)).map { Array($0[0..<12]) } == me + Cable.mac)
    #expect(Cable.answer(arp([192, 168, 64, 1])) == nil && Cable.answer(dhcp(8)) == nil && Cable.answer([1, 2, 3]) == nil)
}

/// Stopping a real VM takes a moment, and the end of the cleanup must be noticed then too.
@Test func removalReturnsAfterASlowCleanup() async throws {
    let d = try Scratch()
    try d.write("tart", "#!/bin/sh\nsleep 0.3\n")
    chmod(d.url.appendingPathComponent("tart").path, 0o755)
    let done = Counter()
    for _ in 0..<40 {
        Task.detached {
            guard let f = try? ProfileFolder(target: .vmLinux, root: d.url, tart: d.url.appendingPathComponent("tart").path) else { return }
            try? await Task.sleep(for: .milliseconds(50))
            await f.remove()
            if !FileManager.default.fileExists(atPath: f.url.path) { done.add() }
        }
    }
    for _ in 0..<200 where done.value < 40 { try await Task.sleep(for: .milliseconds(100)) }
    #expect(done.value == 40)
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    var value: Int { lock.withLock { n } }
    func add() { lock.withLock { n += 1 } }
}
