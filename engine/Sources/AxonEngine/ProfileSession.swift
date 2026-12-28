import Foundation

/// A sandbox with one profile attached. Its VM is always new, and is deleted instead of suspended: a saved memory image would
/// keep the session's cookies and secrets on disk.
public final class ProfileSession: SandboxControl, @unchecked Sendable {
    public let profile: Profile
    private let store: ProfileStore, log: @Sendable (String) -> Void
    private var tart: Tart, folder: ProfileFolder?, proxy: SecretProxy?, tunnel: Process?, linux: LinuxSandbox?, ssh: [String] = [], endpoint: Endpoint?
    private let vm: VMConfig, linuxBase: String?
    /// Shows the windows of a Linux profile, as in LinuxSandbox.
    @MainActor var configure: (LinuxSandbox) -> Void = { _ in }
    static let proxyPort = 7393
    /// For tests: a stand-in for the internet, and what else to do in a new guest.
    var dial = SecretProxy.dial, onGuest: (String) async throws -> Void = { _ in }

    public init(
        _ profile: Profile, store: ProfileStore = ProfileStore(), tart: Tart = Tart(), vm: VMConfig = VMConfig(), linuxBase: String? = nil, log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.profile = profile; self.store = store; self.tart = tart; self.vm = vm; self.linuxBase = linuxBase; self.log = log
    }
    private var isLinux: Bool { profile.target == .vmLinux }
    private var shell: String { isLinux ? "/bin/bash" : "/bin/zsh" }
    var session: String? { folder?.vm }
    @MainActor public var inUse: Bool { linux?.inUse ?? false }

    public func connect() async throws -> ToolClient {
        if folder == nil { do { try await start() } catch { await end(); throw error } }
        let inner: ToolClient
        if let linux {
            try await linux.attach()
            inner = CuaDesktop.linux(cua: try await MCPClient.stdio("ssh", ssh + ["/usr/local/bin/axon-cua"]), shell: LinuxShell(tart: try Programs.path("tart"), vm: linux.session))
        } else {
            guard let endpoint else { throw AxonError("The sandbox did not start.") }
            inner = try await MCPClient.http(endpoint.url, token: endpoint.token)
        }
        return ProfileClient(inner, shell: RemoteShell(args: ssh, shell: shell), names: profile.secrets.map(\.env), environment: { [self] in try environment() })
    }
    public func reset() async throws { await end() }
    public func suspend() async throws { await end() }
    public func peekURL() -> String? { folder.flatMap { tart.vncURL($0.vm) } }
    public func sharedFiles() async throws -> String {
        guard let folder else { return "The sandbox is not running." }
        return try await tart.guest(folder.vm, "ls -lA \(shellQuote(shares + "/workspace"))", shell: shell)
    }
    /// Deletes the VM and everything that was copied for it.
    public func end() async {
        let f = folder
        folder = nil; endpoint = nil; ssh = []
        if let linux { await linux.detach() }
        linux = nil
        tunnel?.terminate(); tunnel = nil
        proxy?.stop(); proxy = nil
        await f?.remove()
    }

    private var shares: String { isLinux ? "/mnt/shared" : "/Volumes/My Shared Files" }
    private var proxySecrets: [Profile.Secret] { profile.secrets.filter { $0.mode == .proxy } }
    /// With a list of allowed hosts the guest gets no network at all, only the proxy. A program that ignores the proxy settings reaches nothing.
    private var offline: Bool { !profile.egressAllowlist.isEmpty }

    /// Starts the VM. For setup, the saved browser itself is shared, the network is open and the VM has a window.
    func start(setup: Bool = false, headless: Bool = true) async throws {
        try profile.validate()
        await ProfileFolder.sweep(tart)
        let folder = try ProfileFolder(target: profile.target)
        self.folder = folder
        tart = tart.keeping(in: folder.url)
        var extras = VMExtras(), links: [(from: String, to: String)] = []
        extras.viaSocket = true

        let saved = store.browser(profile.name)
        if setup {
            extras.shares.append("browser:\(saved.path)")
        } else {
            extras.offline = offline
            if profile.browser.enabled {
                guard FileManager.default.fileExists(atPath: saved.path) else { throw AxonError("The browser of \(profile.name) is not set up yet. Run: axon profile setup \(profile.name)") }
                try folder.cloneBrowser(saved)
                extras.shares.append("browser:\(folder.browser.path)")
            }
            for (i, m) in profile.mountsRO.enumerated() {
                let host = try HostPath.check(m.host, allowSensitive: m.allowSensitive == true)
                var isFolder: ObjCBool = false
                guard FileManager.default.fileExists(atPath: host, isDirectory: &isFolder) else { throw AxonError("\(m.host) does not exist.") }
                var share = host, inside = ""
                if !isFolder.boolValue {
                    // Only folders can be shared. Sharing the one around a file would share its neighbours too, so the file gets one of its own.
                    let own = folder.url.appendingPathComponent("file\(i)")
                    try FileManager.default.createDirectory(at: own, withIntermediateDirectories: false)
                    inside = "/" + (host as NSString).lastPathComponent
                    try ProfileFolder.copy(URL(fileURLWithPath: host), to: URL(fileURLWithPath: own.path + inside))
                    share = own.path
                }
                extras.shares.append("mount\(i):\(share):ro")
                links.append(("\(shares)/mount\(i)\(inside)", m.guest))
            }
            for (i, a) in profile.apps.enumerated() {
                let host = try HostPath.check(a)
                guard FileManager.default.fileExists(atPath: host) else { throw AxonError("\(a) does not exist.") }
                extras.shares.append("app\(i):\(host):ro")
                links.append(("\(shares)/app\(i)", "/Applications/\((host as NSString).lastPathComponent)"))
            }
            if offline || !proxySecrets.isEmpty {
                let secrets = try proxySecrets.map { ProxySecret(env: $0.env, value: try store.value(profile, $0), domains: $0.allowDomains ?? []) }
                proxy = try SecretProxy(folder: folder.url, secrets: secrets, allows: { [profile] in profile.allows($0) }, dial: dial, warn: log)
                try await proxy!.start()
            }
        }

        var token = ""
        if isLinux {
            let box = LinuxSandbox(tart: tart, base: linuxBase, session: folder.vm, workspace: vm.workspace)
            box.extras = extras
            await configure(box)
            try await box.boot()
            linux = box; ssh = box.ssh
        } else {
            guard try await tart.info(vm.base) != nil else { throw AxonError("There is no \(vm.base) image yet. Build it with: axon vm init") }
            try await tart.ok(["clone", vm.base, folder.vm])
            try await tart.boot(folder.vm, headless: headless, share: vm.workspace, suspendable: false, extras: extras)
            try await tart.waitForGuest(folder.vm)
            token = (0..<32).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
            try await tart.guest(folder.vm, "umask 077; mkdir -p ~/.axon && cat > ~/.axon/token", input: Data(token.utf8))
            ssh = try await tart.ssh(folder.vm, viaSocket: true)
        }
        try await onGuest(folder.vm)
        try await prepare(folder.vm, links, browser: setup || profile.browser.enabled)
        try await openTunnel(token)
    }

    private func prepare(_ vm: String, _ links: [(from: String, to: String)], browser: Bool) async throws {
        var s = """
            set -euo pipefail
            link() {
              if [ -d "$2" ] && [ ! -L "$2" ]; then echo "$2 is already a folder in the sandbox" >&2; exit 1; fi
              mkdir -p "$(dirname "$2")" 2>/dev/null || sudo mkdir -p "$(dirname "$2")"
              ln -sfn "$1" "$2" 2>/dev/null || sudo ln -sfn "$1" "$2"
            }

            """
        for l in links { s += "link \(shellQuote(l.from)) \(shellQuote(l.to))\n" }
        if let ca = proxy?.authority { s += Self.trust(ca.pem, linux: isLinux) }
        if proxy != nil, offline { s += Self.useProxy(linux: isLinux) }
        if browser { s += Self.browser(linux: isLinux, shares: shares, key: isLinux ? "" : try browserKey()) }
        try await tart.guest(vm, "/bin/bash", input: Data(s.utf8), shell: shell)
    }

    /// On a Mac, Chrome encrypts its cookies with a key from the login keychain, which is new in every VM. So the profile keeps
    /// one key in this Mac's Keychain and gives it to each of its VMs.
    private func browserKey() throws -> String {
        let service = ProfileStore.service(profile.name), account = "Axon browser key"
        if let k = try store.secrets.get(service, account) { return k }
        let k = Data((0..<16).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()
        try store.secrets.set(service, account, k)
        return k
    }

    /// Carries the proxy into the guest and the guest's daemon out, both on loopback addresses.
    private func openTunnel(_ token: String) async throws {
        var forward: [String] = [], port: UInt16 = 0
        if let proxy { forward += ["-R", "127.0.0.1:\(Self.proxyPort):\(proxy.socket)"] }
        if !token.isEmpty { port = try Self.freePort(); forward += ["-L", "127.0.0.1:\(port):127.0.0.1:\(vm.port)"] }
        if forward.isEmpty { return }
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        p.arguments = ["-o", "ExitOnForwardFailure=yes"] + forward + ssh + ["echo ready; exec sleep 2147483647"]
        p.standardInput = FileHandle.nullDevice; p.standardOutput = out; p.standardError = FileHandle.nullDevice
        try p.run()
        tunnel = p
        guard try await Task.detached(operation: { String(decoding: out.fileHandleForReading.availableData, as: UTF8.self) }).value.hasPrefix("ready") else {
            throw AxonError("The connection to the sandbox could not be opened.")
        }
        if token.isEmpty { return }
        let url = URL(string: "http://127.0.0.1:\(port)")!, end = Date(timeIntervalSinceNow: 90)
        while Date() < end {
            if ((try? await URLSession.shared.data(for: URLRequest(url: url.appendingPathComponent("health"), timeoutInterval: 1)))?.1 as? HTTPURLResponse)?.statusCode == 200 {
                endpoint = Endpoint(url: url.appendingPathComponent("mcp"), token: token); return
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        throw AxonError("axon-daemon in the guest did not answer.")
    }
    private static func freePort() throws -> UInt16 {
        let s = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(s) }
        var a = sockaddr_in(), n = socklen_t(MemoryLayout<sockaddr_in>.size)
        a.sin_family = sa_family_t(AF_INET); a.sin_addr.s_addr = inet_addr("127.0.0.1")
        let ok = withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s, $0, n) == 0 && getsockname(s, $0, &n) == 0 } }
        guard ok else { throw AxonError("No free port.") }
        return UInt16(bigEndian: a.sin_port)
    }

    /// What a command gets. Values for env mode are read from the Keychain now, not before.
    private func environment() throws -> (variables: [(name: String, value: String)], hide: [String]) {
        var v: [(name: String, value: String)] = [], hide: [String] = []
        if let proxy {
            let p = "http://127.0.0.1:\(Self.proxyPort)"
            for n in ["HTTP_PROXY", "HTTPS_PROXY", "http_proxy", "https_proxy"] { v.append((n, p)) }
            for n in ["NO_PROXY", "no_proxy"] { v.append((n, "localhost,127.0.0.1,::1")) }
            for s in proxy.secrets { v.append((s.env, s.placeholder)); hide += Mask.forms(s.value) }
            // Tools that do not ask the system which authorities to trust.
            if proxy.authority != nil {
                for n in ["SSL_CERT_FILE", "CURL_CA_BUNDLE", "REQUESTS_CA_BUNDLE", "GIT_SSL_CAINFO", "NODE_EXTRA_CA_CERTS"] {
                    v.append((n, isLinux ? "/etc/ssl/certs/ca-certificates.crt" : "/usr/local/share/axon/ca.pem"))
                }
            }
        }
        for s in profile.secrets where s.mode == .env {
            let value = try store.value(profile, s)
            v.append((s.env, value)); hide += Mask.forms(value)
        }
        return (v, hide)
    }
}

// MARK: What is done inside the guest

extension ProfileSession {
    fileprivate static func trust(_ pem: String, linux: Bool) -> String {
        let write = "cat > /tmp/axon-ca.pem <<'AXON_CA'\n\(pem)AXON_CA\n"
        return write
            + (linux
                ? """
                sudo install -m 644 /tmp/axon-ca.pem /usr/local/share/ca-certificates/axon-session.crt
                sudo update-ca-certificates >/dev/null 2>&1
                if command -v certutil >/dev/null; then
                  mkdir -p ~/.pki/nssdb
                  [ -f ~/.pki/nssdb/cert9.db ] || certutil -d sql:"$HOME/.pki/nssdb" -N --empty-password
                  certutil -d sql:"$HOME/.pki/nssdb" -A -t C,, -n axon-session -i /tmp/axon-ca.pem
                fi

                """
                : """
                sudo mkdir -p /usr/local/share/axon
                cat /etc/ssl/cert.pem /tmp/axon-ca.pem | sudo tee /usr/local/share/axon/ca.pem >/dev/null
                sudo security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain /tmp/axon-ca.pem

                """)
    }
    /// For apps with windows, which do not get a command's environment.
    fileprivate static func useProxy(linux: Bool) -> String {
        linux
            ? """
            printf 'http_proxy=http://127.0.0.1:\(proxyPort)\\nhttps_proxy=http://127.0.0.1:\(proxyPort)\\nno_proxy=localhost,127.0.0.1\\n' >> ~/.config/environment.d/axon.conf
            sudo mkdir -p /etc/opt/chrome/policies/managed
            echo '{"ProxySettings":{"ProxyMode":"fixed_servers","ProxyServer":"127.0.0.1:\(proxyPort)"}}' | sudo tee /etc/opt/chrome/policies/managed/axon.json >/dev/null

            """
            : """
            networksetup -listallnetworkservices | tail -n +2 | while read -r n; do
              sudo networksetup -setwebproxy "$n" 127.0.0.1 \(proxyPort)
              sudo networksetup -setsecurewebproxy "$n" 127.0.0.1 \(proxyPort)
            done

            """
    }
    fileprivate static func browser(linux: Bool, shares: String, key: String) -> String {
        linux
            ? """
            command -v google-chrome >/dev/null || { echo 'This Linux image has no Chrome. Build it again with: axon vm init --linux --force' >&2; exit 1; }
            link '\(shares)/browser' "$HOME/.config/google-chrome"

            """
            : """
            [ -d '/Applications/Google Chrome.app' ] || { echo 'This macOS image has no Chrome. Build it again with: axon vm init --force' >&2; exit 1; }
            link '\(shares)/browser' "$HOME/Library/Application Support/Google/Chrome"
            k="$HOME/Library/Keychains/login.keychain-db"
            security unlock-keychain -p admin "$k"
            security -i <<AXON_KEY >/dev/null
            add-generic-password -A -U -s "Chrome Safe Storage" -a Chrome -w \(key) "$k"
            AXON_KEY
            # Without this macOS asks for the keychain password when Chrome reads the key.
            security set-generic-password-partition-list -S "apple-tool:,apple:,teamid:EQHXZ8M8AV" -s "Chrome Safe Storage" -a Chrome -k admin "$k" >/dev/null

            """
    }

    static func launch(linux: Bool) -> String {
        linux
            ? """
            set -a; . ~/.config/environment.d/axon.conf; set +a
            export XDG_RUNTIME_DIR=/run/user/$(id -u) DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$(id -u)/bus
            nohup google-chrome --no-first-run --no-default-browser-check >/dev/null 2>&1 </dev/null &
            """
            : "open -a '/Applications/Google Chrome.app' --args --no-first-run --no-default-browser-check"
    }
    /// A browser that quits by itself has written everything down.
    static func quit(linux: Bool) -> String {
        let name = linux ? "chrome" : "Google Chrome"
        return "pkill -TERM \(linux ? "-o " : "")-x '\(name)'; for i in $(seq 100); do pgrep -x '\(name)' >/dev/null || { sync; exit 0; }; sleep 0.2; done; exit 1"
    }

    /// Opens a clean browser on the saved profile and waits until the person has signed in where they need to.
    @MainActor
    public func setUp(headless: Bool = false, ready: @escaping () async throws -> Void) async throws {
        guard profile.browser.enabled else { throw AxonError("The browser is off in this profile. Set browser.enabled to true in \(store.folder(profile.name).path)/profile.json.") }
        let saved = store.browser(profile.name)
        let use = try BrowserLock(saved, alone: true)
        defer { withExtendedLifetime(use) {} }
        try FileManager.default.createDirectory(at: saved, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        do {
            try await start(setup: true, headless: headless)
            let vm = folder!.vm
            try await tart.guest(vm, Self.launch(linux: isLinux), shell: shell)
            var view: Process?
            if isLinux, !headless {
                let c = linux!.windowsCommand
                view = Process()
                view!.executableURL = Config.linuxView
                view!.arguments = [try Programs.path(c.program)] + c.args
                try view!.run()
            }
            defer { view?.terminate() }
            try await ready()
            try await tart.guest(vm, Self.quit(linux: isLinux), shell: shell)
            try await tart.shutDown(vm, isLinux ? "sudo systemctl poweroff" : "sudo shutdown -h now")
        } catch { await end(); throw error }
        await end()
    }
}

/// Runs commands with the profile's variables, and hides secret values in everything that comes back.
final class ProfileClient: ToolClient {
    private let inner: ToolClient, shell: RemoteShell, names: [String], environment: () throws -> (variables: [(name: String, value: String)], hide: [String])
    init(_ inner: ToolClient, shell: RemoteShell, names: [String], environment: @escaping () throws -> (variables: [(name: String, value: String)], hide: [String])) {
        self.inner = inner; self.shell = shell; self.names = names; self.environment = environment
    }
    func listTools() async throws -> [Tool] {
        try await inner.listTools().map {
            guard $0.name == "run_shell", !names.isEmpty else { return $0 }
            return Tool(name: $0.name, description: $0.description + " These variables are set and hold credentials: \(names.joined(separator: ", ")). Use them by name.", schema: $0.schema)
        }
    }
    func call(_ name: String, _ args: JSON) async throws -> ToolOutput {
        let e = try environment(), mask = Mask(e.hide)
        var out: ToolOutput
        if name == "run_shell", let cmd = args["cmd"] as? String {
            out = try await shell.run(cmd, environment: e.variables, timeout: min(600, max(1, (args["timeout_s"] as? NSNumber)?.doubleValue ?? 60)))
        } else {
            do { out = try await inner.call(name, args) } catch let x as AxonError { throw AxonError(mask.hide(x.description)) }
        }
        out.text = mask.hide(out.text)
        out.structured = out.structured.map { Self.hide($0, mask) as! JSON }
        return out
    }
    private static func hide(_ v: Any, _ m: Mask) -> Any {
        switch v {
        case let s as String: return m.hide(s)
        case let a as [Any]: return a.map { hide($0, m) }
        case let d as JSON: return d.mapValues { hide($0, m) }
        default: return v
        }
    }
    func close() async { await inner.close() }
}
