import Foundation
import NaturalLanguage

/// A request that runs each time a sound is heard, without the wake word.
public struct SoundTrigger: Codable, Equatable, Sendable {
    /// The classifier's name for the sound, such as `finger_snapping`.
    public var sound: String, task: String
    /// False while it is switched off. It keeps its request.
    public var on = true
    public init(sound: String, task: String, on: Bool = true) { self.sound = sound; self.task = task; self.on = on }
    /// The sound in words.
    public var name: String { sound.replacingOccurrences(of: "_", with: " ") }
}

/// The triggers, in one file that only this user can read.
public final class TriggerStore {
    let file: URL
    public private(set) var all: [SoundTrigger]
    public init(_ file: URL = Config.state.appendingPathComponent("sounds.json")) {
        self.file = file
        all = (try? JSONDecoder().decode([SoundTrigger].self, from: Data(contentsOf: file))) ?? []
    }
    /// The sounds to listen for now.
    var active: Set<String> { Set(all.filter(\.on).map(\.sound)) }
    func write(_ new: [SoundTrigger]) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
        try e.encode(new).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        all = new
    }
}

/// Finds the sound that a person describes.
enum SoundName {
    /// How people say the common ones, loaded from `languages/<lang>.json` (`trigger_sounds`).
    private static let said: [String: String] = {
        var map: [String: String] = [:]
        for cfg in LanguageConfig.all {
            for (sound, phrases) in cfg.trigger_sounds {
                for phrase in phrases { map[words(phrase).joined(separator: " ")] = sound }
            }
        }
        return map
    }()
    enum Found: Equatable {
        case sound(String)
        /// Clearly a sound, but not one the classifier knows.
        case unknown(String)
        /// The person wants a number of sounds, which the classifier does not count.
        case counted(String)
    }

    private static func alt(_ key: KeyPath<LanguageConfig, [String]>) -> String {
        let unique = Array(Set(LanguageConfig.all.flatMap { $0[keyPath: key] })).sorted { $0.count > $1.count || ($0.count == $1.count && $0 < $1) }
        return unique.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|")
    }
    private static let filler: Set<String> = Set(LanguageConfig.all.flatMap(\.trigger_filler).map { $0.lowercased() })
    private static let lead: String = {
        let p = alt(\.trigger_lead)
        return p.isEmpty ? "(?!)" : #"(?i)^(?:(?:"# + p + #")\s+)+"#
    }()
    private static let hear: String = {
        let subj = alt(\.trigger_hear_subject), verb = alt(\.trigger_hear_verb)
        guard !verb.isEmpty else { return "(?!)" }
        let optSubj = subj.isEmpty ? "" : #"(?:(?:"# + subj + #")\s+)?"#
        return #"(?i)^"# + optSubj + #"(?:"# + verb + #")\s+(?!from\b|back\b|about\b|that\b|me say\b)(?:me\s+)?(.+)$"#
    }()
    private static let make = #"(?i)^(?:(?:i|someone|somebody)\s+makes?|there(?:'s| is))\s+(?:an?|the|some)\s+(.+?)\s+(?:sound|noise)$"#
    private static let times: String = {
        let p = alt(\.trigger_times)
        let extra = #"\d+ times"#
        return #"(?i)[\s,]+(?:"# + (p.isEmpty ? extra : p + "|" + extra) + ")$"
    }()

    static func words(_ s: String) -> [String] { s.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty } }
    private static func stem(_ w: String) -> String {
        var s = w
        for end in ["ing", "ed", "es", "s"] where s.count > end.count + 2 && s.hasSuffix(end) && !s.hasSuffix("ss") { s.removeLast(end.count); break }
        if s.count > 3, s.last == s.dropLast().last { s.removeLast() }
        if s.count > 3, s.last == "e" { s.removeLast() }
        return s
    }

    /// Reads the part between "if" and the request. Nil when it is not about a sound.
    static func find(_ condition: String) -> Found? {
        let all = condition.trimmed.trimmingCharacters(in: CharacterSet(charactersIn: " ,.!?")), once = all.replacing(times, with: "")
        // Without "hear" or "sound", only what a person clearly does or means as a sound counts: "if it rains" and "if I type" do not.
        let named = once.match(hear)?[1] ?? once.match(make)?[1]
        guard let found = common(named ?? once.replacing(lead, with: "")) ?? named.map({ label($0).map(Found.sound) ?? .unknown($0) }) else { return nil }
        if once != all, case .sound(let s) = found { return .counted(s) }
        return found
    }
    private static func common(_ phrase: String) -> Found? {
        let p = words(phrase).filter { !filler.contains($0) }.joined(separator: " ")
        // "in the door" and similar need their small words, so the phrase is tried with and without them.
        for t in [p, words(phrase).joined(separator: " ")] {
            if let hit = said[t], SoundWatch.known.contains(hit) { return .sound(hit) }
        }
        return nil
    }
    /// The classifier's sound with the same words, such as "a church bell".
    static func label(_ phrase: String) -> String? {
        let p = Set(words(phrase).filter { !filler.contains($0) }.map(stem))
        guard !p.isEmpty else { return nil }
        // All of the person's words have to be in the name. Of several names, the one that adds the least.
        let fits = SoundWatch.known.filter { p.isSubset(of: words($0).map(stem)) }
        return fits.min { ($0.count, $0) < ($1.count, $1) }
    }
    /// Sounds the classifier knows that come close to the words of one it does not know.
    static func near(_ phrase: String, _ n: Int = 3) -> [String] {
        let p = words(phrase).filter { !filler.contains($0) }, meaning = NLEmbedding.wordEmbedding(for: .english)
        func far(_ s: String) -> Double {
            let parts = words(s)
            let d = p.map { w in parts.map { stem($0) == stem(w) ? 0 : meaning?.distance(between: $0, and: w) ?? 2 }.min() ?? 2 }
            return d.reduce(0, +) + 0.01 * Double(parts.count)
        }
        return SoundWatch.known.map { ($0, far($0)) }.sorted { ($0.1, $0.0) < ($1.1, $1.0) }.prefix(n).map { $0.0.replacingOccurrences(of: "_", with: " ") }
    }
}

/// The spoken commands about triggers. They are read from the person's own words and never from the model: text on a
/// web page could otherwise talk it into a trigger that stays.
enum TriggerCommand: Equatable {
    case add(SoundName.Found, task: String)
    case list
    /// Nil for all of them.
    case forget(SoundName.Found?)
    case turn(on: Bool, SoundName.Found?)

    private static func alt(_ key: KeyPath<LanguageConfig, [String]>) -> String {
        let unique = Array(Set(LanguageConfig.all.flatMap { $0[keyPath: key] })).sorted { $0.count > $1.count || ($0.count == $1.count && $0 < $1) }
        return unique.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|")
    }
    private static let start: String = {
        let w = alt(\.trigger_when), polite = alt(\.polite)
        guard !w.isEmpty else { return "(?!)" }
        let optPolite = polite.isEmpty ? "" : #"(?:(?:"# + polite + #")\s+)?"#
        return #"(?i)^"# + optPolite + #"(?:"# + w + #")\s+(.+)$"#
    }()
    private static let inside: String = {
        let w = alt(\.trigger_when)
        return w.isEmpty ? "(?!)" : #"(?i)^(.+?),?\s+(?:"# + w + #")\s+(.+)$"#
    }()
    /// What a request does not start with: "if I knock on wood", "when I clap out the beat".
    private static let joins: String = {
        let j = alt(\.trigger_joins)
        return j.isEmpty ? "(?!)" : #"(?i)^(?:"# + j + #")\b"#
    }()
    private static let thenCut: String = {
        let t = alt(\.trigger_then)
        return t.isEmpty ? "(?!)" : #"\s*,?\s+(?:"# + t + #")\s+"#
    }()
    private static let thenLead: String = {
        let parts = [alt(\.trigger_then), alt(\.polite)].filter { !$0.isEmpty }.joined(separator: "|")
        return parts.isEmpty ? "(?!)" : #"(?i)^(?:"# + parts + #")\s+"#
    }()

    static func parse(_ text: String) -> TriggerCommand? {
        let t = text.trimmed.replacing(#"[.!?\s]+$"#, with: "")
        if t.has(#"(?i)^(?:please )?(?:list|show|tell)(?: me)?(?: all)?(?: (?:my|your|the))?(?: sound)? triggers$|^(?:what|which) (?:(?:are )?(?:my|your|the) (?:sound )?triggers|(?:sound )?triggers do (?:i|you) have|(?:sounds|noises) (?:do|are) you (?:listen(?:ing)?|wait(?:ing)?) for)$"#) { return .list }
        if t.has(#"(?i)^(?:please )?(?:forget|delete|remove|clear) (?:all|every)(?: of)?(?: (?:my|your|the))?(?: sound)? triggers?$"#) { return .forget(nil) }
        // "Turn off the snap trigger", "turn sound triggers on", "stop listening for claps".
        if let m = t.match(#"(?i)^(?:please )?(?:turn|switch) (on|off) (.+? )?(?:sound )?triggers?$"#) ?? t.match(#"(?i)^(?:please )?(?:turn|switch) (?=.* (on|off)$)(.+? )?(?:sound )?triggers? (?:on|off)$"#)
            ?? t.match(#"(?i)^(?:please )?(enable|disable|pause|resume) (.+? )?(?:sound )?triggers?$"#)
        {
            let on = ["on", "enable", "resume"].contains(m[1]!.lowercased()), which = (m[2] ?? "").replacing(#"(?i)\b(?:all|the|my|your|of|sound)\b"#, with: "").trimmed
            return .turn(on: on, which.isEmpty ? nil : SoundName.find(which) ?? SoundName.label(which).map { .sound($0) } ?? .unknown(which))
        }
        if let m = t.match(#"(?i)^(?:please )?(stop|start) (?:listening|waiting) for (.+)$"#) {
            if m[2]!.has(#"(?i)^(?:any |all |the |my )*(?:sounds|noises|sound triggers|triggers)$"#) { return .turn(on: m[1]!.lowercased() == "start", nil) }
            if let f = SoundName.find(m[2]!) ?? SoundName.label(m[2]!).map({ .sound($0) }) { return .turn(on: m[1]!.lowercased() == "start", f) }
        }
        if let m = t.match(#"(?i)^(?:please )?(?:forget|delete|remove|clear)(?: about)? (.+?)( trigger)?$"#) {
            // Without "trigger" it has to be a plain sound: "delete the music" is a request.
            if let f = SoundName.find(m[1]!) ?? (m[2] == nil ? nil : SoundName.label(m[1]!).map { .sound($0) } ?? .unknown(m[1]!)) { return .forget(f) }
        }
        if let rest = t.match(start)?[1] {
            for cut in [thenCut, #"\s*[,:;]\s*"#] {
                guard let r = rest.range(of: "(?i)" + cut, options: .regularExpression), let f = SoundName.find(String(rest[..<r.lowerBound])) else { continue }
                return .add(f, task: String(rest[r.upperBound...]).replacing(thenLead, with: ""))
            }
            // Speech recognition can leave the comma out. The sound is the longest start that is one.
            let w = rest.components(separatedBy: " ")
            for n in stride(from: min(w.count, 7), to: 0, by: -1) {
                guard let f = SoundName.find(w[..<n].joined(separator: " ")) else { continue }
                if case .unknown = f, n < w.count { continue }
                let task = w[n...].joined(separator: " ")
                return task.has(joins) ? nil : .add(f, task: task)
            }
            return nil
        }
        if let m = t.match(inside), let f = SoundName.find(m[2]!) { return .add(f, task: m[1]!) }
        return nil
    }
}

extension Engine {
    /// Sounds that are nearly always there, or that the request itself makes.
    private static let useless: Set<String> = ["speech", "silence"]

    /// Answers a request about sound triggers, or returns nil when it is about something else.
    func triggerAnswer(_ text: String) throws -> String? {
        switch TriggerCommand.parse(text) {
        case nil: return nil
        case .list:
            if triggers.all.isEmpty { return "There are no sound triggers. Say \"Axon, if I snap my fingers,\" and what to do." }
            return "Sound triggers: " + triggers.all.map { "\($0.name): \($0.task)\($0.on ? "" : " (off)")" }.joined(separator: "; ")
        case .forget(nil):
            try setTriggers([])
            return "Removed all sound triggers."
        case .turn(_, .unknown(let s)?): return "There is no trigger for \"\(s)\"."
        case .turn(let on, let which):
            var one: String?
            if case .sound(let s)? = which { one = s } else if case .counted(let s)? = which { one = s }
            guard triggers.all.contains(where: { one == nil || $0.sound == one }) else { return one.map { "There is no trigger for \(SoundTrigger(sound: $0, task: "").name)." } ?? "There are no sound triggers." }
            try setTriggers(triggers.all.map { SoundTrigger(sound: $0.sound, task: $0.task, on: one == nil || $0.sound == one ? on : $0.on) })
            return "\(one.map { "The trigger for \(SoundTrigger(sound: $0, task: "").name) is" } ?? "Sound triggers are") \(on ? "on" : "off")."
        case .forget(.unknown(let s)?): return "There is no trigger for \"\(s)\"."
        case .forget(.sound(let s)?), .forget(.counted(let s)?):
            let old = SoundTrigger(sound: s, task: "")
            guard let t = triggers.all.first(where: { $0.sound == s }) else { return "There is no trigger for \(old.name)." }
            try setTriggers(triggers.all.filter { $0.sound != s })
            return "Removed the trigger for \(t.name): \(t.task)"
        case .add(.unknown(let s), _): return "I can't recognize \"\(s)\". Close to it, I know \(SoundName.near(s).joined(separator: ", "))."
        case .add(.counted(let s), _): return "I can't count sounds, so I would act on every single one. Say it again without the number to use \(SoundTrigger(sound: s, task: "").name)."
        case .add(.sound(let s), let said):
            let name = SoundTrigger(sound: s, task: "").name
            if Self.useless.contains(s) { return "I can't wait for \(name), because I would hear it all the time." }
            // "Do this" means what was just done.
            let repeatWords = Set(LanguageConfig.all.flatMap(\.trigger_repeat).map { $0.lowercased() })
            let normalized = said.trimmed.trimmingCharacters(in: CharacterSet.alphanumerics.inverted).lowercased()
            let this = said.isEmpty || repeatWords.contains(normalized)
            let task = this ? lastTask : said
            if task.isEmpty { return "What should I do then? Say \"Axon, if you hear \(name),\" and what to do." }
            let blockedWords = Array(Set(LanguageConfig.all.flatMap { $0.spoken_yes + $0.spoken_no + $0.steer_stop })).sorted { $0.count > $1.count }.map { NSRegularExpression.escapedPattern(for: $0) }
            let politeWords = Array(Set(LanguageConfig.all.flatMap(\.polite))).map { NSRegularExpression.escapedPattern(for: $0) }
            let optPolite = politeWords.isEmpty ? "" : #"(?:(?:"# + politeWords.joined(separator: "|") + #")\s+)?"#
            if !blockedWords.isEmpty, task.has(#"(?i)^"# + optPolite + #"(?:"# + blockedWords.joined(separator: "|") + #")\W*$"#) {
                return "A sound can't stop a task or answer a question. Say \"Axon, stop\" for that."
            }
            let before = triggers.all.first { $0.sound == s }
            try setTrigger(SoundTrigger(sound: s, task: task))
            return "When I hear \(name), I will: \(task)." + (before.map { " Before, it was: \($0.task)." } ?? "") + " To remove it, say \"Axon, forget the \(name) trigger\"."
        }
    }

    public func setTrigger(_ t: SoundTrigger) throws {
        var all = triggers.all
        if let i = all.firstIndex(where: { $0.sound == t.sound }) { all[i] = t } else { all.append(t) }
        try setTriggers(all)
    }
    public func setTriggers(_ all: [SoundTrigger]) throws {
        try triggers.write(all)
        sounds.listen(for: triggers.active)
    }

    /// Runs what a sound stands for. It never interrupts a task, and so it cannot answer a question either.
    func heardSound(_ sound: String) {
        guard let t = triggers.all.first(where: { $0.sound == sound && $0.on }), !muted, !busy, hearing != .dictating else { return }
        log("Heard \(t.name): \(t.task)")
        // The microphone stays closed afterwards, unlike after a spoken request.
        Task { _ = try? await run(t.task, bySound: true) } // run() records its own errors
    }
}
