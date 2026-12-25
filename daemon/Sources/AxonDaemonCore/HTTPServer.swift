import Darwin
import Foundation

public enum ListenAddress {
    case tcp(host: String, port: UInt16)
    case unix(path: String)
}

/// Streamable HTTP for MCP on /mcp. A POST is answered as an SSE event when the client accepts that, else as JSON.
/// It can also serve plain JSON routes on a Unix socket.
public final class HTTPServer {
    public typealias Routes = (_ method: String, _ path: String, _ body: Data, _ cancel: Cancellation) -> (Int, Data)
    private let server: MCPServer?
    private let routes: Routes?
    private let address: ListenAddress
    /// Read for every request, so a token can be rotated without a restart. nil only for Unix sockets.
    private let token: (() -> String?)?
    private var listener: Int32 = -1
    static let maxBody = 4 << 20

    public init(server: MCPServer, address: ListenAddress, token: (() -> String?)?) {
        self.server = server; self.address = address; self.token = token; routes = nil
    }
    /// Only this user can open the socket, so there is no token.
    public init(address: ListenAddress, routes: @escaping Routes) { server = nil; self.address = address; token = nil; self.routes = routes }

    /// Binds and starts accepting. Returns the TCP port in use.
    @discardableResult
    public func start() throws -> UInt16 {
        func fail(_ what: String) -> ToolError { ToolError("\(what): \(String(cString: strerror(errno)))") }
        var port: UInt16 = 0
        switch address {
        case .tcp(let host, let p):
            guard token != nil else { throw ToolError("A token is required for TCP.") }
            listener = socket(AF_INET, SOCK_STREAM, 0)
            guard listener >= 0 else { throw fail("socket") }
            var one: Int32 = 1
            setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &one, 4)
            var a = sockaddr_in()
            a.sin_family = sa_family_t(AF_INET)
            a.sin_port = p.bigEndian
            guard inet_pton(AF_INET, host, &a.sin_addr) == 1 else { throw ToolError("Bad host address \(host)") }
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let ok = withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, len) } }
            guard ok == 0 else { throw fail("bind \(host):\(p)") }
            withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = getsockname(listener, $0, &len) } }
            port = UInt16(bigEndian: a.sin_port)
        case .unix(let path):
            listener = socket(AF_UNIX, SOCK_STREAM, 0)
            guard listener >= 0 else { throw fail("socket") }
            var a = sockaddr_un()
            a.sun_family = sa_family_t(AF_UNIX)
            let bytes = Array(path.utf8) + [0]
            guard bytes.count <= MemoryLayout.size(ofValue: a.sun_path) else { throw ToolError("Socket path is too long.") }
            withUnsafeMutableBytes(of: &a.sun_path) { $0.copyBytes(from: bytes) }
            // Only ever remove a stale socket, never another kind of file.
            var st = stat()
            if lstat(path, &st) == 0 {
                guard st.st_mode & S_IFMT == S_IFSOCK else { throw ToolError("\(path) exists and is not a socket.") }
                unlink(path)
            }
            let old = umask(0o177)
            let ok = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
            umask(old)
            guard ok == 0 else { throw fail("bind \(path)") }
        }
        guard listen(listener, 16) == 0 else { throw fail("listen") }
        let fd = listener
        Thread.detachNewThread { [weak self] in
            while true {
                let c = accept(fd, nil, nil)
                if c < 0 { if errno == EINTR || errno == ECONNABORTED { continue }; if errno == EMFILE { usleep(100_000); continue }; return }
                Thread.detachNewThread {
                    self?.serve(c); close(c)
                }
            }
        }
        return port
    }

    public func stop() { if listener >= 0 { close(listener); listener = -1 } }

    private struct Request { var method = "", path = "", headers: [String: String] = [:], body = Data() }

    private func serve(_ fd: Int32) {
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, 4)
        var tv = timeval(tv_sec: 60, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var pending = Data()
        while let req = read(fd, &pending) {
            guard respond(fd, req) else { return }
            if req.headers["connection"]?.lowercased() == "close" { return }
        }
    }

    private func read(_ fd: Int32, _ pending: inout Data) -> Request? {
        var buf = [UInt8](repeating: 0, count: 65_536)
        func more() -> Bool {
            let n = recv(fd, &buf, buf.count, 0)
            if n > 0 { pending.append(contentsOf: buf[0..<n]) }
            return n > 0
        }
        let sep = Data("\r\n\r\n".utf8)
        var end = pending.range(of: sep)
        while end == nil {
            guard pending.count < 65_536 else { _ = send(fd, 431, "Headers too large"); return nil }
            guard more() else { return nil }
            end = pending.range(of: sep)
        }
        guard let end, let head = String(data: pending[pending.startIndex..<end.lowerBound], encoding: .utf8) else { return nil }
        var lines = head.components(separatedBy: "\r\n")
        let first = lines.removeFirst().split(separator: " ")
        guard first.count == 3 else { _ = send(fd, 400, "Bad request"); return nil }
        var r = Request()
        r.method = String(first[0])
        r.path = String(first[1].split(separator: "?", maxSplits: 1)[0])
        for l in lines {
            guard let c = l.firstIndex(of: ":") else { continue }
            r.headers[l[..<c].lowercased()] = l[l.index(after: c)...].trimmingCharacters(in: .whitespaces)
        }
        if r.headers["transfer-encoding"] != nil { _ = send(fd, 411, "Content-Length is required"); return nil }
        guard let n = Int(r.headers["content-length"] ?? "0"), n >= 0 else { _ = send(fd, 400, "Bad request"); return nil }
        // Refuse before reading a body from a caller without the token.
        if let refusal = refusal(r) { _ = send(fd, refusal.0, refusal.1); return nil }
        guard n <= Self.maxBody else { _ = send(fd, 413, "Body too large"); return nil }
        var body = Data(pending[end.upperBound...])
        pending = Data()
        while body.count < n {
            guard more() else { return nil }
            body.append(pending)
            pending = Data()
        }
        r.body = Data(body.prefix(n))
        pending = Data(body.dropFirst(n))
        return r
    }

    private func refusal(_ r: Request) -> (Int, String)? {
        // No browser page has a reason to call this server.
        if r.headers["origin"] != nil { return (403, "Origin not allowed") }
        if r.path == "/health" { return nil }
        guard let token else { return nil }
        guard let want = token(), !want.isEmpty, Self.equal(r.headers["authorization"] ?? "", "Bearer " + want) else { return (401, "Unauthorized") }
        return nil
    }

    static func equal(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count else { return false }
        return zip(x, y).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    /// A client that hangs up has abandoned the call.
    private func whileConnected<T>(_ fd: Int32, _ body: (Cancellation) -> T) -> T {
        let cancel = Cancellation(), finished = Cancellation()
        Thread.detachNewThread {
            var b: UInt8 = 0
            while !finished.isCancelled {
                if recv(fd, &b, 1, MSG_PEEK | MSG_DONTWAIT) == 0 { cancel.cancel(); return }
                usleep(100_000)
            }
        }
        defer { finished.cancel() }
        return body(cancel)
    }

    private func respond(_ fd: Int32, _ r: Request) -> Bool {
        if let routes {
            let (code, body) = whileConnected(fd) { routes(r.method, r.path, r.body, $0) }
            return send(fd, code, body, type: "application/json", extra: [:])
        }
        guard let server else { return false }
        if r.path == "/health" {
            return send(fd, 200, "{\"ok\":true,\"version\":\"\(MCPServer.version)\",\"accessibility\":\(Accessibility.trusted)}", type: "application/json")
        }
        guard r.path == "/mcp" else { return send(fd, 404, "Not found") }
        guard r.method == "POST" else { return send(fd, 405, "Method not allowed", extra: ["Allow": "POST"]) }

        let session = r.headers["mcp-session-id"] ?? UUID().uuidString
        guard let reply = whileConnected(fd, { server.handle(r.body, scope: session, cancel: $0) }) else { return send(fd, 202, "") }
        let extra = ["Mcp-Session-Id": session, "Cache-Control": "no-store"]
        if r.headers["accept"]?.contains("text/event-stream") ?? false {
            var body = Data("event: message\ndata: ".utf8)
            body.append(reply)
            body.append(Data("\n\n".utf8))
            return send(fd, 200, body, type: "text/event-stream", extra: extra)
        }
        return send(fd, 200, reply, type: "application/json", extra: extra)
    }

    private func send(_ fd: Int32, _ code: Int, _ body: String, type: String = "text/plain", extra: [String: String] = [:]) -> Bool {
        send(fd, code, Data(body.utf8), type: type, extra: extra)
    }
    private func send(_ fd: Int32, _ code: Int, _ body: Data, type: String, extra: [String: String]) -> Bool {
        let reasons = [
            200: "OK", 202: "Accepted", 400: "Bad Request", 401: "Unauthorized", 403: "Forbidden", 404: "Not Found",
            405: "Method Not Allowed", 409: "Conflict", 411: "Length Required", 413: "Content Too Large", 431: "Headers Too Large",
        ]
        var head = "HTTP/1.1 \(code) \(reasons[code] ?? "Error")\r\nContent-Length: \(body.count)\r\nContent-Type: \(type)\r\n"
        for (k, v) in extra { head += "\(k): \(v.filter { $0 != "\r" && $0 != "\n" })\r\n" }
        if code >= 400 && code != 404 && code != 405 && code != 409 { head += "Connection: close\r\n" }
        var out = Data((head + "\r\n").utf8)
        out.append(body)
        return out.withUnsafeBytes { p in
            var sent = 0
            while sent < p.count {
                let n = Darwin.send(fd, p.baseAddress! + sent, p.count - sent, 0)
                if n <= 0 { return false }
                sent += n
            }
            return true
        }
    }
}
