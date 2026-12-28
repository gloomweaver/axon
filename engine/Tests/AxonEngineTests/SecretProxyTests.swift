import Foundation
import Network
import Testing

@testable import AxonEngine

/// A server that answers with the request it got.
private final class Echo: @unchecked Sendable {
    private let listener: NWListener
    private let lock = NSLock()
    private var seen: [String] = []
    var requests: [String] { lock.withLock { seen } }
    /// Splits the answer into tiny chunks, so that no value arrives in one piece.
    var chunked = false
    init() throws { listener = try NWListener(using: .tcp, on: .any) }
    func start() async throws -> UInt16 { try await serve(listener) { [self] w in await handle(w) } }
    private func handle(_ w: Wire) async {
        do {
            guard let d = try await w.read(through: "\r\n\r\n", limit: 65_536) else { return }
            let head = try HTTPHead(d)
            var text = String(decoding: d, as: UTF8.self)
            if case .length(let n) = try head.body(request: true) { var b = Data(); while b.count < n { b += try await w.read(max: n - b.count) }; text += String(decoding: b, as: UTF8.self) }
            lock.withLock { seen.append(text) }
            if chunked {
                try await w.write(Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n".utf8))
                for c in text.utf8 { try await w.write(Data("1\r\n".utf8) + [c] + Data("\r\n".utf8)) }
                try await w.write(Data("0\r\n\r\n".utf8))
            } else {
                try await w.write(Data("HTTP/1.1 200 OK\r\nX-Echo: \(head["authorization"] ?? "")\r\nContent-Length: \(text.utf8.count)\r\n\r\n\(text)".utf8))
            }
            w.end()
        } catch { w.close() }
    }
}
private func serve(_ l: NWListener, _ handle: @escaping @Sendable (Wire) async -> Void) async throws -> UInt16 {
    l.newConnectionHandler = { c in Task { let w = Wire(c); do { try await w.start(); await handle(w) } catch { w.close() } } }
    return await withCheckedContinuation { k in
        l.stateUpdateHandler = { [weak l] in if case .ready = $0 { l?.stateUpdateHandler = nil; k.resume(returning: l!.port!.rawValue) } }
        l.start(queue: .global())
    }
}

/// The proxy with an echo server in place of the internet, and a TCP port in place of SSH, so that curl can be the guest.
private final class Rig: @unchecked Sendable {
    let folder = URL(fileURLWithPath: "/tmp/axon-t-\(UUID().uuidString.prefix(8))"), echo: Echo, proxy: SecretProxy, front: NWListener
    var port: UInt16 = 0
    private let lock = NSLock()
    private var said: [String] = [], reached: [String] = []
    var warnings: [String] { lock.withLock { said } }
    var dialed: [String] { lock.withLock { reached } }
    static let value = "invented/value+42\"x"
    var placeholder: String { proxy.secrets[0].placeholder }

    init(allow: [String] = []) async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        echo = try Echo()
        let port = try await echo.start()
        front = try NWListener(using: .tcp, on: .any)
        var p = Profile(name: "t"); p.egressAllowlist = allow
        weak var me: Rig?
        let secrets = [ProxySecret(env: "API_KEY", value: Self.value, domains: ["api.example.com"]), ProxySecret(env: "OTHER", value: "another-value", domains: ["other.example.com"])]
        proxy = try SecretProxy(folder: folder, secrets: secrets, allows: { [p] in p.allows($0) }) { host, to, tls in
            me?.lock.withLock { me?.reached.append("\(host):\(to)\(tls ? " tls" : "")") }
            let w = Wire(NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp))
            try await w.start(); return w
        } warn: { t in me?.lock.withLock { me?.said.append(t) } }
        me = self
        try await proxy.start()
        let path = proxy.socket
        self.port = try await serve(front) { w in let up = Wire(NWConnection(to: .unix(path: path), using: .tcp)); try? await up.start(); await Wire.join(w, up) }
        try proxy.authority!.pem.write(to: folder.appendingPathComponent("ca.pem"), atomically: true, encoding: .utf8)
    }
    deinit { front.cancel(); proxy.stop(); try? FileManager.default.removeItem(at: folder) }
    func curl(_ args: String...) async throws -> RunResult {
        try await Programs.run("curl", ["-sS", "-i", "-m", "10", "--proxy", "http://127.0.0.1:\(port)", "--cacert", folder.appendingPathComponent("ca.pem").path] + args)
    }
}

struct SecretProxyTests {
    @Test func fillsInTheValueOnItsOwnDomainAndHidesItInTheAnswer() async throws {
        let r = try await Rig()
        let a = try await r.curl("-H", "Authorization: Bearer \(r.placeholder)", "https://api.example.com/v1?key=\(r.placeholder)")
        #expect(a.code == 0, "\(a.stderr)")
        #expect(r.dialed == ["api.example.com:443 tls"])
        #expect(r.echo.requests[0].contains("Authorization: Bearer \(Rig.value)"))
        #expect(r.echo.requests[0].hasPrefix("GET /v1?key=invented%2Fvalue%2B42%22x HTTP/1.1"))
        #expect(a.stdout.contains("Bearer ****") && !a.stdout.contains("invented"))
        #expect(r.warnings.isEmpty)
    }
    @Test func fillsInBasicCredentialsAndBodies() async throws {
        let r = try await Rig()
        let basic = Data("\(Rig.value):".utf8).base64EncodedString()
        let a = try await r.curl("-u", "\(r.placeholder):", "-d", "a=1&key=\(r.placeholder)", "https://api.example.com/")
        #expect(r.echo.requests[0].contains("Basic \(basic)") && r.echo.requests[0].hasSuffix("a=1&key=invented%2Fvalue%2B42%22x"))
        #expect(!a.stdout.contains(basic) && !a.stdout.contains("invented"))
        _ = try await r.curl("-H", "Content-Type: application/json", "-H", "Transfer-Encoding: chunked", "-d", "{\"key\":\"\(r.placeholder)\"}", "https://api.example.com/")
        #expect(r.echo.requests[1].hasSuffix(#"{"key":"\#(ProxySecret.json(Rig.value))"}"#))
    }
    @Test func hidesAValueThatArrivesInPieces() async throws {
        let r = try await Rig()
        r.echo.chunked = true
        let a = try await r.curl("-H", "X-Key: \(r.placeholder)", "https://api.example.com/")
        #expect(a.stdout.contains("X-Key: \(String(repeating: "*", count: Rig.value.count))"))
        #expect(!a.stdout.contains("invented"))
    }
    @Test func severalRequestsShareAConnection() async throws {
        let r = try await Rig()
        let a = try await r.curl("https://api.example.com/1", "https://api.example.com/2")
        #expect(a.code == 0 && r.echo.requests.count == 2, "\(a.stderr)")
    }
    @Test func blocksAPlaceholderOnAnyOtherDomain() async throws {
        let r = try await Rig()
        // Another secret's domain, which is decrypted, and a plain request, which can be read as it is.
        for (u, args) in [("https://other.example.com/", ["-H", "X: \(r.placeholder)"]), ("http://elsewhere.example/", ["-d", r.placeholder]), ("http://elsewhere.example/", ["-u", "\(r.placeholder):"])] {
            let a = try await Programs.run("curl", ["-s", "-m", "10", "-w", "%{http_code}", "--proxy", "http://127.0.0.1:\(r.port)", "--cacert", r.folder.path + "/ca.pem"] + args + [u])
            #expect(a.stdout.hasSuffix("403"), "\(u) \(a.stdout)")
        }
        #expect(r.dialed.isEmpty && r.warnings.count == 3)
        #expect(r.warnings.allSatisfy { $0.contains("API_KEY") && !$0.contains("invented") })
    }
    @Test func neverSendsAValueWithoutEncryption() async throws {
        let r = try await Rig()
        let a = try await r.curl("-H", "X: \(r.placeholder)", "http://api.example.com/")
        #expect(a.stdout.contains(" 403 ") && a.stdout.contains("only sent over https"))
        #expect(r.dialed.isEmpty)
    }
    @Test func blocksARequestForAnotherHostInsideTheConnection() async throws {
        let r = try await Rig()
        let a = try await r.curl("-H", "Host: evil.example", "-H", "X: \(r.placeholder)", "https://api.example.com/")
        #expect(a.stdout.contains(" 421 ") && r.dialed.isEmpty)
    }
    @Test func theAllowlistCoversTunnelsAndPlainRequests() async throws {
        let r = try await Rig(allow: ["api.example.com", "*.cdn.example"])
        for u in ["https://evil.example/", "https://api.example.com.evil.example/", "http://cdn.example/", "https://93.184.215.14/"] {
            let a = try await r.curl(u)
            #expect((a.stdout + a.stderr).contains("403"), "\(u)")
        }
        #expect(r.dialed.isEmpty && r.warnings.count == 4)
        #expect(try await r.curl("http://a.cdn.example/x?y").stdout.contains("GET /x?y HTTP/1.1"))
        #expect(try await r.curl("https://api.example.com/").code == 0)
        #expect(r.dialed == ["a.cdn.example:80", "api.example.com:443 tls"])
    }
    @Test func theCertificateAuthorityWorksForItsDomainsOnly() throws {
        let ca = try SessionCA(domains: ["api.example.com"])
        #expect(throws: AxonError.self) { try ca.identity(for: "example.org") }
        #expect(!ca.pem.contains("PRIVATE"))
    }
    @Test func refusesAddressesOnThisMacAndItsNetworks() {
        for a in ["127.0.0.1", "10.1.2.3", "192.168.64.1", "172.20.0.1", "169.254.169.254", "100.64.0.1", "0.0.0.0", "::1", "fe80::1%en0", "fd00::1", "::ffff:127.0.0.1", "64:ff9b::7f00:1", "x"] { #expect(!Addresses.isPublic(a), "\(a)") }
        for a in ["1.1.1.1", "172.32.0.1", "2606:4700::1111"] { #expect(Addresses.isPublic(a), "\(a)") }
    }
    @Test func aMaskDoesNotHoldUpAStream() {
        var m = Mask(["secret-value"])
        #expect(m.next(Data("event 1\n".utf8)) == Data("event 1\n".utf8))
        #expect(m.next(Data("a secret".utf8)) == Data("a ".utf8))
        #expect(m.next(Data("-value b".utf8)) == Data("************ b".utf8))
        #expect(m.finish().isEmpty)
    }
}
