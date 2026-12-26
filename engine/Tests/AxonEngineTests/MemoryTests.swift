import Foundation
import Testing

@testable import AxonEngine

final class MemoryTests {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("axon-memories-\(UUID().uuidString)"), chain = FakeKeychain()
    final class Switch: @unchecked Sendable { var on = true }
    let use = Switch()
    /// As after a new start of Axon.
    func store(most: Int = 500) -> MemoryStore {
        MemoryStore(folder, most: most, keys: Keys(chain, mark: folder.appendingPathComponent("mark"))) { [use] in use.on }
    }
    init() throws { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true); try store().unlock() }
    deinit { try? FileManager.default.removeItem(at: folder) }
    func learned(_ text: String, _ about: String, _ place: Memory.Place) -> Memory { Memory(own: false, place: place, text: text, about: about) }

    @Test func nothingReadableIsOnTheDisk() throws {
        let s = store()
        try s.save(Memory(own: true, place: .init(app: "Wisteria"), text: "By magnolia I mean the tulip"))
        try s.save(learned("Click New", "create note", .init(site: "daffodil.example")))
        let file = try Data(contentsOf: s.file)
        for w in ["Wisteria", "magnolia", "tulip", "daffodil", "create", "Click"] { #expect(file.range(of: Data(w.utf8)) == nil) }
        #expect(try FileManager.default.attributesOfItem(atPath: s.file.path)[.posixPermissions] as? Int == 0o600)
        #expect(try store().list().all.map(\.own) == [true, false])
        // Deleted ones leave no trace either.
        let rows = try Database(s.file)
        var key = Data()
        try rows.run("SELECT key FROM memory") { key = $0.data(0) }
        try s.deleteAll()
        #expect(try Data(contentsOf: s.file).range(of: key) == nil)
        #expect(try s.list().all.isEmpty)
    }
    @Test func withoutTheKeyAxonJustHasNoMemories() throws {
        try store().save(Memory(own: true, text: "By magnolia I mean the tulip"))
        chain.needsQuestion = true
        let s = store()
        #expect(s.keyProblem == .refused && s.find("water the magnolia", at: nil).isEmpty)
        #expect(throws: Keys.Problem.refused) { try s.save(Memory(own: true, text: "more")) }
        #expect(chain.asked == 0)
        chain.needsQuestion = false
        #expect(store().find("water the magnolia", at: nil).count == 1)
        try s.startOver()
        #expect(try s.list().unreadable == 1)
    }
    @Test func offMeansNothingIsKeptOrUsed() throws {
        let s = store()
        try s.save(Memory(own: true, text: "By magnolia I mean the tulip"))
        use.on = false
        #expect(s.find("water the magnolia", at: nil).isEmpty)
        #expect(throws: (any Error).self) { try s.save(Memory(own: true, text: "more")) }
        #expect(try s.list().all.count == 1) // the person can still see and delete it
    }
    @Test func passwordsAndLongTextsAreRefused() throws {
        let s = store()
        for t in ["my password is hunter2", "пароль: hunter2", "", "  ", String(repeating: "a", count: 301)] { #expect(throws: (any Error).self) { try s.save(Memory(own: true, text: t)) } }
        #expect(try s.list().all.isEmpty)
    }

    static let garden: [Memory] = [
        .init(own: true, text: "When I say calendar, I mean the work calendar"),
        .init(own: true, text: "My brother is called Alex"),
        .init(own: true, text: "Музыку включай тихо"),
        .init(own: true, place: .init(app: "Notes"), text: "Put new ones into the folder Ideas"),
        .init(own: false, place: .init(site: "youtube.com"), text: "video search", about: "search video"),
        .init(own: false, place: .init(app: "Notes"), text: "new note", about: "create note"),
        .init(own: false, place: .init(app: "Notes"), text: "find note", about: "search note"),
        .init(own: false, place: .init(app: "Mail"), text: "new mail", about: "create mail"),
    ]
    func found(_ request: String, _ now: Memory.Place? = nil) -> [String] { MemoryStore.choose(Self.garden, request, now, Memory.room, Memory.most).map(\.text) }

    @Test func onlyWhatFitsIsFound() {
        #expect(found("add lunch to my calendar") == ["When I say calendar, I mean the work calendar"])
        #expect(found("find cat videos on YouTube") == ["video search"])
        #expect(found("find cat videos").isEmpty) // no site is named or open
        #expect(found("find cat videos", .init(app: "Safari", site: "youtube.com")) == ["video search"])
        #expect(found("make a new note", .init(app: "Notes")) == ["Put new ones into the folder Ideas", "new note"])
        #expect(found("write a message to Alex") == ["My brother is called Alex"])
        #expect(found("plan my work week").isEmpty) // "work" is only what the note explains
        for r in ["open the calculator", "what time is it", "work out 12 times 7", "scroll down", "turn on dark mode"] { #expect(found(r).isEmpty, "\(r)") }
    }
    @Test func russianRequestsFindEnglishNotesAndTheOtherWayRound() {
        #expect(found("Добавь обед в календарь") == ["When I say calendar, I mean the work calendar"])
        #expect(found("найди на ютубе видео с котами") == ["video search"])
        #expect(found("создай новую заметку", .init(app: "Notes")).contains("new note"))
        #expect(found("play some music") == ["Музыку включай тихо"])
        #expect(found("сколько будет двенадцать на семь").isEmpty)
    }
    @Test func theModelNeverGetsMuch() {
        let many = (0..<200).map { Memory(own: true, text: "calendar \($0) " + String(repeating: "x", count: 280)) }
        let got = MemoryStore.choose(many, "open my calendar", nil, Memory.room, Memory.most)
        #expect(!got.isEmpty && got.reduce(0) { $0 + $1.line.count } <= Memory.room)
        let short = (0..<200).map { Memory(own: true, text: "calendar \($0)") }
        #expect(MemoryStore.choose(short, "open my calendar", nil, Memory.room, Memory.most).count == Memory.most)
    }
    @Test func learnedOnesAreReplacedLimitedAndDropped() throws {
        let s = store(most: 3), notes = Memory.Place(app: "Notes")
        try s.save(learned("old way", "create note", notes))
        try s.save(learned("new way", "create note", notes))
        #expect(try s.list().all.map(\.text) == ["new way"])
        try s.save(Memory(own: true, text: "mine about a note"))
        for i in 0..<5 { try s.save(learned("way \(i)", "search \(i)", notes)) }
        #expect(try s.list().all.count == 4)
        // Two failures in a row remove a learned one, but never the person's own.
        let ids = Set(try s.list().all.map(\.id))
        try s.used(ids, helped: false); try s.used(ids, helped: true); try s.used(ids, helped: false)
        #expect(try s.list().all.count == 4)
        try s.used(ids, helped: false)
        #expect(try s.list().all.map(\.own) == [true])
    }
    @Test func aSearchAmongManyIsQuick() throws {
        let s = store(most: 2000)
        let k = try Keys(chain, mark: folder.appendingPathComponent("mark")).key(for: "memories")
        try s.save(Memory(own: true, text: "By magnolia I mean the tulip"))
        let db = try Database(s.file)
        try db.run("BEGIN")
        for i in 0..<1000 {
            let m = learned("In Notes: click Button \"New Note\", then type into TextArea \(i).", "create note", .init(app: "Notes \(i)")), l = try RequestLock(new: m.id, k)
            try db.run("INSERT INTO memory VALUES (?, ?, ?)", m.id, l.locked, try l.seal(JSONEncoder().encode(m), "memory"))
        }
        try db.run("COMMIT")
        let began = Date()
        for _ in 0..<10 { #expect(s.find("water the magnolia", at: nil).count == 1) }
        let ms = -began.timeIntervalSinceNow * 100
        print("one search among 1001 memories: \(ms) ms")
        #expect(ms < 1000)
    }
}
