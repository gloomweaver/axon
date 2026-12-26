import CryptoKit
import Foundation

/// A short note that helps with later requests.
public struct Memory: Identifiable, Equatable, Codable, Sendable {
    /// Where it belongs. A site is a host such as "example.com".
    public struct Place: Equatable, Codable, Sendable {
        public var app: String?, site: String?
        var linux = false
        public init(app: String? = nil, site: String? = nil) { self.app = app; self.site = site }
        /// What a person writes: a site has a dot, an app has none.
        public init?(_ s: String) {
            let s = s.trimmed
            if s.isEmpty { return nil }
            if s.contains("."), !s.contains(" "), let h = URL(string: s.contains("://") ? s : "https://\(s)")?.host { site = Self.host(h) } else { app = s }
        }
        public var name: String { site ?? app ?? "" }
        static func host(_ h: String) -> String { let h = h.lowercased(); return h.hasPrefix("www.") ? String(h.dropFirst(4)) : h }
        func named(in b: Words.Bag) -> Bool {
            if let site { return b.names(site.split(separator: ".").dropLast().last.map(String.init) ?? site) }
            return app.map(b.names) ?? false
        }
        func same(_ o: Place) -> Bool { site != nil || o.site != nil ? site == o.site : app?.lowercased() == o.app?.lowercased() }
    }
    public var id = UUID().uuidString
    /// The person wrote or said it. Otherwise Axon learned it from its own work.
    public var own: Bool
    public var place: Place?
    public var text: String
    /// What it is for, as words or meanings that are compared with a request.
    var about = ""
    public var created = Date(), used: Date?, uses = 0
    /// How often in a row it did not help.
    var failed = 0

    public init(own: Bool, place: Place? = nil, text: String) { self.own = own; self.place = place; self.text = text }
    init(own: Bool, place: Place? = nil, text: String, about: String) { self.init(own: own, place: place, text: text); self.about = about }

    /// The longest one that is kept.
    public static let longest = 300
    /// How many go to the model for one request, and how many characters all of them may have.
    static let most = 3, room = 600

    /// How well it fits a request, or nil when it does not. `now` is where the person is.
    func fit(_ request: Words.Bag, _ now: Place?) -> Double? {
        let here = place.map { p in now.map(p.same) == true || p.named(in: request) }
        if here == false { return nil }
        if own {
            let mine = Words.Bag(trigger ?? "\(text) \(about)"), words = mine.overlap(request)
            // A whole request that was corrected must be nearly the same one.
            if trigger != nil, here == nil, words < mine.overlap(mine) / 2 { return nil }
            // One that the person tied to an app or site counts there for everything.
            return here == true ? 11 + words : words >= 1 ? 10 + words : nil
        }
        if let place, let now, place.linux != now.linux { return nil }
        let mine = Words.Bag(about).meanings, common = mine.intersection(request.meanings).count, does = mine.intersection(Words.actions)
        // How to make a note does not help to find one.
        return common > 0 && (does.isEmpty || !does.isDisjoint(with: request.meanings)) ? Double(common) + Double(min(uses, 5)) / 10 : nil
    }
    private static let triggerPatterns: [String] = LanguageConfig.all.flatMap(\.memory_trigger_wraps).compactMap { pair in
        guard pair.count == 2 else { return nil }
        let a = NSRegularExpression.escapedPattern(for: pair[0]), b = NSRegularExpression.escapedPattern(for: pair[1])
        return #"(?i)\b"# + a + #" (.+?),? "# + b + #"\b"#
    }
    /// In "when I say X, I mean Y", only X can be in a request.
    private var trigger: String? {
        for p in Self.triggerPatterns {
            if let x = text.match(p)?[1] { return "\(x) \(about)" }
        }
        return nil
    }
    var line: String { own ? "The user told you: \(text)" : text }
}

/// Axon's memories on this Mac. They are always encrypted, also where they belong and when they were used. Only their number and size can be seen.
///
/// There is no index in the file, because it would show the words. All are decrypted for each search, which takes a few milliseconds.
public final class MemoryStore: @unchecked Sendable {
    public static let shared = MemoryStore()
    private let folder: URL, keys: Keys, on: @Sendable () -> Bool, lock = NSLock()
    /// How many learned ones are kept.
    private let most: Int
    var file: URL { folder.appendingPathComponent("memories.sqlite") }
    init(_ folder: URL = Config.state.appendingPathComponent("memories"), most: Int = 500, keys: Keys = .shared, isOn: @escaping @Sendable () -> Bool = { Preference.memories.value != "0" }) {
        self.folder = folder; self.most = most; self.keys = keys; on = isOn
    }
    /// While this is false, nothing is kept and nothing is used.
    public var isOn: Bool { on() }

    /// What keeps Axon from its memories. Nil when nothing does.
    public var keyProblem: Keys.Problem? {
        do { _ = try key() } catch { return error as? Keys.Problem ?? .refused }
        return nil
    }
    /// macOS may ask the person for this. Makes the key the first time.
    public func unlock() throws { try keys.make() }
    /// Only after the person agreed: what was encrypted before stays unreadable, also recorded requests.
    public func startOver() throws { try keys.startOver() }
    private func key() throws -> SymmetricKey { try keys.key(for: "memories") }

    private func open<T>(create: Bool = false, _ work: (Database) throws -> T) throws -> T? {
        try lock.withLock {
            if create {
                var f = folder, out = URLResourceValues()
                try FileManager.default.createDirectory(at: f, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                out.isExcludedFromBackup = true
                try f.setResourceValues(out)
            } else if !FileManager.default.fileExists(atPath: file.path) {
                return nil
            }
            let db = try Database(file, "Axon's memories")
            guard !create || chmod(file.path, 0o600) == 0 else { throw AxonError("Axon's memories could not be protected.") }
            try db.run("PRAGMA auto_vacuum = FULL") // only counts before the first table
            try db.run("CREATE TABLE IF NOT EXISTS memory (id TEXT PRIMARY KEY, key BLOB NOT NULL, data BLOB NOT NULL) WITHOUT ROWID")
            return try work(db)
        }
    }
    private func read(_ db: Database, _ axon: SymmetricKey) throws -> (all: [Memory], unreadable: Int) {
        var all: [Memory] = [], bad = 0
        try db.run("SELECT id, key, data FROM memory") { r in
            let id = r.text(0)
            if let l = try? RequestLock(id, r.data(1), axon), let d = try? l.open(r.data(2), "memory"), let m = try? JSONDecoder().decode(Memory.self, from: d), m.id == id {
                all.append(m)
            } else {
                bad += 1
            }
        }
        return (all, bad)
    }
    private func write(_ m: Memory, _ db: Database, _ axon: SymmetricKey) throws {
        let l = try RequestLock(new: m.id, axon)
        try db.run("INSERT OR REPLACE INTO memory VALUES (?, ?, ?)", m.id, l.locked, try l.seal(JSONEncoder().encode(m), "memory"))
    }

    /// The person's own first, then the ones used last. `unreadable` are those for which the key is gone.
    public func list() throws -> (all: [Memory], unreadable: Int) {
        guard FileManager.default.fileExists(atPath: file.path) else { return ([], 0) }
        let k = try key()
        guard var r = try open({ try read($0, k) }) else { return ([], 0) }
        r.all.sort { ($0.own ? 1 : 0, $0.used ?? $0.created) > ($1.own ? 1 : 0, $1.used ?? $1.created) }
        return r
    }
    /// Keeps a memory, or changes the one with the same id. Throws when it has a password in it.
    public func save(_ m: Memory) throws {
        guard isOn else { throw AxonError("Memories are switched off in Axon's settings.") }
        var m = m
        m.text = m.text.replacing(#"\s+"#, with: " ").trimmed
        guard !m.text.isEmpty else { throw AxonError("There is nothing to remember.") }
        guard m.text.count <= Memory.longest else { throw AxonError("A memory can have \(Memory.longest) characters at most.") }
        guard Recorder.masked(m.text) == m.text, Recorder.masked(m.about) == m.about else { throw AxonError("Axon does not keep passwords or keys in its memories.") }
        let k = try key()
        _ = try open(create: true) { db in
            try db.run("BEGIN IMMEDIATE")
            if !m.own {
                // What Axon learned about the same thing before is replaced.
                let old = try read(db, k).all.filter { !$0.own }
                for o in old where o.id != m.id && o.about == m.about && o.place == m.place {
                    if o.text == m.text { m.uses = o.uses; m.created = o.created }
                    try db.run("DELETE FROM memory WHERE id = ?", o.id)
                }
                for o in old.filter({ $0.id != m.id }).sorted(by: { $0.used ?? $0.created > $1.used ?? $1.created }).dropFirst(most - 1) { try db.run("DELETE FROM memory WHERE id = ?", o.id) }
            }
            try write(m, db, k)
            try db.run("COMMIT")
        }
    }
    public func delete(_ id: String) throws { _ = try open { try $0.run("DELETE FROM memory WHERE id = ?", id) } }
    public func deleteAll() throws {
        do { _ = try open { try $0.run("DELETE FROM memory") } } catch let e as Database.Failure where e.damaged {
            try lock.withLock { try FileManager.default.removeItem(at: file) }
        }
    }

    /// The few memories that fit a request, best first, and none when nothing fits. Without the key there are none either.
    /// `room` is how many characters are left for them.
    func find(_ request: String, at now: Memory.Place?, room: Int = Memory.room, most: Int = Memory.most, except given: Set<String> = []) -> [Memory] {
        guard isOn, FileManager.default.fileExists(atPath: file.path), let k = try? key(), let all = try? open({ try read($0, k).all }) else { return [] }
        return Self.choose(all.filter { !given.contains($0.id) }, request, now, room, most)
    }
    static func choose(_ all: [Memory], _ request: String, _ now: Memory.Place?, _ room: Int, _ most: Int) -> [Memory] {
        let bag = Words.Bag(request)
        var left = room, out: [Memory] = []
        let fitting = all.compactMap { m in m.fit(bag, now).map { (m, $0) } }.sorted { ($0.1, $0.0.created) > ($1.1, $1.0.created) }
        for (m, _) in fitting where out.count < most && m.line.count <= left {
            out.append(m); left -= m.line.count
        }
        return out
    }
    /// Notes whether memories helped. A learned one that failed twice in a row goes, and one of the person's own never does.
    func used(_ ids: Set<String>, helped: Bool) throws {
        guard isOn, !ids.isEmpty else { return }
        let k = try key()
        _ = try open { db in
            try db.run("BEGIN IMMEDIATE")
            for var m in try read(db, k).all where ids.contains(m.id) {
                m.failed = helped ? 0 : m.failed + 1
                if helped { m.uses += 1; m.used = Date() }
                if !m.own, m.failed > 1 { try db.run("DELETE FROM memory WHERE id = ?", m.id) } else { try write(m, db, k) }
            }
            try db.run("COMMIT")
        }
    }
}
