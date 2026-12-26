import Foundation

/// A program that did its task, kept for a while for the next task of the same kind.
struct SavedProgram {
    let file: URL
    var goal: String, app: String, code: String
}

/// Saved programs are plain files that can be read and deleted by hand: a first line that says what the program is for, then the code.
public struct ProgramStore {
    public init() {}
    var folder = Config.state.appendingPathComponent("programs"), days = Config.programDays, most = 30

    /// The programs for one app, the last used first. Deletes those that were not used for too long.
    func all(for app: String) -> [SavedProgram] {
        let fm = FileManager.default
        let files = ((try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []).filter { $0.pathExtension == "js" }
            .map { ($0, (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast) }.sorted { $0.1 > $1.1 }
        var kept: [SavedProgram] = []
        for (i, (file, used)) in files.enumerated() {
            guard i < most, -used.timeIntervalSinceNow < days * 86_400, let text = try? String(contentsOf: file, encoding: .utf8), text.hasPrefix("// "), let nl = text.firstIndex(of: "\n"),
                let about = (try? JSONSerialization.jsonObject(with: Data(text[text.index(text.startIndex, offsetBy: 3)..<nl].utf8))) as? JSON
            else { try? fm.removeItem(at: file); continue }
            kept.append(SavedProgram(file: file, goal: about["goal"] as? String ?? "", app: about["app"] as? String ?? "", code: String(text[text.index(after: nl)...])))
        }
        return kept.filter { $0.app == app }
    }
    func used(_ p: SavedProgram) { try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: p.file.path) }
    func remove(_ p: SavedProgram) { try? FileManager.default.removeItem(at: p.file) }

    /// Takes the place of `old`, the program that this one was made from.
    func save(_ code: String, goal: String, app: String, instead old: SavedProgram? = nil) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let words = goal.lowercased().split { !$0.isLetter && !$0.isNumber }.prefix(6).joined(separator: "-")
        let file = old?.file ?? folder.appendingPathComponent("\(words)-\(UUID().uuidString.prefix(4).lowercased()).js")
        try Data("// \(json(["goal": old?.goal ?? goal, "app": app]))\n\(code)\n".utf8).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}
