import AxonDaemonCore
import Foundation

/// A task the person showed once. It is replayed step by step without the model.
///
/// Names and typed text can hold parts that vary. `*` in a name stands for any text, `{date:d MMM}` is the day of
/// the replay, and `{file name}` in typed text is asked for each time. `{{` and `}}` are plain braces.
public struct Skill: Codable, Equatable, Sendable {
    public var version = 1
    public var name: String, recorded: Date, language: String, steps: [SkillStep]
    public init(name: String, recorded: Date = Date(), language: String = "en", steps: [SkillStep]) {
        self.name = name; self.recorded = recorded; self.language = language; self.steps = steps
    }

    // MARK: Parts that vary

    static let formats = [
        "yyyy-MM-dd", "yyyy_MM_dd", "yyyy.MM.dd", "yyyyMMdd", "dd.MM.yyyy", "dd-MM-yyyy", "dd/MM/yyyy", "MM/dd/yyyy", "MM-dd-yyyy", "M/d/yyyy", "d MMMM yyyy", "MMMM d, yyyy", "d MMM yyyy",
        "MMM d, yyyy", "dd.MM.yy", "MM/dd/yy", "d MMMM", "MMMM d", "d MMM", "MMM d",
    ]
    private static func format(_ f: String, _ d: Date, _ language: String) -> String {
        let o = DateFormatter()
        o.locale = Locale(identifier: language); o.dateFormat = f
        return o.string(from: d)
    }
    private static func escape(_ s: String) -> String { s.replacingOccurrences(of: "{", with: "{{").replacingOccurrences(of: "}", with: "}}") }

    /// Replaces the date of the recording with the date of the replay.
    static func generalize(_ s: String, on day: Date, _ language: String) -> String {
        var s = escape(s)
        for f in formats {
            let pattern = #"(?<![\p{L}\d])"# + NSRegularExpression.escapedPattern(for: format(f, day, language)) + #"(?![\p{L}\d])"#
            if s.has(pattern) { s = s.replacing(pattern, with: "{date:\(f)}") }
        }
        return s
    }
    /// Counters and document names in a window title differ from day to day, and the text of a question often quotes a name.
    static func loosen(_ w: SkillStep.Window, on day: Date, _ language: String) -> SkillStep.Window {
        var w = w
        w.title = generalize(w.title, on: day, language)
        if let doc = w.document.map({ generalize($0, on: day, language) }), !doc.contains("{date:") {
            // Some apps leave the extension out.
            for name in [doc, (doc as NSString).deletingPathExtension] where !name.isEmpty { w.title = w.title.replacingOccurrences(of: name, with: "*") }
        }
        w.document = nil
        w.title = w.title.replacing(#"\(\d+\)"#, with: "(*)")
        w.says = w.says.map { generalize($0, on: day, language).replacing(#"[“"«„'‘][^“”"«»„'‘’]+[”"»“'’]"#, with: "*").replacing(#"\d+"#, with: "*") }
        return w
    }
    /// Makes a skill from what the recorder saw.
    static func make(_ name: String, _ steps: [SkillStep], language: String, at now: Date = Date()) -> Skill {
        func g(_ s: String) -> String { generalize(s, on: now, language) }
        return Skill(
            name: name, recorded: now, language: language,
            steps: steps.map { s in
                var s = s
                s.window = s.window.map { loosen($0, on: now, language) }
                s.label = s.label.map(g); s.inside = s.inside?.map(g); s.path = s.path?.map(g)
                if s.kind == .type || s.kind == .keys { s.text = s.text.map(g) }
                return s
            })
    }

    private static let blank = #"\{\{|\}\}|\{([^{}]+)\}"#
    /// Fills in dates and values. A blank without a value stays as it is.
    static func fill(_ s: String, _ values: [String: String], on day: Date, _ language: String) -> String {
        var out = "", rest = s[...]
        while let r = rest.range(of: blank, options: .regularExpression) {
            out += rest[..<r.lowerBound]
            let m = String(rest[r])
            switch m {
            case "{{": out += "{"
            case "}}": out += "}"
            default:
                let key = String(m.dropFirst().dropLast())
                out += key.hasPrefix("date:") ? format(String(key.dropFirst(5)), day, language) : values[key] ?? m
            }
            rest = rest[r.upperBound...]
        }
        return out + rest
    }
    /// What has to be asked before the skill can run, in order.
    public var blanks: [String] {
        var out: [String] = []
        for s in steps where s.kind == .type || s.kind == .keys {
            var rest = (s.text ?? "")[...]
            while let r = rest.range(of: Self.blank, options: .regularExpression) {
                let key = String(rest[r].dropFirst().dropLast())
                if key.count > 1, !key.hasPrefix("date:"), !out.contains(key) { out.append(key) }
                rest = rest[r.upperBound...]
            }
        }
        return out
    }
    func filled(_ s: SkillStep, _ values: [String: String], on day: Date) -> SkillStep {
        func f(_ t: String) -> String { Self.fill(t, values, on: day, language) }
        var s = s
        s.window = s.window.map { .init(kind: $0.kind, title: f($0.title), says: $0.says.map(f)) }
        s.label = s.label.map(f); s.inside = s.inside?.map(f); s.path = s.path?.map(f)
        if s.kind == .type || s.kind == .keys { s.text = s.text.map(f) }
        return s
    }
}

extension SkillStep {
    /// The step in words, for the person and for the model.
    public var summary: String {
        let place = label.map { $0.isEmpty ? "the \(role ?? "element")" : "“\($0)”" } ?? app.name
        switch kind {
        case .click: return state.map { "Switch \(place) \($0)" } ?? "\(double == true ? "Double-click" : "Click") \(place)"
        case .menu: return "Choose \((path ?? []).joined(separator: " > "))\(role == nil ? "" : " in \(place)")"
        case .type: return "Type “\(text ?? "")” into \(place)"
        case .keys: return "Type “\(text ?? "")”"
        case .hotkey: return "Press \(keys ?? "")"
        case .password: return "Wait for you to type the password in \(place). It was not recorded."
        case .other: return "\(text ?? "") Axon cannot repeat this, so the model takes over here."
        }
    }
}

/// Skills are JSON files that only this user can read.
public struct SkillStore {
    let folder: URL
    public init(_ folder: URL = Config.state.appendingPathComponent("skills")) { self.folder = folder }

    static func words(_ s: String) -> [String] {
        let skip: Set<String> = ["a", "an", "the", "my", "our", "please", "how", "i", "to", "can", "could", "you", "run", "do", "skill", "now"]
        let all = s.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        let kept = all.filter { !skip.contains($0) }
        return (kept.isEmpty ? all : kept).map { $0.count > 3 && $0.hasSuffix("s") ? String($0.dropLast()) : $0 }
    }
    private func file(_ name: String) -> URL { folder.appendingPathComponent(Self.words(name).joined(separator: "-") + ".json") }

    public func all() -> [Skill] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return files.filter { $0.pathExtension == "json" }.compactMap { try? d.decode(Skill.self, from: Data(contentsOf: $0)) }.sorted { $0.name < $1.name }
    }
    /// Finds a skill by its spoken name. Small words and plurals do not matter, everything else must match.
    public func find(_ spoken: String) -> Skill? {
        let want = Self.words(spoken)
        return want.isEmpty ? nil : all().first { Self.words($0.name) == want }
    }
    func save(_ s: Skill) throws {
        guard !Self.words(s.name).isEmpty else { throw AxonError("The skill needs a name.") }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601; e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let f = file(s.name)
        try e.encode(s).write(to: f, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: f.path)
    }
    /// Moves the file to the Trash, so a misheard name costs nothing.
    func delete(_ name: String) throws { try FileManager.default.trashItem(at: file(name), resultingItemURL: nil) }
}

/// The spoken commands about skills. They never reach the model.
enum SkillCommand: Equatable {
    case learn(String)
    case list
    case forget(String)
    static func parse(_ text: String) -> SkillCommand? {
        let t = text.trimmed.replacing(#"[.!?,\s]+$"#, with: "")
        if let m = t.match(#"(?i)^(?:please )?(?:learn|remember|watch(?: me)?(?: and learn)?)(?: how)?(?: (?:i|we|to))\s+(.+)$"#) ?? t.match(#"(?i)^(?:please )?watch me\s+(.+)$"#) {
            return .learn(m[1]!)
        }
        if t.has(#"(?i)^(?:please )?learn(?: a)?(?: new)? skill$"#) { return .learn("") }
        if t.has(#"(?i)^(?:(?:list|show)(?: me)?(?: all)? (?:my|your|the) skills|what (?:skills do you (?:have|know)|have you learned))$"#) { return .list }
        if let m = t.match(#"(?i)^(?:please )?(?:forget (?:how (?:i|to) |the skill )|(?:delete|remove) the skill )(.+)$"#) { return .forget(m[1]!) }
        return nil
    }
    static func ends(_ t: String) -> Bool { t.has(#"(?i)^(?:(?:i'm |i am |that's |all )?(?:done|finished)|(?:stop|end|finish)(?: (?:recording|watching|learning))?|that's (?:it|all))\W*$"#) }
    static func saves(_ t: String) -> Bool { t.has(#"(?i)^(?:save|keep)(?: (?:it|this|that|the skill))?\W*$"#) }
    static func discards(_ t: String) -> Bool { t.has(#"(?i)^(?:discard|delete|forget|throw away)(?: (?:it|this|that))?\W*$"#) }
}

extension Engine {
    /// Answers a request about skills, or returns nil when it is about something else.
    func skillAnswer(_ task: String) async throws -> String? {
        if recording != nil {
            if SkillCommand.ends(task) { return try await finishRecording() }
            return "I am recording. Say \"Axon, done\" first."
        }
        if let d = draft {
            if SkillCommand.saves(task) { try save(d); return "Saved. Say \"Axon, \(d.name)\" to run it." }
            if SkillCommand.discards(task) { draft = nil; return "Discarded." }
        }
        switch SkillCommand.parse(task) {
        case .learn(let name): return try await startRecording(name)
        case .list:
            let all = skills.all()
            return all.isEmpty ? "I have no skills yet. Say \"Axon, learn how I\" and what you want to show." : "Skills: " + all.map(\.name).joined(separator: ", ")
        case .forget(let name):
            guard let s = skills.find(name) else { return "I have no skill named \"\(name)\"." }
            try skills.delete(s.name)
            return "Moved the skill \"\(s.name)\" to the Trash."
        case nil: return if let s = skills.find(task) { try await replay(s) } else { nil }
        }
    }

    public func save(_ s: Skill, replacing old: String? = nil) throws {
        try skills.save(s)
        if let old, SkillStore.words(old) != SkillStore.words(s.name) { try skills.delete(old) }
        draft = nil
    }
    public func discardDraft() { draft = nil }
    public func deleteSkill(_ name: String) { do { try skills.delete(name) } catch { fail(error) } }

    // MARK: Recording

    private func needsSkills(_ c: ToolClient) async throws {
        guard mode == .hostCurrent || mode == .vmMacOS else { throw AxonError("Skills work on this screen and in the macOS sandbox, not on \(mode.rawValue).") }
        guard try await c.listTools().contains(where: { $0.name == "record" }) else { throw AxonError("The sandbox has an older Axon in it. Run: axon vm init --force") }
    }
    private func startRecording(_ name: String) async throws -> String {
        let c = try await target()
        try await needsSkills(c)
        let r = try await c.call("record", ["action": "start", "private": Gates.sensitiveBundles])
        if r.isError { throw AxonError(r.text) }
        draft = nil
        recording = Recording(name: name.isEmpty ? "New skill" : name)
        recordingWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self, recording != nil, !Task.isCancelled else { return }
                guard let s = try? await c.call("record", ["action": "status"]).structured else { continue }
                recording?.steps = s["count"] as? Int ?? 0
                if s["recording"] as? Bool == false { log((try? await finishRecording()) ?? "The recording ended."); return }
            }
        }
        return "Recording. Do the steps now, then say \"Axon, done\"."
    }
    /// Stops watching. Nothing is saved until the person has seen the steps.
    @discardableResult
    public func finishRecording() async throws -> String {
        guard let now = recording else { return "Nothing is being recorded." }
        recording = nil
        recordingWatch?.cancel()
        let r = try await target().call("record", ["action": "stop"])
        if r.isError { throw AxonError(r.text) }
        let steps = (r.structured?["steps"] as? [Any] ?? []).compactMap(SkillStep.init(json:))
        guard !steps.isEmpty else { return "I saw no steps, so there is nothing to save." }
        let made = Skill.make(now.name, steps, language: r.structured?["language"] as? String ?? "en")
        guard let ask else {
            draft = made
            return "Recorded \(steps.count) steps. Check them, then save."
        }
        let list = made.steps.enumerated().map { "  \($0 + 1). \($1.summary)" }.joined(separator: "\n")
        guard try await ask("Save this skill as \"\(made.name)\"?\n\(list)\nTo change it later, edit \(skills.folder.path).") else { return "Discarded." }
        try save(made)
        return "Saved \"\(made.name)\"."
    }

    // MARK: Replay

    /// Runs the recorded steps without the model. Stops at the first one that does not fit the screen, and lets the model go on from there.
    func replay(_ skill: Skill) async throws -> String {
        let start = Date()
        var asked: TimeInterval = 0 // time spent waiting for the person
        func ask<T>(_ body: () async throws -> T) async throws -> T { let t = Date(); defer { asked += Date().timeIntervalSince(t) }; return try await body() }
        var values: [String: String] = [:]
        for b in skill.blanks {
            guard let v = try await ask({ try await askValue("\(skill.name): \(b)?") }) else { return "Stopped: \(b) is needed." }
            values[b] = v
        }
        let client = try await target()
        try await needsSkills(client)
        phase = .acting
        var done: [String] = [], pressed: [Element] = []
        for (i, recorded) in skill.steps.enumerated() {
            try Task.checkCancellation()
            let s = skill.filled(recorded, values, on: start)
            log("\(skill.name), step \(i + 1) of \(skill.steps.count): \(s.summary)")
            func handOver(_ why: String) async throws -> String {
                log("Step \(i + 1) did not fit: \(why)")
                return try await takeOver(skill.name, done: done, failed: s.summary, why: why, rest: skill.steps[(i + 1)...].map { skill.filled($0, values, on: start).summary }, pressed: pressed)
            }
            if s.kind == .other { return try await handOver("it could not be recorded.") }
            // As long as it took the person, and some more: an export may need a while before its window opens.
            let search: JSON = ["step": s.json, "language": skill.language, "timeout_s": min(60, max(5, 2 * (s.after ?? 0)))]
            var found = try await client.call("find_step", search)
            if found.isError { return try await handOver(found.text) }
            if s.kind == .password {
                guard try await ask({ try await confirm("Go on. First type the password in \(s.app.name) yourself") }) else { return "Stopped before the password." }
                done.append("The user typed a password in \(s.app.name)")
                continue
            }
            // The rules look at what is on the screen now, not at what was recorded.
            let e = Element(role: found.structured?["role"] as? String ?? "", label: found.structured?["label"] as? String ?? "")
            if let q = Gates.question(Self.action(s, mode, e)) {
                guard try await ask({ try await confirm(q) }) else { return "Stopped at step \(i + 1) of \(skill.steps.count), because you did not allow it." }
                found = try await client.call("find_step", search) // the screen may have changed meanwhile
                if found.isError { return try await handOver(found.text) }
                let now = Element(role: found.structured?["role"] as? String ?? "", label: found.structured?["label"] as? String ?? "")
                if now != e { return try await handOver("the screen changed while the question was open.") }
            }
            try Task.checkCancellation()
            let out = try await client.call("do_step", ["id": found.structured?["id"] ?? 0])
            if !out.isError || out.structured?["acted"] as? Bool == true {
                done.append(s.summary)
                if s.kind == .click || s.kind == .menu { pressed.append(Self.action(s, mode, e).element ?? e) }
            }
            if out.isError { return try await handOver(out.text) }
        }
        return String(format: "Done: \(skill.name), %d steps in %.1f seconds.", skill.steps.count, Date().timeIntervalSince(start) - asked)
    }

    /// The step as the model would have asked for it, so the same rules decide.
    static func action(_ s: SkillStep, _ mode: Mode, _ e: Element) -> Action {
        let app = AppRef(name: s.app.name, bundleID: s.app.bundle)
        switch s.kind {
        case .menu: return Action(mode: mode, tool: "click", app: app, element: Element(role: "MenuItem", label: s.path?.last ?? ""))
        case .type: return Action(mode: mode, tool: "type", args: ["text": s.text ?? ""], app: app, element: e)
        case .keys: return Action(mode: mode, tool: "type", args: ["text": s.text ?? ""], app: app)
        case .hotkey: return Action(mode: mode, tool: "hotkey", args: ["keys": s.keys ?? ""], app: app)
        case .click where CuaDesktop.texts.contains(e.role): return Action(mode: mode, tool: "type", args: ["text": ""], app: app, element: e) // only puts the cursor there
        default: return Action(mode: mode, tool: "click", app: app, element: e)
        }
    }
}
