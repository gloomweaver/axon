import Foundation

/// Gives a debugging port on this Mac's loopback address, and starts the browser behind it when needed.
public protocol BrowserHost: AnyObject, Sendable {
    func open() async throws -> Int
    func close()
}

/// Chrome inside a VM. Its debugging port listens on the guest's own loopback address only, and an SSH tunnel brings it here.
public final class GuestBrowser: BrowserHost, @unchecked Sendable {
    static let port = 9222
    private let tart: Tart, vm: String, linux: Bool, ssh: () async throws -> [String]
    private let lock = NSLock()
    private var tunnel: Helper?, local = 0

    init(tart: Tart, vm: String, linux: Bool, ssh: @escaping () async throws -> [String]) { self.tart = tart; self.vm = vm; self.linux = linux; self.ssh = ssh }

    /// Starts Chrome with its debugging port and waits until it answers. Does nothing when it already does.
    /// Chrome ignores the port for its usual data folder, so `folder` must be another one. `$HOME` works in it.
    /// Without `ownKeychain` the browser never asks for the guest's keychain, which would stop it at a password prompt.
    static func launch(linux: Bool, folder: String = "$HOME/.axon/browser", ownKeychain: Bool = false) -> String {
        var flags = [
            "--remote-debugging-port=\(port)", "--remote-debugging-address=127.0.0.1", "--user-data-dir=\"\(folder)\"", "--no-first-run", "--no-default-browser-check",
            "--disable-search-engine-choice-screen", "--hide-crash-restore-bubble",
        ]
        if linux { flags.append("--force-device-scale-factor=2") } // like the other apps there
        if !ownKeychain { flags.append(linux ? "--password-store=basic" : "--use-mock-keychain") }
        let f = flags.joined(separator: " ")
        return """
            up() { curl -sf -m 2 http://127.0.0.1:\(port)/json/version >/dev/null; }
            up && exit 0
            mkdir -p "\(folder)"

            """
                + (linux
                    ? """
                    b=$(command -v google-chrome || command -v chromium || command -v chromium-browser) || { echo 'This Linux image has no Chrome. Build it again with: axon vm init --linux --force' >&2; exit 1; }
                    set -a; . ~/.config/environment.d/axon.conf; set +a
                    export XDG_RUNTIME_DIR=/run/user/$(id -u) DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$(id -u)/bus
                    nohup "$b" \(f) about:blank >/dev/null 2>&1 </dev/null &

                    """
                    : """
                    b=''; for a in 'Google Chrome' Chromium; do [ -d "/Applications/$a.app" ] && { b="$a"; break; }; done
                    [ -n "$b" ] || { echo 'This macOS image has no Chrome. Build it again with: axon vm init --force' >&2; exit 1; }
                    open -n -a "$b" --args \(f) about:blank

                    """)
                    + """
                    for i in $(seq 200); do up && exit 0; sleep 0.2; done
                    echo 'Chrome did not open its debugging port.' >&2; exit 1
                    """
    }

    public func open() async throws -> Int {
        let was = lock.withLock { local }
        if was != 0, await Self.answers(was) { return was }
        close()
        try await tart.guest(vm, "/bin/bash", input: Data(Self.launch(linux: linux).utf8), shell: linux ? "/bin/bash" : "/bin/zsh")
        let port = try Self.freePort()
        let t = try Helper("ssh", ["-o", "ExitOnForwardFailure=yes", "-N", "-L", "127.0.0.1:\(port):127.0.0.1:\(Self.port)"] + (try await ssh()))
        for _ in 0..<100 {
            if await Self.answers(port) {
                lock.withLock {
                    tunnel = t; local = port
                }; return port
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        t.stop()
        throw AxonError("The connection to the sandbox's browser could not be opened.")
    }
    public func close() {
        lock.withLock {
            tunnel?.stop(); tunnel = nil; local = 0
        }
    }

    private static func answers(_ port: Int) async -> Bool { (try? await Browser.http(port, "/json/version", timeout: 2)) != nil }
    private static func freePort() throws -> Int {
        let s = socket(AF_INET, SOCK_STREAM, 0)
        defer { Darwin.close(s) }
        var a = sockaddr_in(), n = socklen_t(MemoryLayout<sockaddr_in>.size)
        a.sin_family = sa_family_t(AF_INET); a.sin_addr.s_addr = inet_addr("127.0.0.1")
        let ok = withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s, $0, n) == 0 && getsockname(s, $0, &n) == 0 } }
        guard ok else { throw AxonError("No free port.") }
        return Int(UInt16(bigEndian: a.sin_port))
    }
}
