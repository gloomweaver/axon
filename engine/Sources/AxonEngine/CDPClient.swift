import Foundation

/// One WebSocket. Tests pass a fake.
public protocol CDPSocket: AnyObject, Sendable {
    func send(_ text: String) async throws
    func receive() async throws -> String
    func close()
}
final class WebSocket: CDPSocket, @unchecked Sendable {
    private let session: URLSession, task: URLSessionWebSocketTask
    init(_ url: URL) {
        let c = URLSessionConfiguration.ephemeral
        c.connectionProxyDictionary = [:]
        session = URLSession(configuration: c)
        task = session.webSocketTask(with: url)
        task.maximumMessageSize = 32 << 20 // 1 MB unless set, and some events carry whole documents
        task.resume()
    }
    func send(_ text: String) async throws { try await task.send(.string(text)) }
    func receive() async throws -> String {
        switch try await task.receive() {
        case .string(let s): return s
        case .data(let d): return String(decoding: d, as: UTF8.self)
        @unknown default: return ""
        }
    }
    func close() { task.cancel(with: .goingAway, reason: nil); session.invalidateAndCancel() }
}

/// An error that the browser itself reported.
struct CDPError: Error, LocalizedError {
    let method: String, message: String
    var errorDescription: String? { "The browser refused \(method): \(message)" }
}

/// The Chrome DevTools Protocol over one WebSocket: numbered requests, their answers in any order, and events.
public final class CDPClient: @unchecked Sendable {
    private struct Reply: Decodable {
        struct Failure: Decodable { let message: String }
        let id: Int?, method: String?, error: Failure?
    }
    private let socket: CDPSocket, onEvent: @Sendable (String, JSON) -> Void
    private let lock = NSLock()
    private var nextID = 1, ended: String?
    private var waiting: [Int: (method: String, reply: CheckedContinuation<Data, Error>)] = [:]

    /// `onEvent` runs on the reading task, in the order the events came. It must not block.
    public init(_ socket: CDPSocket, onEvent: @escaping @Sendable (String, JSON) -> Void = { _, _ in }) {
        self.socket = socket; self.onEvent = onEvent
        Task { [weak self, socket] in
            while true {
                do {
                    let text = try await socket.receive()
                    guard let self else { return }
                    self.handle(Data(text.utf8))
                } catch { self?.end("The connection to the browser closed."); return }
            }
        }
    }
    deinit { socket.close() }

    public var isOpen: Bool { lock.withLock { ended == nil } }
    public func close() { end("The connection to the browser was closed.") }

    private func end(_ why: String) {
        let left = lock.withLock {
            if ended == nil { ended = why }
            defer { waiting = [:] }
            return Array(waiting.values)
        }
        socket.close()
        for w in left { w.reply.resume(throwing: AxonError(why)) }
    }
    private func handle(_ data: Data) {
        guard let m = try? JSONDecoder().decode(Reply.self, from: data) else { return }
        if let id = m.id {
            guard let w = lock.withLock({ waiting.removeValue(forKey: id) }) else { return }
            if let e = m.error { w.reply.resume(throwing: CDPError(method: w.method, message: e.message)) } else { w.reply.resume(returning: data) }
            return
        }
        guard let method = m.method else { return }
        let params = ((try? JSONSerialization.jsonObject(with: data)) as? JSON)?["params"] as? JSON ?? [:]
        onEvent(method, params)
        if method == "Inspector.detached" { end("The tab was closed.") }
    }
    private func fail(_ id: Int, _ e: Error) { lock.withLock { waiting.removeValue(forKey: id) }?.reply.resume(throwing: e) }

    /// Sends one command and returns the whole answer as it came.
    @discardableResult
    public func send(method: String, params: JSON = [:], timeout: Double = 15) async throws -> Data {
        try Task.checkCancellation()
        let id = lock.withLock {
            defer { nextID += 1 }; return nextID
        }
        let text = String(decoding: try JSONSerialization.data(withJSONObject: ["id": id, "method": method, "params": params] as JSON, options: [.withoutEscapingSlashes]), as: UTF8.self)
        let clock = Task { [weak self] in
            try await Task.sleep(for: .seconds(timeout))
            self?.fail(id, AxonError("The browser did not answer \(method) in \(Int(timeout)) s."))
        }
        defer { clock.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { k in
                let gone: String? = lock.withLock {
                    if ended == nil { waiting[id] = (method, k) }; return ended
                }
                if let gone { return k.resume(throwing: AxonError(gone)) }
                if Task.isCancelled { return fail(id, CancellationError()) }
                Task { do { try await socket.send(text) } catch { fail(id, error) } }
            }
        } onCancel: {
            fail(id, CancellationError())
        }
    }
    /// The same, with only the "result" part.
    @discardableResult
    func ask(_ method: String, _ params: JSON = [:], timeout: Double = 15) async throws -> JSON {
        (try JSONSerialization.jsonObject(with: try await send(method: method, params: params, timeout: timeout)) as? JSON)?["result"] as? JSON ?? [:]
    }
}

/// A tab, as `/json/list` describes it.
public struct CDPTarget: Decodable, Equatable, Sendable {
    public let id: String, type: String, url: String, webSocketDebuggerUrl: String?
    var isPage: Bool { type == "page" && !url.hasPrefix("devtools://") && !url.hasPrefix("chrome-extension://") }
}

/// Follows what a page is doing, from the events it sends.
final class PageActivity: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [String: Date] = [:], quietSince = Date(), mainFrame = ""
    private var loadingSince: Date?, committed: Date?, asked: [(text: String, type: String)] = [], navigations = 0
    /// Requests that stay open by design or that no page waits for.
    private static let background: Set<String> = ["EventSource", "WebSocket", "Ping", "Media", "Prefetch"]

    func main(_ frame: String) { lock.withLock { mainFrame = frame } }
    /// Counts the documents the tab has shown. What was numbered in an older one is gone.
    var generation: Int { lock.withLock { navigations } }
    func expectLoad() {
        lock.withLock {
            loadingSince = Date(); committed = nil
        }
    }
    func expectNothing() { lock.withLock { loadingSince = nil } }

    func event(_ method: String, _ p: JSON) {
        lock.lock(); defer { lock.unlock() }
        let id = p["requestId"] as? String ?? ""
        switch method {
        case "Network.requestWillBeSent":
            let type = p["type"] as? String ?? ""
            if type == "Document", p["frameId"] as? String == mainFrame { if loadingSince == nil { loadingSince = Date(); committed = nil } }
            if !Self.background.contains(type) { requests[id] = requests[id] ?? Date(); quietSince = Date() }
        case "Network.loadingFinished", "Network.loadingFailed": if requests.removeValue(forKey: id) != nil { quietSince = Date() }
        case "Page.frameNavigated":
            guard let f = p["frame"] as? JSON, f["parentId"] == nil else { return }
            mainFrame = f["id"] as? String ?? mainFrame
            navigations += 1; committed = Date(); requests = [:]; quietSince = Date()
            if loadingSince == nil { loadingSince = Date() }
        case "Page.loadEventFired": if committed != nil { loadingSince = nil }; quietSince = Date()
        case "Page.frameStoppedLoading": if p["frameId"] as? String == mainFrame { loadingSince = nil }
        case "Page.javascriptDialogOpening": asked.append((p["message"] as? String ?? "", p["type"] as? String ?? ""))
        default: break
        }
    }
    func takeQuestions() -> [(text: String, type: String)] {
        lock.withLock {
            defer { asked = [] }; return asked
        }
    }
    /// Loaded, and nothing on the network for `quiet` seconds. Requests older than 2 s are long polls, not content.
    func rests(quiet: Double, now: Date = Date()) -> Bool {
        lock.withLock { loadingSince == nil && now.timeIntervalSince(quietSince) >= quiet && !requests.values.contains { now.timeIntervalSince($0) < 2 } }
    }
    /// A slow site may take 15 s to answer. Once its page has arrived it gets `limit` seconds to load.
    func tooLate(since start: Date, limit: Double, now: Date = Date()) -> Bool {
        lock.withLock {
            if let l = loadingSince, committed == nil { return now.timeIntervalSince(l) > 15 }
            return now.timeIntervalSince(max(start, committed ?? start)) > limit
        }
    }
}
