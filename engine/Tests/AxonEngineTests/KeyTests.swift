import Foundation
import Testing

@testable import AxonEngine

/// Stands in for the Keychain, so that no test touches the real one.
final class FakeKeychain: KeyPlace, @unchecked Sendable {
    var key: Data?, needsQuestion = false, asked = 0
    func read(ask: Bool) throws -> Data? {
        if needsQuestion {
            guard ask else { throw Keys.Problem.refused }
            asked += 1
        }
        return key
    }
    func write(_ k: Data) throws { key = k }
    func remove() throws { key = nil }
}

final class KeyTests {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("axon-keys-\(UUID().uuidString)"), chain = FakeKeychain()
    final class Switch: @unchecked Sendable { var on = true }
    let encrypt = Switch()
    /// As after a new start of Axon.
    func keys() -> Keys { Keys(chain, mark: folder.appendingPathComponent("mark")) }
    func store() -> TraceStore { TraceStore(folder.appendingPathComponent("traces"), isOn: { true }, encrypts: { [encrypt] in encrypt.on }, keys: keys()) }
    deinit { try? FileManager.default.removeItem(at: folder) }

    let steps: [Trace.Step] = [
        .init(kind: .request, title: "Typed", text: "plant the magnolia", at: 0, took: nil), .init(kind: .thinking, title: "wisteria", text: "", at: 1, took: 0.5),
        .init(kind: .end, title: "Done", text: "planted", at: 2, took: nil),
    ]
    let media = [0: Media(kind: .sound, data: Data("the sound of a voice".utf8)), 1: Media(kind: .picture, data: Data("a picture of a tulip".utf8))]
    let secrets = ["magnolia", "wisteria", "planted", "sound of a voice", "tulip"]
    func readable() throws -> [String] {
        let all = try Data(contentsOf: folder.appendingPathComponent("traces/requests.sqlite"))
        return secrets.filter { all.range(of: Data($0.utf8)) != nil }
    }

    @Test func eachUseHasItsOwnKeyAndNoneIsMadeSilently() throws {
        #expect(throws: Keys.Problem.none) { try keys().key(for: "requests") }
        #expect(chain.key == nil)
        try keys().make()
        let first = chain.key
        try keys().make()
        #expect(chain.key == first && first?.count == 32)
        #expect(try keys().key(for: "requests") == keys().key(for: "requests"))
        #expect(try keys().key(for: "requests") != keys().key(for: "programs"))
        // Lost, or replaced by another one: never made again without the person.
        chain.key = nil
        #expect(throws: Keys.Problem.lost) { try keys().make() }
        chain.key = Data(repeating: 1, count: 32)
        #expect(throws: Keys.Problem.lost) { try keys().key(for: "requests") }
        try keys().startOver()
        #expect(try keys().key(for: "requests") == keys().key(for: "requests"))
    }
    @Test func aRefusalIsNotALoss() throws {
        try keys().make()
        chain.needsQuestion = true
        #expect(throws: Keys.Problem.refused) { try keys().key(for: "requests") }
        #expect(chain.asked == 0)
        let k = keys()
        try k.make() // now macOS may ask
        _ = try k.key(for: "requests")
        #expect(chain.asked == 1)
    }
    @Test func nothingReadableIsOnTheDisk() throws {
        let s = store()
        try s.unlock()
        try s.save(steps, Date(), media)
        #expect(try readable() == [])
        let t = try #require(try store().list().first)
        #expect(t.steps == [steps[0], steps[2]] && !t.hidden)
        #expect(try store().load(t.id)?.steps == steps)
        #expect(try store().load(t.id)?.media == media)
    }
    @Test func theSwitchChangesWhatIsAlreadyThere() throws {
        encrypt.on = false
        let s = store()
        for i in 0..<5 { try s.save(steps, Date(timeIntervalSinceNow: Double(-i)), media) }
        #expect(try readable() == secrets)
        encrypt.on = true
        #expect(throws: Keys.Problem.none) { try s.settle() }
        try s.unlock()
        try s.settle()
        #expect(try readable() == [])
        #expect(try s.list().count == 5)
        for t in try s.list() { #expect(try s.load(t.id)?.media == media) }
        encrypt.on = false
        try s.settle()
        #expect(try readable() == secrets)
        for t in try s.list() { #expect(try s.load(t.id)?.steps == steps) }
    }
    @Test func withoutTheKeyNothingIsRecordedAndNothingBreaks() async throws {
        let s = store()
        try s.unlock()
        try s.save(steps, Date(), media)
        chain.needsQuestion = true
        let later = store()
        #expect(later.keyProblem == .refused)
        #expect(throws: Keys.Problem.refused) { try later.save(steps, Date()) }
        // The list still shows that there is something, but not what.
        let t = try #require(try later.list().first)
        #expect(t.hidden && t.steps.map(\.text) == ["", ""] && t.steps.map(\.kind) == [.request, .end])
        #expect(throws: Keys.Problem.refused) { try later.load(t.id) }
        // A request goes on, and the reason is there to be shown.
        #expect(try await Trace.record("hello", spoken: false, in: later) { "hi" } == "hi")
        await later.flush()
        #expect(later.failure?.contains("does not let Axon read") == true)
        #expect(try later.list().count == 1)
        try later.delete(t.id)
        #expect(try later.list().isEmpty)
    }
    @Test func partsCannotBeSwappedAndDeletedOnesStayUnreadable() throws {
        let s = store()
        try s.unlock()
        try s.save(steps, Date(), media)
        let id = try #require(try s.list().first?.id), db = try Database(s.file)
        try db.run("UPDATE step SET text = (SELECT title FROM step WHERE n = 0) WHERE n = 0")
        #expect(throws: (any Error).self) { try s.load(id) }
        var key = Data()
        try db.run("SELECT key FROM request") { key = $0.data(0) }
        #expect(try Data(contentsOf: s.file).range(of: key) != nil)
        try s.delete(id)
        #expect(try Data(contentsOf: s.file).range(of: key) == nil)
    }
}
