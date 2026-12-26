import Foundation
import SQLite3

/// The recorded requests on this Mac, in a database that only the person can read.
///
/// What is deleted is really gone from the file: SQLite overwrites it with zeros and gives the space back. There is no
/// write-ahead log, and the journal, which holds old content while something is written, is gone right after.
public final class TraceStore: @unchecked Sendable {
    public static let shared = TraceStore()
    public let folder: URL
    let isOn: @Sendable () -> Bool
    /// The requests that have ended but are not written yet.
    let saving = DispatchGroup()
    private let limits: @Sendable () -> (days: Double, bytes: Int), lock = NSLock()
    var file: URL { folder.appendingPathComponent("requests.sqlite") }
    init(
        _ folder: URL = Config.state.appendingPathComponent("traces"), days: Double? = nil, bytes: Int? = nil,
        isOn: @escaping @Sendable () -> Bool = { Preference.trace.value != "0" }
    ) {
        self.folder = folder; self.isOn = isOn
        limits = { (days ?? Double(Self.days) ?? 14, bytes ?? (Int(Self.megabytes) ?? 1000) * 1_000_000) }
    }

    /// How long and how much is kept.
    public static var days: String { Preference.traceDays.value ?? "14" }
    public static var megabytes: String { Preference.traceSize.value ?? "1000" }
    /// The space that the records take now.
    public var used: Int { (try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? Int ?? 0 }
    /// Waits until every request that has ended is written.
    func flush() async { await withCheckedContinuation { k in saving.notify(queue: .global()) { k.resume() } } }

    /// Goes up when a table is added.
    private static let version = 2

    /// Opens the database for one piece of work, so the app and the command line tool can share it. Nil when there is none yet.
    private func open<T>(create: Bool = false, _ work: (Database) throws -> T) throws -> T? {
        try lock.withLock {
            if create { try prepare() } else if !FileManager.default.fileExists(atPath: file.path) { return nil }
            let db = try Database(file)
            if create, chmod(file.path, 0o600) != 0 { throw AxonError("The recorded requests could not be protected.") }
            var version = 0
            try db.run("PRAGMA user_version") { version = Int($0.number(0) ?? 0) }
            if !create, version == 0 { return nil } // another program is just making it
            if version < Self.version {
                try db.run("PRAGMA auto_vacuum = FULL") // only counts before the first table
                try db.run("BEGIN IMMEDIATE")
                // `key` is for encrypted requests. It is empty when title and text can be read as they are.
                try db.run("CREATE TABLE IF NOT EXISTS request (id TEXT PRIMARY KEY, bytes INTEGER NOT NULL, key BLOB) WITHOUT ROWID")
                try db.run(
                    """
                    CREATE TABLE IF NOT EXISTS step (request TEXT NOT NULL REFERENCES request ON DELETE CASCADE, n INTEGER NOT NULL,
                    kind TEXT NOT NULL, title TEXT NOT NULL, text TEXT NOT NULL, at REAL NOT NULL, took REAL, PRIMARY KEY (request, n))
                    """)
                // Sounds, pictures and films. In the database rather than next to it, so that they are deleted with their request and overwritten.
                try db.run(
                    """
                    CREATE TABLE IF NOT EXISTS media (request TEXT NOT NULL REFERENCES request ON DELETE CASCADE, n INTEGER NOT NULL,
                    type TEXT NOT NULL, data BLOB NOT NULL, PRIMARY KEY (request, n))
                    """)
                try db.run("PRAGMA user_version = \(Self.version)")
                try db.run("COMMIT")
            }
            return try work(db)
        }
    }
    private func prepare() throws {
        var f = folder, out = URLResourceValues()
        try FileManager.default.createDirectory(at: f, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard chmod(f.path, 0o700) == 0 else { throw AxonError("The recorded requests could not be protected.") }
        out.isExcludedFromBackup = true
        try f.setResourceValues(out)
    }

    func save(_ steps: [Trace.Step], _ start: Date, _ media: [Int: Media] = [:]) throws {
        guard !steps.isEmpty else { return }
        let id = "\(Int(start.timeIntervalSince1970 * 1000))-\(UUID().uuidString.prefix(6))"
        try open(create: true) { db in
            try db.run("BEGIN IMMEDIATE")
            try db.run("INSERT INTO request (id, bytes) VALUES (?, ?)", id, steps.reduce(media.values.reduce(0) { $0 + $1.data.count }) { $0 + $1.title.utf8.count + $1.text.utf8.count })
            for (n, s) in steps.enumerated() { try db.run("INSERT INTO step VALUES (?, ?, ?, ?, ?, ?, ?)", id, n, s.kind.rawValue, s.title, s.text, s.at, s.took) }
            for (n, m) in media { try db.run("INSERT INTO media VALUES (?, ?, ?, ?)", id, n, m.kind.rawValue, m.data) }
            try prune(db)
            try db.run("COMMIT")
        }
    }
    private static let columns = "kind, title, text, at, took"
    private static func step(_ r: Database.Row, _ i: Int32 = 0) -> Trace.Step {
        .init(kind: .init(rawValue: r.text(i)) ?? .result, title: r.text(i + 1), text: r.text(i + 2), at: r.number(i + 3) ?? 0, took: r.number(i + 4))
    }

    /// The first and the last step of each request, which is enough for a list. Newest first.
    public func list() throws -> [Trace] {
        try open { db in
            var all: [Trace] = []
            try db.run(
                """
                SELECT request, \(Self.columns) FROM step s WHERE n = 0 OR n = (SELECT max(n) FROM step WHERE request = s.request)
                ORDER BY request DESC, n
                """
            ) { r in
                let id = r.text(0), s = Self.step(r, 1)
                if all.last?.id == id { all[all.count - 1] = Trace(id: id, steps: all.last!.steps + [s]) } else { all.append(Trace(id: id, steps: [s])) }
            }
            return all
        } ?? []
    }
    public func load(_ id: String) throws -> Trace? {
        try open { db in
            var steps: [Trace.Step] = []
            try db.run("SELECT \(Self.columns) FROM step WHERE request = ? ORDER BY n", id) { steps.append(Self.step($0)) }
            var media: [Int: Media] = [:]
            try db.run("SELECT n, type, data FROM media WHERE request = ?", id) { r in
                if let k = Media.Kind(rawValue: r.text(1)) { media[Int(r.number(0) ?? 0)] = Media(kind: k, data: r.data(2)) }
            }
            return steps.isEmpty ? nil : Trace(id: id, steps: steps, media: media)
        } ?? nil
    }
    public func delete(_ id: String) throws { _ = try open { try $0.run("DELETE FROM request WHERE id = ?", id) } }
    /// A request that is running now is still recorded when it ends.
    public func deleteAll() throws {
        do { _ = try open { try $0.run("DELETE FROM request") } } catch let e as Database.Failure where e.damaged {
            try lock.withLock { try FileManager.default.removeItem(at: file) }
        }
    }
    /// Deletes what is too old, and the oldest ones when all together are too large.
    public func prune() throws { _ = try open(prune) }
    private func prune(_ db: Database) throws {
        let (days, bytes) = limits(), oldest = "\(Int((Date().timeIntervalSince1970 - days * 86400) * 1000))"
        try db.run("DELETE FROM request WHERE id < ? OR id IN (SELECT id FROM (SELECT id, sum(bytes) OVER (ORDER BY id DESC) AS all_newer FROM request) WHERE all_newer > ?)", oldest, bytes)
    }
}

/// The little of SQLite that Axon needs. It comes with macOS.
final class Database {
    struct Failure: LocalizedError {
        let code: Int32, errorDescription: String?
        var damaged: Bool { [SQLITE_CORRUPT, SQLITE_NOTADB].contains(code & 0xFF) }
    }
    struct Row {
        fileprivate let s: OpaquePointer
        func text(_ i: Int32) -> String { sqlite3_column_text(s, i).map { String(decoding: UnsafeBufferPointer(start: $0, count: Int(sqlite3_column_bytes(s, i))), as: UTF8.self) } ?? "" }
        func data(_ i: Int32) -> Data { sqlite3_column_blob(s, i).map { Data(bytes: $0, count: Int(sqlite3_column_bytes(s, i))) } ?? Data() }
        func number(_ i: Int32) -> Double? { sqlite3_column_type(s, i) == SQLITE_NULL ? nil : sqlite3_column_double(s, i) }
    }
    private var db: OpaquePointer?

    init(_ file: URL) throws {
        try check(sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil))
        sqlite3_busy_timeout(db, 3000)
        for p in ["secure_delete = ON", "foreign_keys = ON", "journal_mode = DELETE", "temp_store = MEMORY"] { try run("PRAGMA \(p)") }
    }
    deinit { sqlite3_close(db) }

    private func check(_ code: Int32) throws {
        guard code == SQLITE_OK || code == SQLITE_ROW || code == SQLITE_DONE else { throw Failure(code: code, errorDescription: "The recorded requests: \(String(cString: sqlite3_errmsg(db))).") }
    }
    func run(_ sql: String, _ values: Any?..., row: (Row) -> Void = { _ in }) throws {
        var s: OpaquePointer?
        try check(sqlite3_prepare_v2(db, sql, -1, &s, nil))
        defer { sqlite3_finalize(s) }
        let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (i, v) in zip(Int32(1)..., values) {
            switch v {
            case let v as String: try check(sqlite3_bind_text(s, i, v, Int32(v.utf8.count), copy))
            case let v as Data: try check(v.withUnsafeBytes { sqlite3_bind_blob(s, i, $0.baseAddress, Int32(v.count), copy) })
            case let v as Int: try check(sqlite3_bind_int64(s, i, Int64(v)))
            case let v as Double: try check(sqlite3_bind_double(s, i, v))
            default: try check(sqlite3_bind_null(s, i))
            }
        }
        while true {
            let code = sqlite3_step(s)
            try check(code)
            if code == SQLITE_DONE { return }
            row(Row(s: s!))
        }
    }
}
