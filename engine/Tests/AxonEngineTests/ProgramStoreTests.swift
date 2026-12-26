import CryptoKit
import Foundation
import Testing

@testable import AxonEngine

/// A Keychain that only this test knows.
final class MemoryKeychain: KeyPlace, @unchecked Sendable {
    var key: Data?, needsQuestion = false
    func read(ask: Bool) throws -> Data? { if key != nil, needsQuestion, !ask { throw Keys.Problem.refused }; return key }
    func write(_ k: Data) throws { key = k }
    func remove() throws { key = nil }
}

final class ProgramStoreTests {
    final class Clock: @unchecked Sendable { var now = Date(timeIntervalSince1970: 1_000_000) }
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("axon-store-\(UUID().uuidString)"), chain = MemoryKeychain(), clock = Clock()
    var programs: URL { folder.appendingPathComponent("programs") }
    var keys: Keys { Keys(chain, mark: folder.appendingPathComponent("mark")) }
    /// As after a new start of Axon.
    func store(most: Int = 30) -> ProgramStore { ProgramStore(programs, keys: keys, most: most, now: { [clock] in clock.now }) }
    init() throws { try keys.make() }
    deinit { try? FileManager.default.removeItem(at: folder) }

    func saved(_ code: String = "good()", _ goal: String = "sort the list") throws -> SavedProgram {
        try store().save(code, goal: goal, app: "Paint")
        return try #require(store().all(for: "Paint").first { $0.goal == goal })
    }
    func outside(_ id: String, _ text: String) throws { try Data(text.utf8).write(to: programs.appendingPathComponent(id)) }
    let evil = "// {\"app\":\"Paint\",\"goal\":\"sort the list\"}\nevil()\n"

    @Test func whatWasSavedRunsAndIsCounted() throws {
        let p = try saved()
        #expect(p.code == "good()\n" && store().all(for: "Safari").isEmpty)
        clock.now += 100
        store().note(p, worked: true)
        let i = try #require(try store().list().first)
        #expect(i.times == 1 && i.successes == 1 && i.failures == 0 && i.state == .ready && i.used == clock.now && i.created < i.used)
        try store().save("better()", goal: "something else", app: "Paint", instead: p)
        #expect(try store().list().map(\.times) == [1] && store().all(for: "Paint").map(\.code) == ["better()\n"] && store().all(for: "Paint")[0].goal == "sort the list")
        store().note(p, worked: false)
        #expect(try store().list().isEmpty)
    }
    @Test func aChangedFileNeverRuns() throws {
        let p = try saved(), was = try String(contentsOf: programs.appendingPathComponent(p.id), encoding: .utf8)
        try outside(p.id, evil)
        #expect(try store().all(for: "Paint").isEmpty && store().list().map(\.state) == [.changed])
        #expect(throws: (any Error).self) { try store().save("x()", goal: "", app: "Paint", instead: p) }
        #expect(throws: (any Error).self) { try store().draft(p.id) }
        let c = try #require(try store().change(p.id))
        #expect(c.old == was && c.new == evil)
        try store().discard(p.id)
        #expect(store().all(for: "Paint").map(\.code) == ["good()\n"])
        try FileManager.default.removeItem(at: programs.appendingPathComponent(p.id))
        #expect(try store().all(for: "Paint").isEmpty && store().change(p.id)?.new == "")
    }
    @Test func swappedAndAddedFilesNeverRun() throws {
        let a = try saved("a()", "first"), b = try saved("b()", "second")
        let fa = programs.appendingPathComponent(a.id), fb = programs.appendingPathComponent(b.id), ta = try Data(contentsOf: fa), tb = try Data(contentsOf: fb)
        try tb.write(to: fa); try ta.write(to: fb)
        try outside("new.js", evil)
        #expect(store().all(for: "Paint").isEmpty)
        #expect(try Set(store().list().map(\.state)) == [.changed, .added])
        let c = try #require(try store().change("new.js"))
        #expect(c.old == "" && c.new == evil)
        try store().approve("new.js", evil)
        #expect(store().all(for: "Paint").map(\.code) == ["evil()\n"]) // the person wanted it
    }
    @Test func aLinkIsNotFollowed() throws {
        let p = try saved(), f = programs.appendingPathComponent(p.id), other = folder.appendingPathComponent("other.js")
        try FileManager.default.moveItem(at: f, to: other)
        try FileManager.default.createSymbolicLink(at: f, withDestinationURL: other)
        #expect(store().all(for: "Paint").isEmpty)
    }
    @Test func theListIsProtectedToo() throws {
        let p = try saved()
        try store().setKeep(p.id, .forever)
        let index = programs.appendingPathComponent("list")
        var d = try Data(contentsOf: index)
        let text = String(decoding: d.dropFirst(32), as: UTF8.self).replacingOccurrences(of: "\"times\":0", with: "\"times\":9")
        d = d.prefix(32) + Data(text.utf8)
        try d.write(to: index)
        #expect(try store().all(for: "Paint").isEmpty && store().list().map(\.state) == [.added])
        // A list sealed with another key is no better.
        try (Data(HMAC<SHA256>.authenticationCode(for: Data(text.utf8), using: SymmetricKey(size: .bits256))) + Data(text.utf8)).write(to: index)
        #expect(store().all(for: "Paint").isEmpty)
    }
    @Test func anEditCountsOnlyAfterItWasApproved() throws {
        let p = try saved(), copy = try store().draft(p.id)
        #expect(try store().change(p.id) == nil)
        try Data(evil.utf8).write(to: copy)
        #expect(try store().list().first?.hasDraft == true && store().all(for: "Paint").map(\.code) == ["good()\n"])
        let seen = try #require(try store().change(p.id)).new
        try Data(evil.replacingOccurrences(of: "evil", with: "worse").utf8).write(to: copy) // after the person looked
        try store().approve(p.id, seen)
        #expect(try store().all(for: "Paint").map(\.code) == ["evil()\n"] && store().list().first?.hasDraft == false)
        #expect(throws: (any Error).self) { try store().approve(p.id, "no first line") }
        #expect(throws: (any Error).self) { try store().approve("../mark", evil) }
    }
    @Test func programsGoWhenTheirTimeIsOver() throws {
        let short = try saved("a()", "short"), long = try saved("b()", "long"), kept = try saved("c()", "kept")
        try store().setKeep(long.id, .days(20)); try store().setKeep(kept.id, .forever)
        _ = try store().draft(short.id)
        clock.now += 8 * 86_400
        #expect(try Set(store().list().map(\.goal)) == ["long", "kept"])
        clock.now += 90 * 86_400
        store().note(kept, worked: false)
        #expect(try store().list().map(\.failures) == [1])
        #expect(try Set(FileManager.default.subpathsOfDirectory(atPath: programs.path)) == ["list", "drafts", kept.id])
        try store().setDefaultDays(1)
        #expect(try store().defaultDays() == 1)
        #expect(throws: (any Error).self) { try store().setDefaultDays(.nan) }
        for i in 0..<4 { clock.now += 1; _ = try store(most: 2).save("d()", goal: "many \(i)", app: "Paint") }
        #expect(try Set(store().list().map(\.goal)) == ["many 2", "many 3", "kept"])
        try store().delete(kept.id)
        #expect(!store().all(for: "Paint").contains { $0.id == kept.id })
    }
    @Test func withoutTheKeyNothingIsSavedOrUsed() throws {
        _ = try saved()
        chain.needsQuestion = true
        #expect(store().all(for: "Paint").isEmpty)
        #expect(throws: Keys.Problem.refused) { try store().list() }
        #expect(throws: Keys.Problem.refused) { try store().save("x()", goal: "x", app: "Paint") }
        chain.needsQuestion = false
        #expect(store().all(for: "Paint").count == 1)
        chain.key = nil
        #expect(throws: Keys.Problem.lost) { try store().list() }
        try keys.startOver() // the files are still there, but nobody can tell any more what Axon saved
        #expect(try store().all(for: "Paint").isEmpty && store().list().map(\.state) == [.added])
    }
}
