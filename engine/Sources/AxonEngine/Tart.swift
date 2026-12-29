import Foundation

public struct VMInfo: Decodable {
    public let name: String, state: String, running: Bool, source: String
    enum CodingKeys: String, CodingKey {
        case name = "Name"
        case state = "State"
        case running = "Running"
        case source = "Source"
    }
}
public func shellQuote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

/// What a VM gets beyond the usual workspace folder.
public struct VMExtras: Sendable {
    /// Folders in Tart's form, NAME:PATH or NAME:PATH:ro.
    public var shares: [String] = []
    /// Reach the guest over a virtual socket instead of the network.
    public var viaSocket = false
    /// Connect the guest's network cable to nothing but Cable. Only the virtual socket is left, so nothing in the guest can go around it.
    public var offline = false
    public init() {}
}

public final class Tart: @unchecked Sendable {
    /// Runs `tart` with these arguments. Tests pass a fake.
    public typealias Runner = @Sendable ([String], Data?) async throws -> RunResult
    private let run: Runner
    let state: URL
    private let lock = NSLock()
    private var booted: [String: Process] = [:], cables: [String: FileHandle] = [:]

    public init(state: URL = Config.state, run: @escaping Runner = { try await Programs.run("tart", $0, input: $1) }) { self.run = run; self.state = state }

    /// The same Tart, with its logs and other files in this folder.
    func keeping(in folder: URL) -> Tart { Tart(state: folder, run: run) }

    public static func runArgs(_ name: String, headless: Bool, share: String? = nil, suspendable: Bool = true, vnc: Bool = true, extras: VMExtras = VMExtras()) -> [String] {
        // Clipboard and audio sharing are off: both would link the sandbox to the host.
        var a = ["run", name, "--no-clipboard", "--no-audio"]
        if suspendable { a.append("--suspendable") }
        // The VNC server listens on this Mac only and lets Peek show a headless VM.
        if headless { a += ["--no-graphics"] + (vnc ? ["--vnc-experimental"] : []) }
        if let share { a.append("--dir=workspace:\(share)") }
        a += extras.shares.map { "--dir=\($0)" }
        if extras.viaSocket { a += ["--vsock-socket", "\(relayPort)"] }
        if extras.offline { a += ["--net-fd", "0"] }
        return a
    }

    @discardableResult
    public func ok(_ args: [String], input: Data? = nil) async throws -> String {
        let r = try await run(args, input)
        guard r.code == 0 else { throw AxonError("tart \(args[0]) failed: \((r.stderr.isEmpty ? r.stdout : r.stderr).trimmed)") }
        return r.stdout
    }
    public func list() async throws -> [VMInfo] { try JSONDecoder().decode([VMInfo].self, from: Data(try await ok(["list", "--format", "json"]).utf8)) }
    public func info(_ name: String) async throws -> VMInfo? { try await list().first { $0.name == name && $0.source == "local" } }
    public func stop(_ name: String) async throws { if try await info(name)?.running == true { try await ok(["stop", name, "--timeout", "15"]) } }
    public func remove(_ name: String) async throws {
        guard try await info(name) != nil else { return }
        try await stop(name)
        try await ok(["delete", name])
    }

    /// Runs a command in the guest through tart-guest-agent.
    @discardableResult
    public func guest(_ name: String, _ command: String, input: Data? = nil, shell: String = "/bin/zsh") async throws -> String {
        try await ok(["exec"] + (input == nil ? [] : ["-i"]) + [name, shell, "-lc", command], input: input)
    }
    /// The arguments for an SSH connection into a running guest. `tart exec` drops a connection after about 200 separate writes
    /// to it, which is seconds of moving a mouse, so anything that stays open goes this way. Both keys travel through Tart.
    public func ssh(_ name: String, shell: String = "/bin/zsh", viaSocket: Bool = false) async throws -> [String] {
        let key = Config.state.appendingPathComponent("guest-key"), hosts = state.appendingPathComponent("\(name).known-hosts")
        if !FileManager.default.fileExists(atPath: key.path) {
            try FileManager.default.createDirectory(at: Config.state, withIntermediateDirectories: true)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
            p.arguments = ["-q", "-t", "ed25519", "-N", "", "-C", "axon", "-f", key.path]
            try p.run(); p.waitUntilExit()
            guard p.terminationStatus == 0 else { throw AxonError("Could not make a key for the sandbox.") }
        }
        let mine = try String(contentsOf: key.appendingPathExtension("pub"), encoding: .utf8).trimmed
        let out = try await guest(
            name,
            """
            umask 077; mkdir -p ~/.ssh; grep -qxF \(shellQuote(mine)) ~/.ssh/authorized_keys 2>/dev/null || echo \(shellQuote(mine)) >> ~/.ssh/authorized_keys
            whoami; cut -d' ' -f1,2 /etc/ssh/ssh_host_ed25519_key.pub
            """, shell: shell
        ).split(separator: "\n").map(String.init)
        if viaSocket { try await startRelay(name, shell) }
        let ip = viaSocket ? name : try await ok(["ip", "--wait", "30", name]).trimmed
        guard out.count == 2, !ip.isEmpty else { throw AxonError("Could not set up the connection to \(name).") }
        try "\(name) \(out[1])\n".write(to: hosts, atomically: true, encoding: .utf8)
        var options = [
            "IdentitiesOnly=yes", "IdentityAgent=none", "BatchMode=yes", "StrictHostKeyChecking=yes", "HostKeyAlias=\(name)", "UserKnownHostsFile=\"\(hosts.path)\"",
            "GlobalKnownHostsFile=/dev/null", "ConnectTimeout=10", "ServerAliveInterval=15", "LogLevel=ERROR",
        ]
        if viaSocket { options.append("ProxyCommand=/usr/bin/nc -U \(shellQuote(Self.home.appendingPathComponent("vms/\(name)/vsock-\(Self.relayPort).sock").path))") }
        return ["-F", "/dev/null", "-T", "-i", key.path] + options.flatMap { ["-o", $0] } + ["\(out[0])@\(ip)"]
    }
    static let relayPort = 7392
    private static let home = URL(fileURLWithPath: env("TART_HOME", NSHomeDirectory() + "/.tart"))
    /// Leads the virtual socket to the guest's own SSH server.
    private func startRelay(_ name: String, _ shell: String) async throws {
        if name.contains("linux") {
            try await guest(name, "(nohup socat VSOCK-LISTEN:\(Self.relayPort),fork TCP:127.0.0.1:22 >/dev/null 2>&1 &)", shell: shell)
        } else {
            try await guest(
                name, "cat > /tmp/axon-relay && chmod 755 /tmp/axon-relay && (nohup /tmp/axon-relay \(Self.relayPort) 22 >/dev/null 2>&1 &)", input: Data(contentsOf: Config.relay), shell: shell)
        }
    }
    public func waitForGuest(_ name: String, seconds: Double = 180) async throws {
        let end = Date(timeIntervalSinceNow: seconds)
        var last = ""
        while Date() < end {
            let r = try await run(["exec", name, "/usr/bin/true"], nil)
            if r.code == 0 { return }
            last = r.stderr.trimmed
            if let p = lock.withLock({ booted[name] }), !p.isRunning { throw AxonError("tart run ended: \(log(name).trimmed)") }
            try await Task.sleep(for: .milliseconds(150))
        }
        throw AxonError("The guest agent in \(name) did not answer in \(Int(seconds)) s. \(last)")
    }

    /// Shuts the guest down from the inside, so nothing is lost from its disk.
    func shutDown(_ name: String, _ command: String) async throws {
        try await guest(name, "sync; (sleep 1; \(command)) >/dev/null 2>&1 &", shell: "/bin/bash")
        let end = Date(timeIntervalSinceNow: 120)
        while try await info(name)?.running == true {
            if Date() > end { throw AxonError("\(name) did not shut down.") }
            try await Task.sleep(for: .seconds(0.5))
        }
    }

    private func logURL(_ name: String) -> URL { state.appendingPathComponent("\(name).log") }
    private func log(_ name: String) -> String { (try? String(contentsOf: logURL(name), encoding: .utf8)) ?? "" }
    /// The address of the Peek view, which `tart run` prints once at boot.
    public func vncURL(_ name: String) -> String? { log(name).match(#"vnc://\S+?(?=\.{3}|\s|$)"#)?[0] }

    /// Starts the VM in its own process, so it outlives Axon.
    public func boot(_ name: String, headless: Bool, share: URL? = nil, suspendable: Bool = true, vnc: Bool = true, extras: VMExtras = VMExtras()) async throws {
        // Apple allows two macOS guests at a time. Fail early with a clear reason. Linux guests do not count.
        let running = try await list().filter { $0.running && $0.name != name && !$0.name.contains("linux") }
        if running.count >= 2, !name.contains("linux") { throw AxonError("Two VMs are already running (\(running.map(\.name).joined(separator: ", "))). macOS allows no more.") }
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if let share { try FileManager.default.createDirectory(at: share, withIntermediateDirectories: true) }
        FileManager.default.createFile(atPath: logURL(name).path, contents: Data(), attributes: [.posixPermissions: 0o600])
        let out = try FileHandle(forWritingTo: logURL(name)), p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/nohup")
        p.arguments = [try Programs.path("tart")] + Self.runArgs(name, headless: headless, share: share?.path, suspendable: suspendable, vnc: vnc, extras: extras)
        p.standardInput = extras.offline ? try unplugged(name) : FileHandle.nullDevice; p.standardOutput = out; p.standardError = out
        try p.run()
        lock.withLock { booted[name] = p }
    }
    private func unplugged(_ name: String) throws -> FileHandle {
        let c = try Cable.plug()
        lock.withLock { cables[name] = c.ours }
        return c.guest
    }
}

public struct Endpoint: Equatable { public let url: URL, token: String }

/// The disposable worker VM. There is only ever one.
public final class Sandbox: @unchecked Sendable {
    public enum State { case missing, stopped, suspended, running }
    public let tart: Tart, vm: VMConfig
    private var headless = true
    private let browsing = BrowserTools.State()
    public init(tart: Tart = Tart(), vm: VMConfig = VMConfig()) { self.tart = tart; self.vm = vm }

    private var tokenFile: URL { tart.state.appendingPathComponent("\(vm.session).token") }
    private var addressFile: URL { tart.state.appendingPathComponent("\(vm.session).address") }

    public func state() async throws -> State {
        guard let v = try await tart.info(vm.session) else { return .missing }
        return v.running ? .running : v.state == "suspended" ? .suspended : .stopped
    }

    /// Clones the golden image when needed, boots it, and returns where its daemon listens.
    public func start(headless: Bool = true) async throws -> Endpoint {
        let s = try await state()
        if s == .missing {
            guard try await tart.info(vm.base) != nil else { throw AxonError("There is no \(vm.base) image yet. Build it with: axon vm init") }
            try await tart.ok(["clone", vm.base, vm.session])
        }
        if s != .running {
            try await tart.boot(vm.session, headless: headless, share: vm.workspace)
            self.headless = headless
        }
        return try await endpoint(fresh: s == .missing || s == .stopped)
    }

    private func answer(_ path: String, _ base: String, token: String? = nil) async -> Bool {
        guard let u = URL(string: base + path) else { return false }
        var r = URLRequest(url: u, timeoutInterval: 1)
        if let token {
            r.httpMethod = "POST"; r.httpBody = Data(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#.utf8)
            r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        return ((try? await URLSession.shared.data(for: r))?.1 as? HTTPURLResponse)?.statusCode == 200
    }

    private var syncedDaemon = false

    private func endpoint(fresh: Bool) async throws -> Endpoint {
        func read(_ u: URL) -> String? { (try? String(contentsOf: u, encoding: .utf8))?.trimmed }
        func at(_ base: String, _ token: String) throws -> Endpoint {
            guard let u = URL(string: base + "/mcp") else { throw AxonError("Bad address \(base)") }
            return Endpoint(url: u, token: token)
        }
        func syncDaemonIfNeeded() async throws -> Bool {
            guard !syncedDaemon else { return false }
            let deployed: Bool
            if try await !VMInit.hasThisDaemon(tart, vm.session) {
                try await VMInit.deploy(tart, vm.session, port: vm.port)
                deployed = true
            } else {
                deployed = false
            }
            syncedDaemon = true
            return deployed
        }
        if !fresh, let base = read(addressFile), let token = read(tokenFile) {
            // A resumed VM keeps its address and token, so asking the guest agent again only costs time.
            let end = Date(timeIntervalSinceNow: 15)
            while Date() < end {
                if await answer("/health", base) {
                    if (try? await syncDaemonIfNeeded()) == true {
                        // A new daemon was deployed; wait for it to answer again.
                        let ready = Date(timeIntervalSinceNow: 30)
                        while Date() < ready {
                            if await answer("/health", base) { break }
                            try await Task.sleep(for: .milliseconds(150))
                        }
                    }
                    if await answer("/mcp", base, token: token) { return try at(base, token) }
                    break
                }
                try await Task.sleep(for: .milliseconds(100))
            }
        }
        try await tart.waitForGuest(vm.session)
        // The image keeps the daemon it was built with. After an update of Axon the guest needs the new one.
        _ = try await syncDaemonIfNeeded()
        var token = fresh ? "" : read(tokenFile) ?? ""
        if token.isEmpty {
            // A new secret for every session. It travels over stdin, never on a command line.
            token = (0..<32).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
            try? FileManager.default.removeItem(at: tokenFile)
            FileManager.default.createFile(atPath: tokenFile.path, contents: Data(token.utf8), attributes: [.posixPermissions: 0o600])
        }
        try await tart.guest(vm.session, "umask 077; mkdir -p ~/.axon && cat > ~/.axon/token", input: Data(token.utf8))
        let base = "http://\(try await tart.ok(["ip", vm.session, "--wait", "120"]).trimmed):\(vm.port)"
        let end = Date(timeIntervalSinceNow: 90)
        while Date() < end {
            if await answer("/health", base) { try Data(base.utf8).write(to: addressFile); return try at(base, token) }
            try await Task.sleep(for: .milliseconds(200))
        }
        throw AxonError("axon-daemon in the guest did not answer at \(base). If macOS asked whether Axon may find devices on your local network, allow it: the VM counts as one.")
    }

    public func connect() async throws -> ToolClient {
        let e = try await start()
        let browser = GuestBrowser(tart: tart, vm: vm.session, linux: false) { [tart, vm] in try await tart.ssh(vm.session) }
        return BrowserTools(try await MCPClient.http(e.url, token: e.token), host: browser, state: browsing)
    }
    public func reset() async throws { try await destroy(); _ = try await start(headless: headless) }
    public func destroy() async throws { browsing.active = false; try await tart.remove(vm.session) }
    /// Returns once the memory is saved. The command itself can return while the VM is still writing.
    public func suspend() async throws {
        guard try await state() == .running else { return }
        try await tart.ok(["suspend", vm.session])
        let end = Date(timeIntervalSinceNow: 60)
        while try await state() == .running {
            if Date() > end { throw AxonError("The VM did not suspend.") }
            try await Task.sleep(for: .milliseconds(200))
        }
    }

    /// The window is fixed when the VM starts, so this suspends and resumes. Open apps survive.
    public func display(visible: Bool) async throws -> Endpoint {
        if try await state() == .running {
            if headless == !visible { return try await endpoint(fresh: false) }
            try await suspend()
        }
        return try await start(headless: !visible)
    }
    public func peekURL() -> String? { tart.vncURL(vm.session) }
    public func sharedFiles() async throws -> String { try await tart.guest(vm.session, "ls -lA '/Volumes/My Shared Files/workspace'") }
}
