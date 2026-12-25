import Foundation
import Testing

@testable import AxonEngine

/// A browser that answers only when the test says so.
private final class FakeSocket: CDPSocket, @unchecked Sendable {
    private let lock = NSLock()
    private var log: [JSON] = []
    private let incoming: AsyncThrowingStream<String, Error>, feed: AsyncThrowingStream<String, Error>.Continuation
    private var reader: AsyncThrowingStream<String, Error>.Iterator
    /// Answers each command at once, when set.
    var answer: ((JSON) -> String?)?
    init() { (incoming, feed) = AsyncThrowingStream.makeStream(); reader = incoming.makeAsyncIterator() }
    var sent: [JSON] { lock.withLock { log } }
    func send(_ text: String) async throws {
        let m = try JSONSerialization.jsonObject(with: Data(text.utf8)) as! JSON
        lock.withLock { log.append(m) }
        if let a = answer?(m) { say(a) }
    }
    func receive() async throws -> String {
        guard let s = try await reader.next() else { throw AxonError("closed") }
        return s
    }
    func say(_ s: String) { feed.yield(s) }
    func close() { feed.finish() }
}
private final class Log: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [String] = []
    func add(_ s: String) { lock.withLock { all.append(s) } }
    var lines: [String] { lock.withLock { all } }
}
private func until(_ ok: () -> Bool) async throws {
    for _ in 0..<400 { if ok() { return }; try await Task.sleep(for: .milliseconds(5)) }
    throw AxonError("Waited too long")
}
private func message(_ e: Error?) -> String { e?.localizedDescription ?? "no error" }

struct CDPTests {
    @Test func answersFindTheirRequestInAnyOrder() async throws {
        let s = FakeSocket(), c = CDPClient(s)
        async let a = c.ask("A.first", ["x": 1]), b = c.ask("B.second")
        try await until { s.sent.count == 2 }
        #expect(Set(s.sent.compactMap { $0["id"] as? Int }) == [1, 2])
        #expect(s.sent.first { $0["method"] as? String == "A.first" }?["params"] as? [String: Int] == ["x": 1])
        for m in s.sent.reversed() { s.say(#"{"id":\#(m["id"]!),"result":{"to":"\#(m["method"]!)"}}"#) }
        #expect(try await a["to"] as? String == "A.first")
        #expect(try await b["to"] as? String == "B.second")
    }
    @Test func idsOnlyGrowAndDataIsTheWholeAnswer() async throws {
        let s = FakeSocket(), c = CDPClient(s)
        s.answer = { #"{"id":\#($0["id"]!),"result":{}}"# }
        for _ in 0..<5 { try await c.send(method: "X.y") }
        #expect(s.sent.map { $0["id"] as? Int } == [1, 2, 3, 4, 5])
        #expect(String(decoding: try await c.send(method: "X.y"), as: UTF8.self) == #"{"id":6,"result":{}}"#)
    }
    @Test func eventsArriveInOrderAndNoiseIsIgnored() async throws {
        let s = FakeSocket(), log = Log()
        let c = CDPClient(s) { m, p in log.add("\(m) \(p["requestId"] ?? "")") }
        for t in ["not json", #"{"id":99,"result":{}}"#, #"{"method":"Network.loadingFinished","params":{"requestId":"7"}}"#, #"{"method":"Page.loadEventFired","params":{"timestamp":1}}"#] {
            s.say(t)
        }
        try await until { log.lines.count == 2 }
        #expect(log.lines == ["Network.loadingFinished 7", "Page.loadEventFired "])
        #expect(c.isOpen)
    }
    @Test func aRefusalNamesTheCommand() async throws {
        let s = FakeSocket(), c = CDPClient(s)
        s.answer = { #"{"id":\#($0["id"]!),"error":{"code":-32000,"message":"Cannot find context"}}"# }
        let e = await #expect(throws: CDPError.self) { try await c.send(method: "Runtime.evaluate") }
        #expect(message(e).contains("Runtime.evaluate") && message(e).contains("Cannot find context"))
        #expect(c.isOpen)
    }
    @Test func aLostTabFailsEverythingThatWaits() async throws {
        for ending in ["detached", "closed"] {
            let s = FakeSocket(), c = CDPClient(s)
            let waiting = Task { try await c.send(method: "Page.navigate") }
            try await until { s.sent.count == 1 }
            if ending == "closed" { s.close() } else { s.say(#"{"method":"Inspector.detached","params":{"reason":"target_closed"}}"#) }
            await #expect(throws: AxonError.self) { try await waiting.value }
            #expect(!c.isOpen)
            await #expect(throws: AxonError.self) { try await c.send(method: "Page.enable") }
        }
    }
    @Test func waitingEndsWithTheTimeLimitOrACancel() async throws {
        let s = FakeSocket(), c = CDPClient(s)
        let late = await #expect(throws: AxonError.self) { try await c.send(method: "Slow.one", timeout: 0.05) }
        #expect(message(late).contains("Slow.one"))
        let work = Task { try await c.send(method: "Slow.two") }
        try await until { s.sent.count == 2 }
        work.cancel()
        await #expect(throws: CancellationError.self) { try await work.value }
        #expect(c.isOpen)
    }

    @Test func theTabIsTheNewOneElseTheSameElseTheLastUsed() throws {
        let list = #"""
            [{"id":"w","type":"service_worker","url":"https://a.example/sw.js"},{"id":"d","type":"page","url":"devtools://x"},
             {"id":"b","type":"page","url":"https://b.example/","webSocketDebuggerUrl":"ws://127.0.0.1:9222/devtools/page/b"},{"id":"a","type":"page","url":"https://a.example/"}]
            """#
        let pages = try JSONDecoder().decode([CDPTarget].self, from: Data(list.utf8)).filter(\.isPage)
        #expect(pages.map(\.id) == ["b", "a"])
        #expect(Browser.pick(pages, current: "a", known: ["a", "b"])?.id == "a")
        #expect(Browser.pick(pages, current: "a", known: ["a"])?.id == "b")
        #expect(Browser.pick(pages, current: "gone", known: ["a", "b", "gone"])?.id == "b")
        #expect(Browser.pick(pages, current: "", known: [])?.id == "b")
    }
    @Test func aPageRestsOnceLoadedAndQuiet() {
        let a = PageActivity(), now = Date()
        a.main("F")
        #expect(a.rests(quiet: 0.3, now: now + 1))
        a.expectLoad()
        a.event("Page.loadEventFired", [:]) // of the page being left
        #expect(!a.rests(quiet: 0.3, now: now + 1))
        #expect(!a.tooLate(since: now, limit: 5, now: now + 10)) // the site has not answered yet
        a.event("Page.frameNavigated", ["frame": ["id": "F"]])
        a.event("Page.frameNavigated", ["frame": ["id": "G", "parentId": "F"]])
        #expect(a.generation == 1)
        a.event("Network.requestWillBeSent", ["requestId": "1", "type": "XHR"])
        a.event("Network.requestWillBeSent", ["requestId": "2", "type": "EventSource"])
        a.event("Page.loadEventFired", [:])
        #expect(!a.rests(quiet: 0.3, now: Date() + 1))
        #expect(a.rests(quiet: 0.3, now: Date() + 3)) // a long poll does not hold it up
        a.event("Network.loadingFinished", ["requestId": "1"])
        #expect(a.rests(quiet: 0.3, now: Date() + 1))
        #expect(a.tooLate(since: Date(), limit: 5, now: Date() + 6))
    }
    @Test func onlyWebAddressesOpen() throws {
        #expect(try Browser.address("example.com/a?b=c").absoluteString == "https://example.com/a?b=c")
        #expect(try Browser.address("localhost:8080/x").absoluteString == "https://localhost:8080/x")
        #expect(try Browser.address(" http://example.com ").absoluteString == "http://example.com")
        for bad in ["file:///etc/passwd", "javascript:alert(1)", "chrome://settings", "data:text/html,x", "view-source:https://a.example", ""] {
            #expect(throws: AxonError.self, "\(bad)") { try Browser.address(bad) }
        }
    }
    @Test func theDebuggingPortStaysOnTheGuestsLoopback() {
        for linux in [true, false] {
            let s = GuestBrowser.launch(linux: linux)
            for flag in ["--remote-debugging-port=9222", "--remote-debugging-address=127.0.0.1", "--user-data-dir=\"$HOME/.axon/browser\"", "--no-first-run", "--no-default-browser-check"] {
                #expect(s.contains(flag))
            }
            #expect(!s.contains("remote-allow-origins"))
        }
        // A profile's cookies need the guest's own keychain.
        #expect(!GuestBrowser.launch(linux: false, folder: "/Volumes/My Shared Files/browser", ownKeychain: true).contains("mock-keychain"))
    }
}

@MainActor
struct BrowserAgentTests {
    /// A sandbox whose browser tools answer with a numbered page.
    final class Target: ToolClient {
        let inner = FakeTarget()
        var pages = 0
        func listTools() async throws -> [Tool] { BrowserTools.definitions + (try await inner.listTools()) }
        func call(_ name: String, _ args: JSON) async throws -> ToolOutput {
            guard name.hasPrefix("browser_") else { return try await inner.call(name, args) }
            pages += 1
            return ToolOutput("Did \(name).", structured: ["page": "PAGE \(pages)"])
        }
        func close() async {}
    }
    @Test func onlyTheNewestPageStaysAndItsIdsAreNotForApps() async throws {
        let t = Target(), vm = FakeSandbox()
        let brain = Script([
            .call("browser_navigate", ["url": "example.com"]), .call("browser_click", ["id": 1]), .call("click", ["id": 1]), .call("get_ui_tree", [:]), .call("click", ["id": 1]), .say("done"),
        ])
        let e = Engine(mode: .vmLinux, sandbox: vm, linux: vm, brain: brain) { _, _ in t }
        #expect(try await e.run("go") == "done")
        let third = brain.seen[2].map(\.content).joined(separator: "\n")
        #expect(third.contains("Did browser_click.") && third.contains("PAGE 2") && !third.contains("PAGE 1"))
        #expect(brain.seen[3].last!.content.contains("Use browser_click"))
        #expect(t.inner.calls.filter { $0.hasPrefix("click") }.count == 1)
    }
    @Test func scrollingALongPageIsNotARepeat() async throws {
        let t = Target(), vm = FakeSandbox()
        let brain = Script(Array(repeating: .call("browser_scroll", ["direction": "down"]), count: 7) + [.say("read it all")])
        let e = Engine(mode: .vmLinux, sandbox: vm, linux: vm, brain: brain) { _, _ in t }
        #expect(try await e.run("go") == "read it all")
    }
    @Test func theOtherToolsAppearWithAPage() async throws {
        final class NoBrowser: BrowserHost, @unchecked Sendable { func open() async throws -> Int { throw AxonError("no browser") }; func close() {} }
        let state = BrowserTools.State(), inner = FakeTarget(), t = BrowserTools(inner, host: NoBrowser(), state: state)
        #expect(try await t.listTools().map(\.name).prefix(2) == ["browser_navigate", "get_ui_tree"])
        state.active = true
        #expect(try await t.listTools().map(\.name).prefix(6) == ["browser_navigate", "browser_snapshot", "browser_click", "browser_type", "browser_scroll", "get_ui_tree"])
        let r = try await t.call("browser_snapshot", [:])
        #expect(r.isError && r.text == "no browser")
        _ = try await t.call("click", ["id": 1])
        #expect(inner.calls == [#"click {"id":1}"#])
    }
}
