import Foundation
import Network

/// One connection, read in pieces.
final class Wire: @unchecked Sendable {
    private let c: NWConnection
    private(set) var pending = Data()
    init(_ c: NWConnection) { self.c = c }

    func start(seconds: Double = 10) async throws {
        let once = Once()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, Error>) in
                c.stateUpdateHandler = { s in
                    switch s {
                    case .ready: once.run { k.resume() }
                    case .failed(let e), .waiting(let e): once.run { k.resume(throwing: e) }
                    case .cancelled: once.run { k.resume(throwing: CancellationError()) }
                    default: break
                    }
                }
                c.start(queue: .global())
                DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { [c] in once.run { c.cancel(); k.resume(throwing: AxonError("No answer.")) } }
            }
        } onCancel: {
            c.cancel()
        }
    }
    /// The next bytes, or nil at the end.
    func read() async throws -> Data? {
        if !pending.isEmpty { defer { pending = Data() }; return pending }
        while true {
            let (d, end): (Data?, Bool) = try await withCheckedThrowingContinuation { k in
                c.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { d, _, end, e in
                    if let e, d == nil { k.resume(throwing: e) } else { k.resume(returning: (d, end)) }
                }
            }
            if let d, !d.isEmpty { return d }
            if end { return nil }
        }
    }
    /// Up to and including this marker, or nil when the other side closed before sending anything.
    func read(through marker: String, limit: Int) async throws -> Data? {
        var got = Data()
        while true {
            if let r = got.range(of: Data(marker.utf8)) { pending = Data(got[r.upperBound...]); return Data(got[..<r.upperBound]) }
            guard got.count < limit else { throw HTTPProblem(431, "The headers are too large.") }
            guard let d = try await read() else { if got.isEmpty { return nil }; throw AxonError("The connection ended early.") }
            got += d
        }
    }
    /// At most this many bytes.
    func read(max: Int) async throws -> Data {
        guard let d = try await read() else { throw AxonError("The connection ended early.") }
        pending = Data(d.dropFirst(max))
        return Data(d.prefix(max))
    }
    func write(_ d: Data) async throws {
        try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, Error>) in
            c.send(content: d, completion: .contentProcessed { if let e = $0 { k.resume(throwing: e) } else { k.resume() } })
        }
    }
    func end() { c.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .idempotent) }
    func close() { c.cancel() }

    /// Copies both ways until both sides are done.
    static func join(_ a: Wire, _ b: Wire, mask: Mask? = nil) async {
        await withTaskGroup(of: Void.self) { g in
            for (from, to, m) in [(a, b, nil), (b, a, mask)] {
                g.addTask {
                    var m = m
                    do {
                        while let d = try await from.read() { try await to.write(m?.next(d) ?? d) }
                        if let rest = m?.finish(), !rest.isEmpty { try await to.write(rest) }
                        to.end()
                    } catch { from.close(); to.close() }
                }
            }
        }
        a.close(); b.close()
    }
    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func run(_ f: () -> Void) {
            lock.lock()
            let first = !done
            done = true
            lock.unlock()
            if first { f() }
        }
    }
}

struct HTTPProblem: Error { let code: Int, text: String; init(_ c: Int, _ t: String) { code = c; text = t } }

/// The first part of an HTTP/1.1 message. Bytes are kept as Latin-1, so nothing is lost.
struct HTTPHead {
    var first: String, headers: [(name: String, value: String)] = []
    init(_ d: Data) throws {
        var lines = String(data: d.dropLast(4), encoding: .isoLatin1)!.components(separatedBy: "\r\n")
        first = lines.removeFirst()
        for l in lines {
            guard let i = l.firstIndex(of: ":"), case let n = String(l[..<i]), n.has(#"\A[!#$%&'*+.^_`|~0-9A-Za-z-]+\z"#), !l.has(#"[\r\n\x00]"#) else { throw HTTPProblem(400, "A header is damaged.") }
            headers.append((n, l[l.index(after: i)...].trimmingCharacters(in: .whitespaces)))
        }
    }
    subscript(_ n: String) -> String? { headers.first { $0.name.lowercased() == n }?.value }
    mutating func remove(_ names: String...) { headers.removeAll { names.contains($0.name.lowercased()) } }
    mutating func set(_ n: String, _ v: String) { remove(n.lowercased()); headers.append((n, v)) }
    var data: Data { Data((([first] + headers.map { "\($0.name): \($0.value)" }).joined(separator: "\r\n") + "\r\n\r\n").unicodeScalars.map { UInt8(truncatingIfNeeded: $0.value) }) }

    enum Body { case none, length(Int), chunked, untilClose }
    func body(request: Bool) throws -> Body {
        let lengths = headers.filter { $0.name.lowercased() == "content-length" }, coding = headers.filter { $0.name.lowercased() == "transfer-encoding" }
        // Two servers could read a message with both in different ways.
        if !coding.isEmpty {
            guard lengths.isEmpty, coding.count == 1, coding[0].value.lowercased() == "chunked" else { throw HTTPProblem(400, "The body has no clear length.") }
            return .chunked
        }
        if lengths.isEmpty { return request ? .none : .untilClose }
        guard lengths.count == 1, lengths[0].value.has(#"\A[0-9]{1,15}\z"#), let n = Int(lengths[0].value) else { throw HTTPProblem(400, "The body has no clear length.") }
        return n == 0 ? .none : .length(n)
    }
}

/// Hides values in a stream by stars of the same length, also where a value is split between two pieces.
struct Mask: Sendable {
    private let needles: [Data]
    private var held = Data()
    init(_ values: [String]) { needles = Set(values.filter { $0.utf8.count >= 4 }).map { Data($0.utf8) }.sorted { $0.count > $1.count } }
    /// Keeps back only an end that could be the start of a value, so a live stream does not stall.
    mutating func next(_ d: Data) -> Data {
        let all = hide(held + d)
        let keep = needles.map { n in (0..<n.count).reversed().first { all.suffix($0).elementsEqual(n.prefix($0)) && $0 <= all.count } ?? 0 }.max() ?? 0
        held = Data(all.suffix(keep))
        return Data(all.dropLast(keep))
    }
    mutating func finish() -> Data { defer { held = Data() }; return held }
    func hide(_ d: Data) -> Data {
        var d = Data(d)
        for n in needles {
            var from = d.startIndex
            while let r = d.range(of: n, in: from..<d.endIndex) { d.replaceSubrange(r, with: Data(repeating: 0x2A, count: n.count)); from = r.upperBound }
        }
        return d
    }
    func hide(_ s: String) -> String { needles.contains { s.utf8.count >= $0.count } ? String(decoding: hide(Data(s.utf8)), as: UTF8.self) : s }

    /// The ways a value usually appears in output and answers.
    static func forms(_ v: String) -> [String] { [v, Data(v.utf8).base64EncodedString(), ProxySecret.percent(v), ProxySecret.json(v)] }
}

struct ProxySecret: Sendable {
    let env: String, placeholder: String, value: String, domains: Set<String>
    init(env: String, value: String, domains: [String]) {
        self.env = env; self.value = value; self.domains = Set(domains)
        placeholder = "AXON_SECRET_\(env)_" + (0..<8).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    }
    static func percent(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"))! }
    static func json(_ s: String) -> String { String(decoding: (try? JSONEncoder().encode([s])) ?? Data(), as: UTF8.self).dropFirst(2).dropLast(2).description }
}

/// The sandbox's way out. It listens on a Unix socket that only this user can open, and SSH carries it into the guest.
///
/// Requests to a secret's own domains are decrypted here, the placeholder is replaced by the real value, and the
/// request goes on over TLS. Everything else passes through encrypted, if the profile allows the host at all.
final class SecretProxy: @unchecked Sendable {
    typealias Dial = @Sendable (_ host: String, _ port: UInt16, _ tls: Bool) async throws -> Wire
    static let maxBody = 32 << 20
    let secrets: [ProxySecret], authority: SessionCA?, socket: String
    private let allows: @Sendable (String) -> Bool, dial: Dial, warn: @Sendable (String) -> Void
    private var listeners: [NWListener] = []

    init(folder: URL, secrets: [ProxySecret], allows: @escaping @Sendable (String) -> Bool, dial: @escaping Dial = SecretProxy.dial, warn: @escaping @Sendable (String) -> Void) throws {
        self.secrets = secrets; self.allows = allows; self.dial = dial; self.warn = warn
        let domains = Set(secrets.flatMap(\.domains)).sorted()
        authority = domains.isEmpty ? nil : try SessionCA(domains: domains)
        socket = folder.appendingPathComponent("proxy.sock").path
    }

    func start() async throws {
        try await listen(socket, .tcp) { [weak self] w in await self?.accept(w) }
        for host in Set(secrets.flatMap(\.domains)) {
            guard let identity = sec_identity_create(try authority!.identity(for: host)) else { throw AxonError("Could not use the certificate for \(host).") }
            let tls = NWProtocolTLS.Options()
            sec_protocol_options_set_local_identity(tls.securityProtocolOptions, identity)
            sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
            try await listen(inner(host), NWParameters(tls: tls)) { [weak self] w in await self?.serve(w, host) }
        }
    }
    func stop() { for l in listeners { l.cancel() }; listeners = [] }
    deinit { stop() }

    private func inner(_ host: String) -> String {
        let i = Set(secrets.flatMap(\.domains)).sorted().firstIndex(of: host)!
        return (socket as NSString).deletingLastPathComponent + "/tls\(i).sock"
    }
    private func listen(_ path: String, _ p: NWParameters, _ handle: @escaping @Sendable (Wire) async -> Void) async throws {
        p.requiredLocalEndpoint = .unix(path: path)
        let l = try NWListener(using: p)
        l.newConnectionHandler = { c in
            Task {
                let w = Wire(c)
                do { try await w.start() } catch { return w.close() }
                await handle(w)
            }
        }
        listeners.append(l)
        try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, Error>) in
            l.stateUpdateHandler = { [weak l] s in
                switch s {
                case .ready: l?.stateUpdateHandler = nil; k.resume()
                case .failed(let e), .waiting(let e): l?.stateUpdateHandler = nil; k.resume(throwing: e)
                default: break
                }
            }
            l.start(queue: .global())
        }
    }

    /// Connects to the real server. Its certificate is checked as usual. Addresses on this Mac and its networks are refused,
    /// since a sandbox could otherwise use the proxy to reach what it cannot reach itself.
    static let dial: Dial = { host, port, tls in
        var last: Error = AxonError("\(host) has no public address.")
        for address in try await Addresses.publicOnes(of: host).prefix(4) {
            var options: NWProtocolTLS.Options?
            if tls {
                options = NWProtocolTLS.Options()
                sec_protocol_options_set_tls_server_name(options!.securityProtocolOptions, host)
                sec_protocol_options_add_tls_application_protocol(options!.securityProtocolOptions, "http/1.1")
            }
            let w = Wire(NWConnection(host: NWEndpoint.Host(address), port: NWEndpoint.Port(rawValue: port)!, using: NWParameters(tls: options)))
            do { try await w.start(); return w } catch { last = error; w.close() }
        }
        throw last
    }

    // MARK: Requests as they come out of the guest

    private func accept(_ w: Wire) async {
        do {
            guard let d = try await w.read(through: "\r\n\r\n", limit: 65_536) else { return w.close() }
            var head = try HTTPHead(d)
            let first = head.first.components(separatedBy: " ")
            guard first.count == 3 else { throw HTTPProblem(400, "This is not an HTTP request.") }
            if first[0] == "CONNECT" {
                let (host, port) = try Self.address(first[1], 443)
                try check(host)
                try refuse(String(decoding: head.data, as: UTF8.self), host)
                let to: Wire
                if port == 443, secrets.contains(where: { $0.domains.contains(host) }) {
                    to = Wire(NWConnection(to: .unix(path: inner(host)), using: .tcp))
                    try await to.start()
                } else {
                    to = try await dial(host, port, false)
                }
                try await w.write(Data("HTTP/1.1 200 Connection established\r\n\r\n".utf8))
                return await Wire.join(w, to)
            }
            guard first[1].lowercased().hasPrefix("http://") else { throw HTTPProblem(400, "This is a proxy. It needs a full address.") }
            let rest = String(first[1].dropFirst(7)), cut = rest.firstIndex { $0 == "/" || $0 == "?" } ?? rest.endIndex
            let (host, port) = try Self.address(String(rest[..<cut]), 80)
            try check(host)
            // Without TLS anyone on the way could read a secret, so none is ever filled in here.
            try refuse(String(decoding: head.data, as: UTF8.self), host, plain: true)
            let body = try await self.body(head, w)
            try refuse(String(decoding: body, as: UTF8.self), host, plain: true)
            head.first = "\(first[0]) \(rest[cut...].hasPrefix("/") ? "" : "/")\(rest[cut...]) HTTP/1.1"
            head.set("Host", port == 80 ? host : "\(host):\(port)")
            _ = try await forward(head, body, w, host, port, tls: false, mask: Mask([]), last: true)
        } catch { await fail(w, error) }
        w.close()
    }

    /// The decrypted side of a connection to one of a secret's domains.
    private func serve(_ w: Wire, _ host: String) async {
        do {
            while let d = try await w.read(through: "\r\n\r\n", limit: 65_536) {
                var head = try HTTPHead(d)
                // The certificate was for this host, so a request for another one is an attempt to get around the list.
                guard let h = head["host"], try Self.address(h, 443) == (host, 443), head.first.components(separatedBy: " ").count == 3 else { throw HTTPProblem(421, "The request is for another host.") }
                let last = head["connection"]?.lowercased() == "close"
                if head["expect"] != nil { try await w.write(Data("HTTP/1.1 100 Continue\r\n\r\n".utf8)) }
                var body = try await self.body(head, w)
                try refuse(String(decoding: head.data, as: UTF8.self) + "\n" + String(decoding: body, as: UTF8.self), host)
                let used = try fill(&head, &body, host)
                guard try await forward(head, body, w, host, 443, tls: true, mask: Mask(used), last: last) else { break }
            }
        } catch { await fail(w, error) }
        w.close()
    }

    private static func address(_ s: String, _ port: UInt16) throws -> (String, UInt16) {
        guard let m = s.lowercased().match(#"\A([a-z0-9._-]+)(?::([0-9]{1,5}))?\z"#), let h = m[1], let p = m[2].map({ UInt16($0) }) ?? port, p > 0 else { throw HTTPProblem(400, "The address is not valid.") }
        return (h.hasSuffix(".") ? String(h.dropLast()) : h, p)
    }
    private func check(_ host: String) throws {
        guard allows(host) else {
            warn("Blocked a connection to \(host.prefix(100)), which is not in the profile's egress_allowlist")
            throw HTTPProblem(403, "\(host) is not in this profile's egress_allowlist.")
        }
    }
    /// Stops a request that carries a placeholder to a place its secret is not for.
    private func refuse(_ text: String, _ host: String, plain: Bool = false) throws {
        // Basic credentials hide a placeholder in base64.
        let text = text + (text.match(#"(?i)authorization: *basic +([A-Za-z0-9+/=]+)"#)?[1].flatMap { Data(base64Encoded: $0) }.map { String(decoding: $0, as: UTF8.self) } ?? "")
        for s in secrets where text.contains(s.placeholder) && (plain || !s.domains.contains(host)) {
            warn("Security warning: blocked a request that tried to send \(s.env) to \(host)\(plain && s.domains.contains(host) ? " without encryption" : "")")
            throw HTTPProblem(403, plain && s.domains.contains(host) ? "\(s.env) is only sent over https." : "\(s.env) may not be sent to \(host).")
        }
    }
    /// Puts the real values in. Returns every form in which they were sent, to hide them in the answer.
    private func fill(_ head: inout HTTPHead, _ body: inout Data, _ host: String) throws -> [String] {
        var used: [String] = []
        for s in secrets where s.domains.contains(host) {
            var hit = false
            func put(_ text: String, _ value: String) -> String {
                if text.contains(s.placeholder) { hit = true }
                return text.replacingOccurrences(of: s.placeholder, with: value)
            }
            head.first = put(head.first, ProxySecret.percent(s.value))
            // Header text is Latin-1 here, so the value's UTF-8 bytes go in one by one.
            let raw = String(data: Data(s.value.utf8), encoding: .isoLatin1)!
            for i in head.headers.indices {
                let h = head.headers[i]
                if h.name.lowercased().hasSuffix("authorization"), let b = h.value.match(#"(?i)\A(basic +)([A-Za-z0-9+/=]+)\z"#), let d = Data(base64Encoded: b[2]!), let plain = String(data: d, encoding: .utf8), plain.contains(s.placeholder) {
                    let filled = Data(put(plain, s.value).utf8).base64EncodedString()
                    used.append(filled)
                    head.headers[i].value = b[1]! + filled
                } else {
                    head.headers[i].value = put(h.value, raw)
                }
                if head.headers[i].value.has(#"[\r\n\x00]"#) { throw HTTPProblem(502, "\(s.env) has a line break in it, so it cannot go into a header.") }
            }
            if body.range(of: Data(s.placeholder.utf8)) != nil {
                hit = true
                let type = head["content-type"]?.lowercased() ?? "", value = type.contains("x-www-form-urlencoded") ? ProxySecret.percent(s.value) : type.contains("json") ? ProxySecret.json(s.value) : s.value
                while let r = body.range(of: Data(s.placeholder.utf8)) { body.replaceSubrange(r, with: Data(value.utf8)) }
            }
            if hit { used += Mask.forms(s.value) }
        }
        return used
    }

    private func body(_ head: HTTPHead, _ w: Wire) async throws -> Data {
        var out = Data()
        switch try head.body(request: true) {
        case .none, .untilClose: break
        case .length(let n):
            guard n <= Self.maxBody else { throw HTTPProblem(413, "The body is too large.") }
            while out.count < n { out += try await w.read(max: n - out.count) }
        case .chunked:
            while let d = try await Self.chunk(w) {
                out += d
                guard out.count <= Self.maxBody else { throw HTTPProblem(413, "The body is too large.") }
            }
        }
        return out
    }
    /// The next chunk of a body, or nil after the last.
    private static func chunk(_ w: Wire) async throws -> Data? {
        guard let l = try await w.read(through: "\r\n", limit: 4096), let n = Int(String(decoding: l, as: UTF8.self).components(separatedBy: ";")[0].trimmed, radix: 16), n >= 0, n <= maxBody else { throw HTTPProblem(400, "A chunk is damaged.") }
        if n == 0 { while let t = try await w.read(through: "\r\n", limit: 65_536), t.count > 2 {}; return nil }
        var d = Data()
        while d.count < n + 2 { d += try await w.read(max: n + 2 - d.count) }
        return Data(d.dropLast(2))
    }

    /// Sends one request and streams the answer back. Returns whether the client may send another.
    private func forward(_ request: HTTPHead, _ body: Data, _ w: Wire, _ host: String, _ port: UInt16, tls: Bool, mask: Mask, last: Bool) async throws -> Bool {
        var q = request, mask = mask
        let upgrade = q["upgrade"] != nil && q["connection"]?.lowercased().contains("upgrade") == true
        q.remove("proxy-authorization", "proxy-connection", "expect", "transfer-encoding", "content-length")
        if !upgrade { q.set("Connection", "close") }
        if !body.isEmpty || !["GET", "HEAD"].contains(q.first.components(separatedBy: " ")[0]) { q.set("Content-Length", "\(body.count)") }
        // A server that echoes a request must not give the value away, so the answer has to be readable and whole.
        if tls { q.set("Accept-Encoding", "identity"); q.remove("range") }

        let up: Wire
        do { up = try await dial(host, port, tls) } catch { throw HTTPProblem(502, "\(host) could not be reached.") }
        defer { up.close() }
        try await up.write(q.data + body)
        while true {
            guard let d = try await up.read(through: "\r\n\r\n", limit: 262_144) else { throw HTTPProblem(502, "\(host) closed the connection.") }
            var a = try HTTPHead(mask.hide(d))
            guard let code = a.first.match(#"\AHTTP/1\.[01] ([0-9]{3})"#)?[1].flatMap({ Int($0) }) else { throw HTTPProblem(502, "\(host) did not answer with HTTP.") }
            if code == 101 { try await w.write(a.data); await Wire.join(w, up, mask: mask); return false }
            if code < 200 { continue }
            if tls, let e = a["content-encoding"]?.lowercased(), e != "identity" { throw HTTPProblem(502, "\(host) sent a compressed answer, which cannot be checked for secrets.") }

            let none = q.first.hasPrefix("HEAD ") || code == 204 || code == 304
            var kind = try a.body(request: false)
            if none { kind = .none }
            let more: Bool
            if case .untilClose = kind { more = false } else { more = !last }
            a.remove("connection", "keep-alive")
            a.set("Connection", more ? "keep-alive" : "close")
            try await w.write(a.data)
            switch kind {
            case .none: break
            case .length(var n):
                while n > 0 { let d = try await up.read(max: n); n -= d.count; try await w.write(mask.next(d)) }
                try await w.write(mask.finish())
            case .chunked:
                func send(_ d: Data) async throws { if !d.isEmpty { try await w.write(Data("\(String(d.count, radix: 16))\r\n".utf8) + d + Data("\r\n".utf8)) } }
                while let d = try await Self.chunk(up) { try await send(mask.next(d)) }
                try await send(mask.finish())
                try await w.write(Data("0\r\n\r\n".utf8))
            case .untilClose:
                while let d = try await up.read() { try await w.write(mask.next(d)) }
                try await w.write(mask.finish())
                w.end()
            }
            return more
        }
    }
    private func fail(_ w: Wire, _ e: Error) async {
        guard let p = e as? HTTPProblem ?? (e is AxonError || e is NWError ? HTTPProblem(502, "The connection failed.") : nil) else { return }
        let text = Data("Axon: \(p.text)\n".utf8)
        try? await w.write(Data("HTTP/1.1 \(p.code) Blocked by Axon\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: \(text.count)\r\nConnection: close\r\n\r\n".utf8) + text)
        w.end()
        try? await Task.sleep(for: .milliseconds(100)) // closing at once could drop the answer
    }
}

enum Addresses {
    static func publicOnes(of host: String) async throws -> [String] {
        try await withCheckedThrowingContinuation { k in
            DispatchQueue.global().async {
                var hints = addrinfo(), list: UnsafeMutablePointer<addrinfo>?
                hints.ai_socktype = SOCK_STREAM
                guard getaddrinfo(host, nil, &hints, &list) == 0 else { return k.resume(throwing: AxonError("\(host) was not found.")) }
                defer { freeaddrinfo(list) }
                var out: [String] = [], p = list
                while let a = p {
                    var text = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    if getnameinfo(a.pointee.ai_addr, a.pointee.ai_addrlen, &text, socklen_t(text.count), nil, 0, NI_NUMERICHOST) == 0 { out.append(String(cString: text)) }
                    p = a.pointee.ai_next
                }
                k.resume(returning: out.filter(isPublic))
            }
        }
    }
    static func isPublic(_ s: String) -> Bool {
        if let a = IPv4Address(s) {
            let b = [UInt8](a.rawValue)
            switch (b[0], b[1]) {
            case (0, _), (10, _), (127, _), (169, 254), (172, 16...31), (192, 168), (100, 64...127), (224..., _): return false
            default: return true
            }
        }
        guard let a = IPv6Address(s) else { return false }
        if let v4 = a.asIPv4 { return isPublic("\(v4)") }
        let b = [UInt8](a.rawValue)
        // 64:ff9b::/96 is how a network without IPv4 writes IPv4 addresses.
        if b.starts(with: [0, 0x64, 0xFF, 0x9B]) { return isPublic(b.suffix(4).map(String.init).joined(separator: ".")) }
        return b[0] & 0xE0 == 0x20
    }
}
