import AppKit
import Foundation
import Testing

@testable import AxonEngine
@testable import AxonUI

/// Stands in for the Keychain, so that no test touches the real one.
final class NoKeychain: KeyPlace, @unchecked Sendable {
    var key: Data?
    func read(ask _: Bool) throws -> Data? { key }
    func write(_ k: Data) throws { key = k }
    func remove() throws { key = nil }
}

@Test func theDifferenceShowsChangedLinesAndTheirNeighbours() {
    let old = (1...20).map(String.init).joined(separator: "\n") + "\n", new = old.replacingOccurrences(of: "\n10\n", with: "\nten\nmore\n")
    let d = DiffLine.between(old, new, around: 1)
    #expect(d.map(\.text) == ["1", "…", "9", "10", "ten", "more", "11", "…"] && d.map(\.kind) == [.same, .gap, .same, .old, .new, .new, .same, .gap])
    #expect(DiffLine.between("", "a\nb\n").map(\.kind) == [.new, .new])
    #expect(DiffLine.between("a\n", "").map(\.kind) == [.old])
    #expect(DiffLine.between("a\nb\n", "a\nb\n").map(\.kind) == [.same, .gap])
}
@Test func hiddenCharactersAreSpelledOut() {
    #expect(DiffLine.visible("a\u{202E}b\u{200B}c\u{0}\u{A0}\r") == "a\\u{202e}b\\u{200b}c\\u{0}\\u{a0}\\u{d}")
    #expect(DiffLine.visible("\tpress(\"ü 日本\")\n") == "\tpress(\"ü 日本\")\n")
}

@MainActor final class ProgramTests {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("axon-page-\(UUID().uuidString)")
    let store: ProgramStore
    init() throws {
        store = ProgramStore(folder.appendingPathComponent("programs"), keys: Keys(NoKeychain(), mark: folder.appendingPathComponent("mark")))
    }
    deinit { try? FileManager.default.removeItem(at: folder) }

    @Test func aChangeCountsOnlyOnceItWasSeenAndConfirmed() async throws {
        let page = Programs(store)
        await page.refresh()
        #expect(page.keyProblem == Keys.Problem.none && page.list.isEmpty)
        page.act { try $0.unlock() }
        try store.save("good()", goal: "sort the list", app: "Paint")
        await page.refresh()
        let id = try #require(page.list.first?.id)
        await page.show(id)
        #expect(page.keyProblem == nil && page.text.hasSuffix("good()\n") && page.change == nil)

        let copy = try store.draft(id), mine = page.text.replacingOccurrences(of: "good", with: "better")
        try mine.write(to: copy, atomically: true, encoding: .utf8)
        await page.refresh()
        #expect(page.change?.new == mine && !page.settled)
        page.approve() // too soon
        #expect(store.all(for: "Paint").map(\.code) == ["good()\n"])
        try await Task.sleep(for: .seconds(1.3))
        // The copy changes again behind the page: what was on screen counts.
        try mine.replacingOccurrences(of: "better", with: "evil").write(to: copy, atomically: true, encoding: .utf8)
        #expect(page.settled)
        page.approve()
        #expect(store.all(for: "Paint").map(\.code) == ["better()\n"])
        await page.refresh()
        #expect(page.change == nil && page.shown?.hasDraft == false)
    }
    @Test func aBlockedProgramIsShownAndCanBePutBack() async throws {
        try store.unlock()
        try store.save("good()", goal: "sort the list", app: "Paint")
        let page = Programs(store), id = try #require(try store.list().first?.id)
        try "evil()".write(to: folder.appendingPathComponent("programs/\(id)"), atomically: true, encoding: .utf8)
        await page.show(id)
        #expect(page.shown?.state == .changed && page.change?.new == "evil()" && page.text.hasSuffix("good()\n"))
        page.act { try $0.discard(id) }
        await page.refresh()
        #expect(page.shown?.state == .ready && page.change == nil)
        page.act { try $0.delete(id) }
        await page.refresh()
        #expect(page.open == nil && page.list.isEmpty)
    }
}
