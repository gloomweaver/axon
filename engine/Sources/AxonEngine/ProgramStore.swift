import CryptoKit
import Foundation

/// A program that did its task, kept for a while for the next task of the same kind.
struct SavedProgram: Equatable {
    let id: String
    var goal: String, app: String, code: String
}

/// What the person sees of a saved program.
public struct ProgramInfo: Identifiable, Equatable, Sendable {
    public enum State: Equatable, Sendable {
        case ready
        /// Its file is not what Axon saved, so it does not run until the person took the change over.
        case changed
        /// Axon did not save this file.
        case added
    }
    public let id: String, goal: String, app: String, state: State
    public let created: Date, used: Date, times: Int, successes: Int, failures: Int
    public let keep: Keep
    /// Nil when it is kept.
    public let expires: Date?
    /// A copy for editing exists.
    public let hasDraft: Bool
}
public enum Keep: Codable, Hashable, Sendable { case standard, days(Double), forever }

/// Saved programs are files that can be read by hand: a first line that says what the program is for, then the code.
/// A list beside them says what Axon saved. It is sealed with Axon's key, and a program runs only when its file is still the same.
/// Without the key no program is saved or used again.
public final class ProgramStore: @unchecked Sendable {
    struct Entry: Codable {
        var text: String, created: Date, used: Date, times = 0, successes = 0, failures = 0, keep = Keep.standard
    }
    /// `days` is nil until the person chose a time.
    struct List: Codable { var days: Double?, programs: [String: Entry] = [:] }

    /// Two stores may use one folder.
    private static let lock = NSLock()
    private let folder: URL, keys: Keys, days: Double, most: Int, now: @Sendable () -> Date
    private var index: URL { folder.appendingPathComponent("list") }
    private var drafts: URL { folder.appendingPathComponent("drafts") }

    public convenience init() { self.init(Config.state.appendingPathComponent("programs"), keys: .shared, days: Config.programDays) }
    init(_ folder: URL, keys: Keys, days: Double = 7, most: Int = 30, now: @escaping @Sendable () -> Date = { Date() }) {
        self.folder = folder; self.keys = keys; self.days = days; self.most = most; self.now = now
    }

    // MARK: For the agent

    /// The programs for one app that are still as Axon saved them, the last used first.
    func all(for app: String) -> [SavedProgram] {
        let saved = try? open { list in list.programs.filter { self.file($0.key) == $0.value.text }.sorted { $0.value.used > $1.value.used } }
        return (saved ?? []).compactMap { Self.program($0.key, $0.value.text) }.filter { $0.app == app }
    }
    /// Notes how a use of it went. One that no longer works goes, unless the person keeps it.
    func note(_ p: SavedProgram, worked: Bool) {
        try? open { list in
            guard var e = list.programs[p.id] else { return }
            e.used = self.now(); e.times += 1
            if worked { e.successes += 1 } else { e.failures += 1 }
            list.programs[p.id] = e
            if !worked, e.keep != .forever { self.drop(p.id, &list) }
        }
    }
    /// Takes the place of `old`, the program that this one was made from. The person's own wish for how long to keep it stays.
    func save(_ code: String, goal: String, app: String, instead old: SavedProgram? = nil) throws {
        try open { list in
            let words = goal.lowercased().split { !$0.isLetter && !$0.isNumber }.prefix(6).joined(separator: "-").prefix(60)
            let id = old?.id ?? "\(words)-\(UUID().uuidString.prefix(8).lowercased()).js", text = "// \(json(["goal": old?.goal ?? goal, "app": app]))\n\(code)\n"
            if let old, let e = list.programs[old.id], self.file(old.id) != e.text { throw AxonError("The saved program was changed from outside.") }
            var e = list.programs[id] ?? Entry(text: text, created: self.now(), used: self.now())
            e.text = text; e.used = self.now()
            try self.write(text, id)
            list.programs[id] = e
        }
    }

    // MARK: For the settings window. Only a click of the person may lead to these: they are no tools of the agent.

    /// Reads a few small files. Throws a `Keys.Problem` while nothing can be saved.
    public func list() throws -> [ProgramInfo] {
        try open { list in
            var all = list.programs.map { id, e in
                let p = Self.program(id, e.text)
                return ProgramInfo(
                    id: id, goal: p?.goal ?? "", app: p?.app ?? "", state: self.file(id) == e.text ? .ready : .changed, created: e.created, used: e.used, times: e.times, successes: e.successes, failures: e.failures,
                    keep: e.keep, expires: self.end(e, list.days ?? self.days), hasDraft: self.draftText(id) != nil)
            }
            for id in self.files() where list.programs[id] == nil {
                let p = Self.program(id, self.file(id) ?? ""), t = (try? self.at(id).resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                all.append(ProgramInfo(id: id, goal: p?.goal ?? "", app: p?.app ?? "", state: .added, created: t, used: t, times: 0, successes: 0, failures: 0, keep: .forever, expires: nil, hasDraft: false))
            }
            return all.sorted { ($0.used, $0.id) > ($1.used, $1.id) }
        }
    }
    /// Gets the key, for which macOS may ask. The first time, it is made.
    public func unlock() throws { try keys.make() }
    /// Makes a new key. Every program then counts as added from outside.
    public func startOver() throws { try keys.startOver() }
    /// The whole text as Axon saved it, or of a file that was added.
    public func text(_ id: String) throws -> String {
        try open { list in
            guard let t = list.programs[id]?.text ?? (self.files().contains(id) ? self.file(id) : nil) else { throw Self.unknown }
            return t
        }
    }
    public func defaultDays() throws -> Double { try open { $0.days ?? self.days } }
    public func setDefaultDays(_ d: Double) throws {
        guard d.isFinite, d > 0 else { throw AxonError("Programs must be kept for longer than that.") }
        try open { $0.days = d }
    }
    public func setKeep(_ id: String, _ keep: Keep) throws {
        if case .days(let d) = keep, !(d.isFinite && d > 0) { throw AxonError("The program must be kept for longer than that.") }
        try open { list in
            guard list.programs[id] != nil else { throw Self.unknown }
            list.programs[id]!.keep = keep
        }
    }
    public func delete(_ id: String) throws {
        try open { list in
            guard list.programs[id] != nil || self.files().contains(id) else { throw Self.unknown }
            self.drop(id, &list)
        }
    }
    /// A copy to edit. The program itself stays as it is until `approve`.
    public func draft(_ id: String) throws -> URL {
        try open { list in
            guard let e = list.programs[id], self.file(id) == e.text else { throw AxonError("Look at the change from outside first.") }
            let copy = self.drafts.appendingPathComponent(id)
            if self.draftText(id) == nil {
                try Self.make(self.drafts)
                try Self.put(e.text, copy)
            }
            return copy
        }
    }
    /// Writes a new draft version of a ready program, keeping its original header line. The live program stays untouched until `approve`.
    public func saveDraft(_ id: String, code: String) throws {
        try open { list in
            guard let e = list.programs[id], self.file(id) == e.text else { throw AxonError("Look at the change from outside first.") }
            guard let nl = e.text.firstIndex(of: "\n") else { throw Self.unknown }
            let header = e.text[..<nl]
            let text = "\(header)\n\(code.trimmed)\n"
            guard Self.program(id, text) != nil else { throw AxonError("The optimized program was empty.") }
            try Self.make(self.drafts)
            try Self.put(text, self.drafts.appendingPathComponent(id))
        }
    }
    /// What `approve` would replace, and with what: the draft, or the file as it was changed or added from outside. Nil when nothing differs.
    public func change(_ id: String) throws -> (old: String, new: String)? {
        try open { list in
            guard list.programs[id] != nil || self.files().contains(id) else { throw Self.unknown }
            let old = list.programs[id]?.text ?? ""
            if let new = self.file(id), new != old { return (old, new) }
            if !old.isEmpty, self.file(id) == nil { return (old, "") }
            return self.draftText(id).flatMap { $0 == old ? nil : (old, $0) }
        }
    }
    /// Takes over exactly the text that the person saw, whatever the file or the draft says by now.
    public func approve(_ id: String, _ text: String) throws {
        try open { list in
            guard list.programs[id] != nil || self.files().contains(id) else { throw Self.unknown }
            guard Self.program(id, text) != nil else { throw AxonError("The first line must stay a comment that says what the program is for and in which app it runs, and code must follow.") }
            var e = list.programs[id] ?? Entry(text: text, created: self.now(), used: self.now())
            e.text = text; e.used = self.now()
            try self.write(text, id)
            list.programs[id] = e
            try? FileManager.default.removeItem(at: self.drafts.appendingPathComponent(id))
        }
    }
    /// Drops the change: a changed file gets back what Axon saved, an added one goes, and so does a draft.
    public func discard(_ id: String) throws {
        try open { list in
            if let e = list.programs[id] {
                if self.file(id) != e.text { try self.write(e.text, id) } else { try? FileManager.default.removeItem(at: self.drafts.appendingPathComponent(id)) }
            } else if self.files().contains(id) { self.drop(id, &list) } else { throw Self.unknown }
        }
    }

    // MARK: Files

    private static let unknown = AxonError("There is no such program.")

    /// Opens the list, and seals it again when `work` changed it. A list with a wrong seal counts as none, so that every file is then one that was added.
    private func open<T>(_ work: (inout List) throws -> T) throws -> T {
        try Self.lock.withLock {
            let key = try keys.key(for: "programs"), sealed = try? Data(contentsOf: index)
            var list = List()
            if let sealed, sealed.count > 32, HMAC<SHA256>.isValidAuthenticationCode(sealed.prefix(32), authenticating: sealed.dropFirst(32), using: key) { list = try JSONDecoder().decode(List.self, from: Data(sealed.dropFirst(32))) }
            tidy(&list)
            let out = try work(&list)
            tidy(&list)
            let coder = JSONEncoder()
            coder.outputFormatting = .sortedKeys
            let body = try coder.encode(list)
            if body != sealed?.dropFirst(32) || list.programs.isEmpty != (sealed == nil) {
                try Self.make(folder)
                try (Data(HMAC<SHA256>.authenticationCode(for: body, using: key)) + body).write(to: index, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: index.path)
            }
            return out
        }
    }
    /// Deletes what was not used for too long, and the oldest when there are too many.
    private func tidy(_ list: inout List) {
        for (id, e) in list.programs { if let end = end(e, list.days ?? days), end <= now() { drop(id, &list) } }
        let some = list.programs.filter { $0.value.keep != .forever }.sorted { $0.value.used > $1.value.used }
        for (id, _) in some.dropFirst(most) { drop(id, &list) }
    }
    private func end(_ e: Entry, _ standard: Double) -> Date? {
        switch e.keep {
        case .forever: nil
        case .days(let d): e.used.addingTimeInterval(d * 86_400)
        case .standard: e.used.addingTimeInterval(standard * 86_400)
        }
    }
    private func drop(_ id: String, _ list: inout List) {
        list.programs[id] = nil
        try? FileManager.default.removeItem(at: at(id))
        try? FileManager.default.removeItem(at: drafts.appendingPathComponent(id))
    }
    private func at(_ id: String) -> URL { folder.appendingPathComponent(id) }
    private func files() -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasSuffix(".js") } }
    private func file(_ id: String) -> String? { Self.read(at(id)) }
    private func draftText(_ id: String) -> String? { Self.read(drafts.appendingPathComponent(id)) }
    private func write(_ text: String, _ id: String) throws {
        try Self.make(folder)
        try Self.put(text, at(id))
    }
    /// Only a plain file of a sensible size: a link could lead to any other file, and a pipe would never end.
    private static func read(_ f: URL) -> String? {
        guard let a = try? FileManager.default.attributesOfItem(atPath: f.path), a[.type] as? FileAttributeType == .typeRegular, (a[.size] as? Int ?? .max) < 1_000_000 else { return nil }
        return try? String(contentsOf: f, encoding: .utf8)
    }
    private static func put(_ text: String, _ f: URL) throws {
        try Data(text.utf8).write(to: f, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: f.path)
    }
    private static func make(_ d: URL) throws { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
    private static func program(_ id: String, _ text: String) -> SavedProgram? {
        guard text.hasPrefix("// "), let nl = text.firstIndex(of: "\n"), let about = (try? JSONSerialization.jsonObject(with: Data(text.dropFirst(3)[..<nl].utf8))) as? JSON, let goal = about["goal"] as? String, let app = about["app"] as? String else { return nil }
        let code = String(text[text.index(after: nl)...])
        return code.trimmed.isEmpty ? nil : SavedProgram(id: id, goal: goal, app: app, code: code)
    }
}
