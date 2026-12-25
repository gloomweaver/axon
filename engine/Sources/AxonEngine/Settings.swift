import Foundation

/// One thing the person can set up, by voice, in the menu, or through the model. Everything about it is declared in one place.
public struct Setting: Identifiable {
    public struct Option: Equatable, Sendable {
        public let value: String, title: String
        /// Other words for it when spoken.
        var names: [String] = []
    }
    enum Change: Equatable {
        case to(String)
        /// Moves through the options, such as "slower". At the ends it stays, or starts again when `around` is set.
        case step(Int, around: Bool = false)
        /// The first group of the pattern names an option.
        case named
    }
    public let id: String, title: String
    let options: @MainActor () -> [Option], standard: String
    /// Spoken commands. A pattern has to fit the whole sentence, in lowercase and without "please" and punctuation.
    let commands: [(String, Change)]
    /// What Axon answers after a change. The option's title goes in place of the star.
    var reply: @MainActor (Option) -> String
    /// Values that make Axon less careful. Only a hand on the menu may choose them, never a voice or the model.
    var byHand: Set<String> = []
    /// False keeps the model away, for settings that text on the screen must not be able to change.
    var byModel = true
    /// False for settings that have their own place in the menu.
    public var inMenu = true

    /// Patterns for something with an on and an off.
    static func onOff(_ english: String, _ russian: String) -> [(String, Change)] {
        let e = "(?:\(english))", r = "(?:\(russian))"
        return [
            ("(?:turn|switch) off \(e)|(?:turn|switch) \(e) off|disable \(e)|(?:выключи|отключи) \(r)", .to("off")),
            ("(?:turn|switch) on \(e)|(?:turn|switch) \(e)(?: back)? on|enable \(e)|включи \(r)", .to("on")),
        ]
    }
    static let onOff = [Option(value: "on", title: "on"), Option(value: "off", title: "off")]
}

/// All settings and their values. The values are in one file that the app and the command line share, read again when it changes.
@MainActor
public final class Settings {
    public enum Source { case hand, voice, model }
    public private(set) var list: [Setting] = []
    private let file: URL
    private var stamp: Date?, values: [String: String] = [:]
    /// Settings that live in the engine instead of in the file, and what to do after a change.
    private var live: [String: () -> String] = [:], changed: [String: (String) -> Void] = [:]

    public init(_ file: URL = Config.state.appendingPathComponent("settings.json")) { self.file = file }

    func add(_ s: Setting, live: (() -> String)? = nil, changed: ((String) -> Void)? = nil) {
        list.append(s); self.live[s.id] = live; self.changed[s.id] = changed
    }

    private func load() {
        let now = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
        guard now != stamp || now == nil else { return }
        stamp = now
        values = (try? JSONDecoder().decode([String: String].self, from: Data(contentsOf: file))) ?? [:]
    }
    /// The value now. One that no longer exists, such as a removed voice, counts as the standard one.
    public subscript(_ id: String) -> String {
        guard let s = list.first(where: { $0.id == id }) else { return "" }
        if let l = live[id] { return l() }
        load()
        guard let v = values[id], v == s.standard || s.options().contains(where: { $0.value == v }) else { return s.standard }
        return v
    }
    public func options(_ s: Setting) -> [Setting.Option] { s.options() }

    /// Changes a setting and returns what to tell the person.
    @discardableResult
    public func set(_ id: String, _ value: String, by source: Source) throws -> String {
        guard let s = list.first(where: { $0.id == id }) else { throw AxonError("There is no setting named \(id). There are: \(list.map(\.id).joined(separator: ", ")).") }
        guard let o = Self.find(value, in: s.options()) else { throw AxonError("\(s.title) can be: \(s.options().map(\.title).joined(separator: ", ")).") }
        if source != .hand, s.byHand.contains(o.value) { throw AxonError("\(s.title) can only be set to \(o.title) in the menu, by hand.") }
        if source == .model, !s.byModel { throw AxonError("The person has to change this one: \(s.title).") }
        if live[id] == nil {
            stamp = nil; load() // another copy of Axon may have written it since
            values[id] = o.value
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let e = JSONEncoder()
            e.outputFormatting = [.prettyPrinted, .sortedKeys]
            try e.encode(values).write(to: file, options: .atomic)
            stamp = nil
        }
        changed[id]?(o.value)
        return s.reply(o)
    }

    /// Understands a spoken or typed change without the model. Nil means that it was something else.
    func hear(_ text: String) -> (() -> String)? {
        let said = Self.plain(text)
        if said.has(
            #"^(?:(?:what|which) (?:are )?(?:your |the )?settings(?: are there| do you have)?|(?:list|read|show)(?: me)? (?:your |the )?settings|what can i (?:change|set up|set)|какие (?:у тебя )?(?:есть )?настройки)$"#
        ) {
            return { self.summary }
        }
        for s in list {
            for (pattern, change) in s.commands {
                guard let m = said.match("^(?:\(pattern))$") else { continue }
                let options = s.options(), at = options.firstIndex { $0.value == self[s.id] } ?? 0, to: String
                switch change {
                case .to(let v): to = v
                case .step(let n, let around):
                    guard !options.isEmpty else { continue }
                    to = options[around ? (at + n + options.count) % options.count : max(0, min(options.count - 1, at + n))].value
                case .named:
                    // Something else may start with the same words, such as "use the voice recorder".
                    guard let name = m.dropFirst().compactMap({ $0 }).first, let o = Self.find(name, in: options) else { continue }
                    to = o.value
                }
                return { do { return try self.set(s.id, to, by: .voice) } catch { return error.localizedDescription } }
            }
        }
        return nil
    }
    /// The values the model may choose, where they are few enough to list.
    var forModel: String {
        list.filter(\.byModel).map { s in
            let o = s.options().filter { !s.byHand.contains($0.value) }.map { $0.names.first ?? $0.title }
            return "\(s.id): \(o.count > 6 ? "a name, or automatic" : o.joined(separator: ", "))"
        }.joined(separator: "; ")
    }
    private var summary: String {
        list.filter(\.inMenu).map { s in "\(s.title): \(s.options().first { $0.value == self[s.id] }?.title ?? self[s.id])." }.joined(separator: " ")
    }

    nonisolated static func plain(_ text: String) -> String {
        text.lowercased().replacing("[’`]", with: "'").replacing(#"[.,!?…"“”«»]+"#, with: " ").replacing(#"\s+"#, with: " ").trimmed
            .replacing(#"^(?:(?:please|now|and|ok|okay|(?:can|could|would|will) you(?: please)?|пожалуйста|а|теперь) )+"#, with: "")
            .replacing(#"(?: (?:please|now|again|from now on|for me|пожалуйста|теперь|снова))+$"#, with: "")
    }
    /// Speech recognition may write a name in another alphabet, so names are compared in Latin letters without accents.
    private static func key(_ s: String) -> String {
        (s.applyingTransform(.toLatin, reverse: false) ?? s).folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).filter { $0.isLetter || $0.isNumber }.lowercased()
    }
    static func find(_ said: String, in options: [Setting.Option]) -> Setting.Option? {
        let k = key(said)
        return options.first { o in o.value == said || ([o.value, o.title] + o.names).contains { key($0) == k } }
    }
}

extension Engine {
    /// The settings Axon comes with. A new one needs only an entry here: the menu, the voice commands and the model's tool follow from it.
    func addSettings() {
        let s = settings
        s.add(
            Setting(
                id: "answers", title: "Speak answers", options: { Setting.onOff }, standard: "on",
                commands: Setting.onOff("your voice|the voice|voice|voice answers|spoken answers|speech", "голос|свой голос|озвучку|голосовые ответы") + [
                    (#"mute (?:yourself|your voice)|don't (?:talk|speak)(?: to me)?|\#(Self.quiet)|не (?:говори|разговаривай|отвечай голосом)"#, .to("off")),
                    (
                        #"unmute (?:yourself|your voice)|(?:talk|speak) to me|(?:you can|start) (?:talk|speak)(?:ing)?|answer (?:me )?(?:out loud|aloud)|говори(?: вслух)?|отвечай (?:вслух|голосом)"#,
                        .to("on")
                    ),
                ],
                reply: { $0.value == "on" ? "I will speak my answers." : "I will stay quiet." }),
            changed: { [weak self] in if $0 == "off" { self?.hush() } })
        s.add(
            Setting(
                id: "voice", title: "Voice", options: { [Setting.Option(value: "auto", title: "automatic", names: ["normal", "default", "usual", "обычный"])] + Voices.options }, standard: "auto",
                commands: [
                    (
                        #"(?:(?:use|try|pick|choose|take|give me) )?(?:another|a different|the next|a new) voice|(?:change|switch) (?:your|the) voice|(?:(?:возьми|выбери|попробуй) )?другой голос|(?:смени|поменяй) голос|говори другим голосом"#,
                        .step(1, around: true)
                    ),
                    (#"(?:use|try|take|switch to|change to|speak with|talk with) (?:the |your )?(.+?)(?:'s)? voice"#, .named),
                    (#"(?:(?:use|try|take|switch to|change to) (?:the )?voice(?: (?:of|called|named))?|change (?:your|the) voice to|(?:(?:возьми|выбери|включи) )?голос) (.+)"#, .named),
                ],
                reply: { $0.value == "auto" ? "I will pick the voice myself." : Voices.greeting($0.value) }))
        s.add(
            Setting(
                id: "speed", title: "Speaking speed", options: { Voices.speeds.map { Setting.Option(value: $0.0, title: $0.0) } }, standard: "normal",
                commands: [
                    (
                        #"(?:speak|talk|read|go)(?: (?:a (?:bit|little)|much))? (?:slower|more slowly)|slow down|slower|(?:говори|читай)(?: (?:чуть|немного))? (?:по)?медленнее|(?:по)?медленнее"#,
                        .step(-1)
                    ),
                    (
                        #"(?:speak|talk|read|go)(?: (?:a (?:bit|little)|much))? (?:faster|quicker|more quickly)|speed up|faster|(?:говори|читай)(?: (?:чуть|немного))? (?:по)?быстрее|(?:по)?быстрее"#,
                        .step(1)
                    ),
                    (#"(?:speak|talk|read) (?:normally|at (?:a |your )?normal speed)|(?:говори|читай) (?:нормально|с обычной скоростью)"#, .to("normal")),
                ],
                reply: { "My speaking speed is \($0.title) now." }))
        s.add(
            Setting(
                id: "logo", title: "Show the logo", options: { Setting.onOff }, standard: "on",
                commands: Setting.onOff("the logo|your logo|the icon", "логотип|значок") + [
                    ("hide (?:the|your) logo|(?:скрой|спрячь|убери) логотип", .to("off")), ("show (?:me )?(?:the|your) logo|покажи логотип", .to("on")),
                ],
                reply: { $0.value == "on" ? "The logo is back." : "The logo is hidden." }))
        s.add(
            Setting(
                id: "sandbox_minutes", title: "Suspend an idle sandbox after",
                options: {
                    Self.idleChoices.map { Setting.Option(value: "\($0)", title: "\($0) minutes", names: $0 == 60 ? ["an hour", "one hour", "1 hour", "час"] : []) } + [
                        Setting.Option(value: "0", title: "never")
                    ]
                },
                standard: Self.minutes(Config.idleSuspend),
                commands: [
                    (#"(?:suspend|stop|pause) (?:the |an )?(?:idle )?sandbox(?:es)? after (.+)"#, .named),
                    (#"keep (?:the )?sandbox(?:es)? (?:running|on|awake) for (.+)"#, .named),
                    (#"(?:never|don't) (?:suspend|stop|pause) (?:the )?sandbox(?:es)?|(?:always )?keep (?:the )?sandbox(?:es)? (?:running|on|awake)"#, .to("0")),
                ],
                reply: { $0.value == "0" ? "I will keep an idle sandbox running." : "I will suspend a sandbox after \($0.title) without work." }),
            changed: { [weak self] in
                self?.idleSuspend = (Double($0) ?? 10) * 60; self?.touch()
            })
        s.add(
            Setting(
                id: "microphone", title: "Microphone", options: { Setting.onOff }, standard: "on",
                commands: Setting.onOff("the microphone|your microphone|the mic|your mic", "микрофон") + [
                    ("mute (?:the |your )?(?:microphone|mic)|stop listening|не слушай|перестань слушать", .to("off")), ("unmute (?:the |your )?(?:microphone|mic)", .to("on")),
                ],
                reply: { $0.value == "on" ? "The microphone is on." : "The microphone is off. Turn it on in the menu." }, byModel: false, inMenu: false),
            live: { [weak self] in self?.muted == true ? "off" : "on" }, changed: { [weak self] in self?.muted = $0 == "off" })
        // AXON_IDLE_MINUTES can hold a part of a minute, so it stays as it is until something else is chosen.
        if s["sandbox_minutes"] != Self.minutes(Config.idleSuspend) { idleSuspend = (Double(s["sandbox_minutes"]) ?? 10) * 60 }
    }
    private static func minutes(_ seconds: Double) -> String { "\(Int((seconds / 60).rounded(.up)))" }
    private static let idleChoices = Set([5, 10, 30, 60, Int(minutes(Config.idleSuspend)) ?? 10]).filter { $0 > 0 }.sorted()
    /// Ends what Axon is saying. When it says nothing, the same words turn the voice off.
    nonisolated static let quiet =
        #"(?:be|stay) (?:quiet|silent)|(?:stop|quit) (?:talking|speaking|reading)|shut up|quiet|silence|(?:за)?молчи|тихо|тише|перестань (?:говорить|читать)|хватит (?:говорить|читать)"#
}
