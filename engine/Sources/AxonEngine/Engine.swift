import AxonDaemonCore
import Foundation

public enum Status: String, CaseIterable, Codable, Sendable {
    case idle, listening, dictating, recording, thinking, acting, confirming, stopped, error
}
public struct Snapshot: Codable, Equatable, Sendable {
    public struct Question: Codable, Equatable, Sendable {
        public let id: String, text: String
        /// Wants a text instead of a yes.
        public var wantsText = false
        /// What to say, and when silence becomes a no. Without a microphone there is neither.
        public var hint = "", expires: Date?
        public init(id: String, text: String, wantsText: Bool = false, hint: String = "", expires: Date? = nil) {
            self.id = id; self.text = text; self.wantsText = wantsText; self.hint = hint; self.expires = expires
        }
    }
    public var status: Status, mode: Mode, question: Question?, last: String, heard: String, peek: String?, muted: Bool
    public var recording: Recording?, draft: Skill?
    /// What Axon is doing and the gist of why. Empty when there is nothing to show.
    public var step: String, gist: String
    /// The task is over and `step` holds its answer, or what went wrong.
    public var done = false, failed = false
    /// The request in the person's own words, for as long as there is a step.
    public var request = ""
    /// Axon is saying something.
    public var speaking = false
    /// Acts on any spoken command without needing the wake word.
    public var alwaysListen = false
    /// Live preview of words currently being spoken.
    public var live = ""
    public init(
        status: Status, mode: Mode, question: Question? = nil, last: String, heard: String = "", peek: String? = nil, muted: Bool, step: String = "", gist: String = ""
    ) {
        self.step = step; self.gist = gist
        self.status = status; self.mode = mode; self.question = question; self.last = last; self.heard = heard; self.peek = peek; self.muted = muted
    }
}

/// A recording that is running now.
public struct Recording: Codable, Equatable, Sendable { public var name: String, steps = 0 }

/// What the engine needs from the sandbox VM.
public protocol SandboxControl: AnyObject {
    /// Starts the VM when needed.
    func connect() async throws -> ToolClient
    func reset() async throws
    func suspend() async throws
    func peekURL() -> String?
    func sharedFiles() async throws -> String
    /// True while the person has the VM's windows open, so it must keep running.
    @MainActor var inUse: Bool { get }
}
extension SandboxControl { @MainActor public var inUse: Bool { false } }
extension Sandbox: SandboxControl {}

@MainActor
public final class Engine: AgentHost {
    public typealias Connect = @MainActor (Mode, SandboxControl) async throws -> ToolClient
    public private(set) var mode: Mode
    public var muted = false { didSet { if muted { sounds.pause() }; if muted != oldValue { onMute(muted) } } }
    /// Acts on any spoken phrase without waiting for the wake word.
    public var alwaysListen = false { didSet { if alwaysListen != oldValue { onAlwaysListen(alwaysListen) } } }
    /// Plays a subtle chime when the wake word is heard.
    public var wakeChime = true
    /// While Axon itself plays a recording of a request, which it would obey otherwise.
    public var deaf = false
    /// Asks in the terminal. Without it, a question waits for answer().
    public var ask: ((String) async throws -> Bool)?
    /// The same for a question that wants a text.
    public var askText: ((String) async throws -> String?)?
    public var onLog: (String) -> Void = { _ in }
    public var onPeek: (Bool) -> Void = { _ in }
    /// The person asked for the text field by voice.
    public var onType: () -> Void = {}
    /// Set by the voice pipeline.
    var onPanic: () -> Void = {}, onDictate: () -> Void = {}, onMute: (Bool) -> Void = { _ in }, onAlwaysListen: (Bool) -> Void = { _ in }, hearing: Status?
    var phase = Status.thinking

    public let settings: Settings, voice: Voice
    /// A wake phrase and the model that hears it. The id tells the listener that it changed.
    struct Wake { let phrase: WakePhrase, head: WakeHead?, id = UUID() }
    let store: WakeStore
    var wake: Wake
    /// While set, audio goes here instead of to the listener.
    var tap: ((PCM) async -> Void)?
    /// Speech to text for the setup of a phrase. Nil while nothing listens.
    var speech: ((PCM, WakePhrase) async throws -> String)?
    public var phrase: WakePhrase { wake.phrase }
    public var hasOwnPhrase: Bool { wake.head != nil }
    public let triggers: TriggerStore
    public let skills: SkillStore
    /// A recorded skill that waits for the person to check and save it.
    public internal(set) var draft: Skill?
    var recording: Recording?, recordingWatch: Task<Void, Never>?
    /// Hears the sounds of the triggers. The microphone feeds it.
    public let sounds = SoundWatch()
    /// The request before this one, for "if I snap my fingers, do that".
    private(set) var lastTask = ""
    /// The running request was started by a sound, which is weaker proof than a voice.
    private var bySound = false
    /// The request that runs now was spoken, so its answer is spoken too.
    private(set) var aloud = false
    /// The request has read something aloud already.
    private var hasRead = false
    /// Where requests are recorded. Nil records nothing.
    public var traces: TraceStore?
    /// What Axon remembers. Nil remembers nothing.
    public var memories: MemoryStore?

    /// The macOS and Linux VMs.
    public let mac: SandboxControl, linux: SandboxControl
    private var sandbox: SandboxControl { profile ?? (mode == .vmLinux ? linux : mac) }
    /// The profile in use. It has a VM of its own.
    private var profile: SandboxControl?
    private let profiles: ProfileStore, attach: (Profile) -> SandboxControl
    public private(set) var profileName: String?
    private let open: Connect
    private(set) var agent: Agent!
    private let online = Online()
    private var client: Task<ToolClient, Error>?
    private var running: Task<String, Error>?
    /// The request that runs now, without the words that chose the target.
    private(set) var request = ""
    /// What the request did on targets it was moved away from.
    private(set) var note = ""
    var question: OpenQuestion?
    private var blank: (id: String, text: String, reply: CheckedContinuation<String?, Error>)?
    /// How long a question waits for a voice.
    var patience = Engine.patience
    /// True while the voice pipeline runs.
    public internal(set) var hears = false
    /// The voice pipeline has worked through all sound up to here.
    var reached = Date.distantPast
    /// When the Mac last played something.
    var played = Date.distantPast
    /// Seconds without work before a VM is suspended. 0 never suspends.
    public var idleSuspend = Config.idleSuspend { didSet { if !awake.isEmpty { touch() } } }
    private var awake: Set<Mode> = []
    /// What speech recognition understood last. Only kept in memory.
    var heard = ""
    /// The newest words of the phrase being spoken to Axon right now, short enough for one line. Empty when nobody speaks.
    public internal(set) var live = ""
    /// Live normalized microphone input level (0...1) for soundwave meters.
    public internal(set) var audioLevel: Float = 0
    /// What the person was pointing at when they gave the running request, if it refers to that.
    private var pointed: Pointed?
    /// Coding agents that use Axon through `axon mcp`.
    private(set) var visitors: Visitors!
    private var last = "", errorUntil = Date.distantPast, idle: Task<Void, Never>?
    /// The current or latest task, step by step, with the full reasoning. Only kept in memory.
    public private(set) var trail: [Activity] = []
    /// Incremented whenever `trail` changes, so observers avoid deep array comparisons.
    public private(set) var trailVersion = 0
    /// Cached gist of the active step's reasoning.
    private var cachedGist = ""
    /// The result stays readable for a moment after the task.
    private var resultUntil = Date.distantPast, failed = false

    public init(
        mode: Mode = .hostCurrent, store: WakeStore = WakeStore(), sandbox: SandboxControl = Sandbox(), linux: SandboxControl = LinuxSandbox(), brain: Brain = ChosenBrain(), coder: Brain = ChosenCoder(), programs: ProgramStore = ProgramStore(),
        router: TaskRouter? = nil, settings: Settings? = nil, speaker: Speaker? = nil,
        triggers: TriggerStore = TriggerStore(), profiles: ProfileStore = ProfileStore(), skills: SkillStore = SkillStore(), open: @escaping Connect = Engine.connect, attach: ((Profile) -> SandboxControl)? = nil
    ) {
        let (phrase, head) = store.current
        self.store = store; wake = Wake(phrase: phrase, head: head)
        let settings = settings ?? Settings()
        self.settings = settings; voice = Voice(speaker ?? SystemSpeaker(), settings)
        self.mode = mode; mac = sandbox; self.linux = linux; self.open = open; self.triggers = triggers; self.profiles = profiles; self.skills = skills
        weak var me: Engine?
        self.attach =
            attach ?? { p in
                let s = ProfileSession(p, store: profiles) { t in Task { @MainActor in me?.log(t) } }
                s.configure = { box in
                    guard let shown = linux as? LinuxSandbox else { return }
                    box.windows = shown.windows; box.screen = shown.screen; box.onAttach = shown.onAttach
                }
                return s
            }
        agent = Agent(host: self, brain: brain, coder: coder, programs: programs, router: router ?? (brain is ChosenBrain ? AppleRouter() : nil))
        visitors = Visitors(self)
        addSettings()
        sounds.onHeard = { [weak self] s in Task { @MainActor in self?.heardSound(s) } }
        sounds.onOwn = { [weak self] s in Task { @MainActor in self?.log("Ignored \(SoundTrigger(sound: s, task: "").name), because the Mac may have played it") } }
        sounds.listen(for: triggers.active)
        me = self
    }

    /// Opens the client for each target.
    public static func connect(_ mode: Mode, _ sandbox: SandboxControl) async throws -> ToolClient {
        switch mode {
        case .hostCurrent:
            // Without this the model could open apps but not see them, and would look for a way around.
            guard Accessibility.trusted else { throw AxonError(Self.missingPermission) }
            return LocalTools(highlight: true)
        case .vmMacOS, .vmLinux: return try await sandbox.connect()
        case .hostVirtual:
            guard FileManager.default.isExecutableFile(atPath: Config.cuaDriver) else { throw AxonError("The hidden display needs CuaDriver.app. The README says how to install it.") }
            let cua = try await MCPClient.stdio(Config.cuaDriver, ["mcp", "--legacy-mcp"], environment: ["CUA_TELEMETRY_ENABLED": "0", "CUA_DRIVER_RS_TELEMETRY_ENABLED": "0"])
            return try await CuaDesktop.hidden(cua: cua, own: LocalTools(highlight: false))
        }
    }

    var remembers: Bool { memories?.isOn == true }
    func recall(_ task: String, at place: Memory.Place?, except given: [Memory]) async -> [Memory] {
        guard let memories else { return [] }
        let known = Set(given.map(\.id)), room = Memory.room - given.reduce(0) { $0 + $1.line.count }, most = Memory.most - given.count
        return most > 0 ? await Task.detached { memories.find(task, at: place, room: room, most: most, except: known) }.value : []
    }
    func log(_ line: String) { last = line; onLog(line) }
    public var busy: Bool { running != nil }
    public var snapshot: Snapshot {
        let now = current
        let ask = question.map { q in
            Snapshot.Question(id: q.id, text: q.text, hint: q.expires == nil ? "" : needsName(Date()) ? "Say “Axon, yes” or “no”" : "Say “yes” or “no”", expires: q.expires)
        } ?? blank.map { Snapshot.Question(id: $0.id, text: $0.text, wantsText: true) }
        var s = Snapshot(
            status: status, mode: mode, question: ask, last: last, heard: heard, peek: mode.isVM ? sandbox.peekURL() : nil, muted: muted, step: now.step,
            gist: now.gist)
        s.recording = recording; s.draft = draft
        s.done = running == nil && !now.step.isEmpty && now.step != Self.listening
        s.failed = s.done && failed
        if !now.step.isEmpty, now.step != Self.listening { s.request = trail.first?.text ?? "" }
        s.speaking = voice.active
        s.alwaysListen = alwaysListen
        s.live = live
        return s
    }
    /// Words that belong together stay on one line.
    public static var missingPermission: String {
        "Axon can't control this Mac yet. In System Settings, turn it on under \(Accessibility.permission.replacingOccurrences(of: " ", with: "\u{a0}")). If it's already on, remove it from the list and add it again."
    }
    /// The step while Axon listens and nothing runs.
    public static let listening = "Listening…"
    private var current: (step: String, gist: String) {
        if question != nil { return ("", "") } // the question says it all
        if running == nil, hearing == .listening { return (Self.listening, "") }
        guard running != nil || Date() < resultUntil, let now = trail.last else { return ("", "") }
        // The request stays up until the first thought.
        if trail.count == 2, now.text == Activity.thinking, now.thought.isEmpty { return (trail[0].text, "") }
        return (now.text, cachedGist)
    }
    func show(_ step: String) {
        trail.append(Activity(text: step))
        cachedGist = ""
        trailVersion += 1
    }
    func think(_ more: String) {
        guard !trail.isEmpty else { return }
        let prevEnd = trail[trail.count - 1].thought.last
        trail[trail.count - 1].thought += more
        trailVersion += 1
        // A finished sentence only changes when whitespace follows punctuation.
        if more.contains(where: \.isWhitespace) || prevEnd.map({ ".!?".contains($0) }) == true {
            cachedGist = Activity.gist(trail[trail.count - 1].thought)
        }
    }
    /// Long answers stay up longer.
    private func finish(_ result: String, failed: Bool = false) { show(result); self.failed = failed; resultUntil = Date(timeIntervalSinceNow: min(60, 6 + Double(result.count) / 15)) }
    /// Keeps the result up while the person reads it.
    public func keepResult() { if running == nil, Date() < resultUntil { resultUntil = max(resultUntil, Date(timeIntervalSinceNow: 4)) } }
    public func dismissResult() { resultUntil = .distantPast; errorUntil = .distantPast }
    private var status: Status {
        if question != nil || blank != nil { return .confirming }
        if running != nil { return phase }
        if recording != nil { return .recording }
        if muted { return .stopped }
        if Date() < errorUntil { return .error }
        return hearing ?? .idle
    }

    func target() async throws -> ToolClient {
        if mode.isVM, profile == nil { awake.insert(mode) }
        touch()
        if let client { return try await client.value }
        let opening = Task { try await open(mode, sandbox) }
        client = opening
        do {
            // A VM takes a while to start, and "stop" must not wait for it.
            return try await withTaskCancellationHandler {
                try await opening.value
            } onCancel: {
                opening.cancel()
            }
        } catch { if client == opening { client = nil }; throw error } // a failed start must not be remembered
    }
    /// Where the active window of the macOS sandbox is, in parts of its screen from the top left.
    public func sandboxWindow() async -> CGRect? {
        guard mode == .vmMacOS, let c = try? await client?.value, let r = try? await c.call("frontmost_app", [:]), !r.isError,
            let w = r.structured?["window"] as? [Double], w.count == 4
        else { return nil }
        return CGRect(x: w[0], y: w[1], width: w[2], height: w[3])
    }
    private func disconnect() async {
        let c = client
        client = nil
        await (try? c?.value)?.close()
    }
    /// The person's choice. It takes Axon back from a coding agent.
    public func setTarget(_ m: Mode) async {
        await visitors.yield()
        await use(m)
    }
    func use(_ m: Mode) async {
        guard m != mode || profile != nil else { return }
        await disconnect()
        await leaveProfile()
        mode = m
        log("Target: \(m.rawValue)")
    }

    /// Uses the VM of this profile from now on, until another target or profile is named.
    public func setProfile(_ name: String) async throws {
        guard let known = profiles.find(name) else { throw profiles.unknown(name) }
        if known == profileName { return }
        let p = try profiles.load(known)
        await disconnect()
        await leaveProfile()
        agent.forget()
        profile = attach(p); profileName = known; mode = p.target
        log("Profile: \(known), target: \(mode.rawValue)")
    }
    /// Deletes the profile's VM. What was read there does not go along to the next target.
    private func leaveProfile() async {
        guard let p = profile else { return }
        profile = nil; profileName = nil
        agent.forget()
        try? await p.suspend()
    }

    /// Suspends the VMs once nothing has used them for a while, also after a switch to another target.
    func touch() {
        idle?.cancel()
        guard idleSuspend > 0 else { return }
        idle = Task { [weak self, idleSuspend] in
            do { try await Task.sleep(for: .seconds(idleSuspend)) } catch { return }
            guard let self else { return }
            if running != nil { return touch() }
            for m in awake {
                let box = m == .vmLinux ? linux : mac
                if box.inUse { continue }
                if m == mode, profile == nil { await disconnect() }
                awake.remove(m)
                if (try? await box.suspend()) != nil { log("Suspended the idle VM") }
            }
            if let p = profile, client != nil {
                if p.inUse { return touch() }
                await disconnect()
                try? await p.suspend()
                log("Deleted the profile's idle VM")
            }
            if !awake.isEmpty { touch() }
        }
    }

    private var steering: [String] = []
    private var activeTrace: Recorder?

    /// Queues a follow-up steering note for the currently running task.
    public func steer(_ text: String) {
        let trimmed = text.trimmed
        guard !trimmed.isEmpty else { return }
        steering.append(trimmed)
        if let activeTrace, activeTrace.on { activeTrace.add(.request, "Follow-up", trimmed, nil) }
        else { Trace.note(.request, "Follow-up", trimmed) }
        show("Note: \(trimmed)")
    }

    func drainNotes() -> [String] {
        let out = steering
        steering = []
        return out
    }

    /// Takes a request the same way whether it was spoken or typed. While busy, "stop" cancels and any other text steers the running task.
    @discardableResult
    public func take(_ text: String, then: @escaping @MainActor () async -> Void = {}) -> Bool {
        if busy, !visitors.working {
            if text.has(#"(?i)^\W*(stop|cancel|abort|halt)\W*$"#) {
                cancel(); return true
            }
            let trimmed = text.trimmed
            guard !trimmed.isEmpty else { return false }
            steer(trimmed)
            return true
        }
        if Intent.wantsToType(text) { onType(); return true }
        // Not awaited, so that "Axon, stop" is still heard while the task runs.
        Task {
            _ = try? await run(text); await then()
        }
        return true
    }

    /// Runs one request in the person's own words and returns the answer. `aloud` also speaks the answer, unless the person
    /// switched that off. A request that ends in "read it aloud" is read in any case.
    /// `byPerson` is false when another program sent it. Such a request cannot change the memories.
    @discardableResult
    public func run(_ text: String, spoken: Bool = false, aloud: Bool = false, sound: PCM = [], byPerson: Bool = true, seen: Task<Pointed?, Never>? = nil) async throws -> String {
        try await run(text, spoken: spoken || aloud, aloud: aloud, sound: sound, bySound: false, byPerson: byPerson, seen: seen)
    }
    func run(_ text: String, spoken: Bool = false, aloud: Bool = false, sound: PCM = [], bySound: Bool, byPerson: Bool = true, seen: Task<Pointed?, Never>? = nil) async throws -> String {
        if let change = settings.hear(text) {
            let said = change()
            log(said)
            if aloud, !voice.active, settings["answers"] == "on", question == nil { voice.say(said) }
            return said
        }
        // Before anything else, because the request in it may name a target of its own.
        if TriggerCommand.parse(text) != nil {
            if running != nil { throw AxonError("Axon is already working. Stop it first.") }
            if let answer = try triggerAnswer(text) { log(answer); return answer }
        }
        if !bySound { lastTask = text }
        self.bySound = bySound
        defer { self.bySound = false }
        return try await run(Intent.parse(text, profile: profiles.find), spoken: spoken || aloud, aloud: aloud, sound: sound, byPerson: byPerson && !bySound, raw: text, seen: seen)
    }
    /// The note goes in front of the answer.
    func run(_ intent: Intent, spoken: Bool = false, aloud: Bool = false, sound: PCM = [], byPerson: Bool = true, note: String = "", raw: String? = nil, seen: Task<Pointed?, Never>? = nil) async throws -> String {
        await visitors.yield()
        if running != nil { throw AxonError("Axon is already working. Stop it first.") }
        voice.stop()
        phase = .thinking
        self.aloud = aloud; hasRead = false
        request = intent.task; self.note = note
        trail = [Activity(text: "“\(intent.task.trimmed)”")]
        steering = []
        cachedGist = ""
        trailVersion += 1
        let recorded = raw ?? intent.task
        let recorder = Trace.start(recorded, spoken: spoken || aloud, sound: sound, in: traces)
        activeTrace = recorder
        let work = Task { try await Trace.record(using: recorder) { try await perform(intent, note, raw: recorded, byPerson: byPerson, seen: seen) } }
        running = work
        defer { running = nil; activeTrace = nil; touch() }
        do {
            let result = try await work.value
            if work.isCancelled { finish("Stopped"); return Self.stopped }
            finish(result)
            if aloud, !hasRead { answer(result) }
            return result
        } catch {
            if work.isCancelled { finish("Stopped"); return Self.stopped }
            fail(error)
            finish(error.localizedDescription, failed: true)
            if aloud { answer(error.localizedDescription) }
            throw error
        }
    }
    /// Runs one call of a coding agent. The person's own request and the stop shortcut both cancel it.
    func lend(_ body: @escaping @MainActor () async throws -> Void) async throws {
        phase = .acting
        let work = Task {
            defer { running = nil; touch() }
            try await body()
            return ""
        }
        running = work
        _ = try await withTaskCancellationHandler {
            try await work.value
        } onCancel: {
            work.cancel()
        }
    }
    /// Cancels what runs now and waits for its end.
    func interrupt() async {
        let work = running
        work?.cancel()
        _ = try? await work?.value
    }
    /// Speaks a short version of an answer, when the person wants that.
    private func answer(_ text: String) {
        guard settings["answers"] == "on", question == nil else { return }
        voice.say(agent.private ? "The answer is on the screen." : Speakable.short(text))
    }
    /// Ends what Axon is saying and nothing else.
    public func hush() { voice.stop() }
    static let stopped = "Stopped."
    private func perform(_ intent: Intent, _ note: String, raw: String, byPerson: Bool, seen: Task<Pointed?, Never>?) async throws -> String {
        if byPerson, memories != nil, let answer = try await talk(raw) {
            log(answer)
            return answer
        }
        pointed = Pointed.isMeant(in: raw) ? await seen?.value : nil
        defer { pointed = nil }
        if let pointed, pointed.hasSelection, Intent.putsInSandbox(raw) {
            // The selection is on this Mac, so the work is too, also while a VM is the target.
            let before = mode
            if mode.isVM { await use(.hostCurrent) }
            let result: Result<String, Error>
            do { result = .success(try await agent.run(raw, note: pointed.note(mode, toSandbox: true))) } catch { result = .failure(error) }
            await use(before)
            let answer = (note.isEmpty ? "" : note + " ") + (try result.get())
            log(answer)
            return answer
        }
        if recording != nil, let answer = try await skillAnswer(raw) { log(answer); return answer }
        if let p = intent.profile { try await setProfile(p) } else if let m = intent.mode { await use(m) }
        if intent.reset { try await reset(); return "The sandbox is clean." }
        Trace.note(
            .route, "Step by step, with \(ModelRecord.load().model(Config.model, for: .thinking))",
            "On \(mode.rawValue), \(intent.mode == nil ? "which was chosen before" : "which the request names"). Thinking is \(Config.think ? "on" : "off").")
        if intent.task.isEmpty { return "Now using \(profileName.map { "the \($0) profile" } ?? mode.rawValue)." }
        if !note.isEmpty { log(note) }
        previous = (intent.task, Date())
        let body = if let a = try await skillAnswer(intent.task) { a } else { try await agent.run(intent.task, note: pointed?.note(mode)) }
        let answer = (note.isEmpty ? "" : note + " ") + body
        learn(intent.task, answer)
        log(answer)
        return answer
    }

    private var previous: (task: String, at: Date)?
    /// What Axon learned from it.
    private var learned: String?
    /// Learns from a request that has ended, in the background.
    private func learn(_ task: String, _ answer: String) {
        learned = nil
        guard let memories, remembers else { return }
        let well = !answer.has(#"(?i)\b(?:could ?n[o']t|cannot|can['’]t|unable|not able|stopped|failed|не могу|не удалось|не получилось|не смог)\b"#), trail = agent.trail
        let good = agent.given.filter { well && ($0.own || trail.confirms($0)) }, bad = agent.given.filter { g in !good.contains { $0.id == g.id } }
        let new = well ? trail.lesson(task) : nil
        learned = new?.id
        if good.isEmpty, bad.isEmpty, new == nil { return }
        learning = Task.detached { [learning] in
            await learning?.value
            // Without the key nothing is learned, and the request was done all the same.
            try? memories.used(Set(good.map(\.id)), helped: true)
            try? memories.used(Set(bad.map(\.id)), helped: false)
            if let new { try? memories.save(new) }
        }
    }
    private(set) var learning: Task<Void, Never>?
    /// The memory that was saved last, for "forget that".
    private var saved: String?
    /// The request that went wrong, while Axon waits to hear what was meant.
    private var unclear: String?
    /// Handles what a person says about memories, and corrections of the last request. Nil when the text is a request like any other.
    private func talk(_ text: String) async throws -> String? {
        let last = previous.flatMap { $0.at.timeIntervalSinceNow > -900 ? $0.task : nil }
        let said = MemoryTalk.parse(text, afterRequest: last != nil)
        if let task = unclear {
            unclear = nil
            if text.has(#"(?i)^(?:never ?mind|cancel|stop|nothing|неважно|отмена|ничего|не надо)[\s.!]*$"#) { return "All right." }
            switch said {
            case nil: return try await correct(task, text.trimmed)
            case .correct(let meant, _): return try await correct(task, meant.isEmpty ? text.trimmed : meant)
            default: break
            }
        }
        switch said {
        case nil: return nil
        case .forget:
            guard let id = saved, let memories else { return nil }
            try await Task.detached { try memories.delete(id) }.value
            saved = nil
            return "I forgot it."
        case .remember(let what):
            let here = what.has(#"(?i)\b(?:here|in this app|on this (?:site|page)|здесь|тут|в этом приложении|на этом сайте)\b"#)
            return await keep(Memory(own: true, place: here ? agent.where : nil, text: what))
        case .correct(let meant, let remember):
            // What Axon learned from that request goes, and so does what it had learned before and used in it. The person's own stay.
            if let memories, remembers {
                let ids = agent.given.filter { !$0.own }.map(\.id) + [learned].compactMap { $0 }
                learned = nil
                await learning?.value
                try? await Task.detached { for id in ids { try memories.delete(id) } }.value
            }
            guard remember, let last else { return nil }
            if meant.isEmpty {
                unclear = last
                return "What did you mean? I will do that and remember it."
            }
            return try await correct(last, meant)
        }
    }
    private func correct(_ task: String, _ meant: String) async throws -> String {
        let short = task.count > 120 ? "\(task.prefix(120))…" : task
        // Before the work, so that a request that is stopped does not lose it.
        let kept = await keep(Memory(own: true, text: meant.has(#"(?i)\b(?:by|when i say)\b.+\bi mean\b|имею в\s?виду"#) ? meant : "By “\(short)” I mean: \(meant)"))
        previous = (task, Date())
        let answer = try await agent.run("That was not what I asked for with “\(task)”. I meant: \(meant). Look at what is there now, and put it right.")
        return "\(answer) \(kept)"
    }
    /// Saves one of the person's own and says so, or says why not.
    private func keep(_ m: Memory) async -> String {
        guard let memories, memories.isOn else { return "Memories are switched off in the settings, so I did not save this." }
        do { try await Task.detached { try memories.save(m) }.value } catch {
            return "I did not save this as a memory. \(error.localizedDescription)\(error as? Keys.Problem == .refused ? " You can unlock it on the Memories page of the settings." : "")"
        }
        saved = m.id
        return "I will remember: \(m.text). Say “forget that” to undo it."
    }

    public func fail(_ e: Error) { errorUntil = Date(timeIntervalSinceNow: 4); log("Error: \(e.localizedDescription)") }

    /// Speech goes straight into the focused field, always on the current display.
    public func dictate(_ text: String) async throws {
        let r = try await onThisScreen { try await $0.call("type_focused", ["text": text.replacing(#"[\r\n]+"#, with: " ")]) }
        if r.isError { throw AxonError(r.text) }
    }
    private func onThisScreen(_ body: (ToolClient) async throws -> ToolOutput) async throws -> ToolOutput {
        if mode == .hostCurrent { return try await body(try await target()) }
        let own = try await open(.hostCurrent, sandbox)
        do { let r = try await body(own); await own.close(); return r } catch { await own.close(); throw error }
    }
    /// Works on this screen whatever the target is, so the rules for this screen apply.
    private func replaceSelection(_ args: JSON) async throws -> ToolOutput {
        guard let old = pointed, old.replaceable, let text = args["text"] as? String else { return ToolOutput("There is no selected text to replace.", isError: true) }
        let new = old.fitted(text)
        if new == old.text { return ToolOutput("The selected text already reads like that.") }
        if let q = Gates.question(Action(mode: .hostCurrent, tool: "type", args: ["text": new], app: old.app)), try await !confirm(q) {
            return ToolOutput("The user declined this action. Do not try it another way.", isError: true)
        }
        return try await onThisScreen { c in
            // The person may have moved on while the model was thinking.
            guard let now = Pointed(try await c.call("pointed_at", [:])), now.app == old.app, now.text == old.text else {
                return ToolOutput("The selection has changed since the request, so nothing was replaced.", isError: true)
            }
            let r = try await c.call("type_focused", ["text": new])
            return r.isError ? r : ToolOutput("Replaced the selected text.")
        }
    }
    public func toggleDictation() { muted = false; onDictate() }

    func confirm(_ text: String) async throws -> Bool {
        // What Axon says must not be heard as the answer, so it finishes first, and nothing is said while a question is open.
        try await voice.quiet()
        let asked = Date(), yes = try await wait(for: text)
        Trace.note(.question, yes ? "Allowed" : "Not allowed", text, took: -asked.timeIntervalSinceNow)
        return yes
    }
    private func wait(for text: String) async throws -> Bool {
        let visitor = visitors.asking, text = text + (visitor.map { " (asked by \($0))" } ?? "")
        if let ask { return try await ask(text) }
        let id = UUID().uuidString
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { k in
                if Task.isCancelled { return k.resume(throwing: CancellationError()) }
                question = OpenQuestion(id: id, text: text, reply: k)
                guard visitor != nil else { return }
                // A coding agent may work while nobody is at the Mac.
                Task { [patience = visitors.patience] in
                    try? await Task.sleep(for: .seconds(patience))
                    take(id)?.resume(throwing: AxonError("The user did not answer Axon's question on the screen, so nothing was done. Ask them to be at the Mac."))
                }
            }
        } onCancel: {
            Task { @MainActor in self.take(id)?.resume(throwing: CancellationError()) }
        }
    }
    private func take(_ id: String) -> CheckedContinuation<Bool, Error>? {
        guard let q = question, q.id == id else { return nil }
        question = nil
        return q.reply
    }
    /// The id ties an answer to the question the person saw.
    @discardableResult
    public func answer(_ id: String, _ yes: Bool) -> Bool {
        guard let k = take(id) else { return false }
        k.resume(returning: yes)
        return true
    }

    /// Asks for a text that a skill needs. Nil means that the person gave none.
    func askValue(_ text: String) async throws -> String? {
        if ask != nil { return try await askText?(text) }
        let id = UUID().uuidString
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { k in
                if Task.isCancelled { return k.resume(throwing: CancellationError()) }
                blank = (id, text, k)
            }
        } onCancel: {
            Task { @MainActor in self.takeBlank(id)?.resume(throwing: CancellationError()) }
        }
    }
    private func takeBlank(_ id: String) -> CheckedContinuation<String?, Error>? {
        guard let b = blank, b.id == id else { return nil }
        blank = nil
        return b.reply
    }
    /// Without an id, the text answers whatever is asked now. That is how a spoken answer arrives.
    @discardableResult
    public func fill(_ id: String? = nil, _ text: String?) -> Bool {
        guard let k = (id ?? blank?.id).flatMap(takeBlank) else { return false }
        k.resume(returning: text.flatMap { $0.trimmed.isEmpty ? nil : $0 })
        return true
    }

    /// Lets the model finish a skill whose next step does not fit the screen.
    func takeOver(_ name: String, done: [String], failed: String, why: String, rest: [String], pressed: [Element]) async throws -> String {
        func list(_ s: [String]) -> String { s.isEmpty ? "none" : s.enumerated().map { "\($0 + 1). \($1)" }.joined(separator: "\n") }
        let task = """
            Finish this task: \(name). A recording of it was being replayed, and one step did not fit the screen.
            Already done, do not repeat:
            \(list(done))
            The step that failed: \(failed)
            Why: \(why)
            Planned after it:
            \(list(rest))
            Look at the screen below and do what is still missing. If it is unclear, say what you see and stop.
            """
        return try await agent.run(task, pressed: pressed, screen: try? await target().call("get_ui_tree", [:]))
    }

    /// Ends the current task and what Axon is saying, or with `whole` false only the latter. A coding agent has to ask before it goes on.
    public func cancel(whole: Bool = true) {
        voice.stop()
        guard whole else { return }
        visitors.stop()
        guard let running else { return }
        running.cancel(); log("Stopped")
    }

    /// Stops the agent first, then everything it started.
    public func panic() async {
        muted = true
        voice.stop()
        visitors.stop()
        onPanic()
        let work = running
        work?.cancel()
        if let q = question { take(q.id)?.resume(throwing: CancellationError()) }
        if let b = blank { takeBlank(b.id)?.resume(throwing: CancellationError()) }
        log("Stopped")
        if recording != nil { do { log(try await finishRecording()) } catch { fail(error) } }
        await disconnect()
        if mode.isVM { do { try await sandbox.suspend() } catch { fail(error) } }
        _ = try? await work?.value
    }

    private func reset() async throws {
        // Said by voice this needs no question, but a sound can be a mistake.
        if bySound, try await !confirm("Delete the sandbox and start a clean one") { throw AxonError("The sandbox was not reset.") }
        await disconnect()
        agent.forget(); previous = nil; unclear = nil
        try await sandbox.reset()
    }

    func ownTools() -> [Tool] {
        func tool(_ n: String, _ d: String, _ p: JSON = [:], _ required: [String] = []) -> Tool { Tool(name: n, description: d, schema: ["type": "object", "properties": p, "required": required]) }
        let target = tool(
            "set_target", "Switch where actions run: host_current (this screen), host_virtual (hidden display on this Mac), vm_macos or vm_linux (sandbox). Use it only when the user asks.",
            ["mode": ["type": "string", "enum": Mode.allCases.map(\.rawValue)] as JSON], ["mode"])
        let web = Online.works(in: mode) ? [Online.tool, FullScreen.tool] : []
        let common = [
            tool(
                "speak", "Read text aloud to the user. Use it only when the user asks to hear something, such as \"read it aloud\". Put everything they should hear in text, in its own language.",
                ["text": ["type": "string"]], ["text"]),
            tool(
                "change_setting", "Change one of Axon's own settings. Use it only when the user asks for that. Values: \(settings.forModel)",
                ["name": ["type": "string", "enum": settings.list.filter(\.byModel).map(\.id)] as JSON, "value": ["type": "string"]], ["name", "value"]),
        ]
        let always = [target] + (pointed?.replaceable == true ? [Pointed.replace] : [])
        guard mode.isVM else { return always + common + web }
        // Linux windows are on the Mac's screen already, so there is nothing to peek at.
        return always + common + [
            tool("sandbox_reset", "Delete the sandbox VM and start a clean one. Use it only when the user asks."),
            tool("sandbox_list_shared_files", "List the files shared between this Mac and the sandbox."),
        ]
            + web + (mode == .vmMacOS ? [tool("sandbox_peek", "Show or hide the sandbox screen for the user.", ["visible": ["type": "boolean"]], ["visible"])] : [])
    }
    func callOwn(_ name: String, _ args: JSON) async throws -> ToolOutput {
        switch name {
        case "set_target":
            guard let m = (args["mode"] as? String).flatMap(Mode.init) else { return ToolOutput("Unknown mode. Use one of \(Mode.allCases.map(\.rawValue).joined(separator: ", ")).", isError: true) }
            await use(m)
            return ToolOutput("Target is now \(m.rawValue).")
        case Pointed.replace.name: return try await replaceSelection(args)
        case "find_online": return try await online.open(args, on: try await target())
        case "full_screen": return try await FullScreen.set(args["on"] as? Bool ?? true, on: try await target())
        case "speak":
            if agent.private { return ToolOutput("A password manager was open during this conversation, so nothing is read aloud. Tell the user to read it on the screen.", isError: true) }
            let text = Speakable.clean("\(args["text"] ?? "")")
            guard !text.isEmpty else { return ToolOutput("There is no text to read.", isError: true) }
            try Task.checkCancellation()
            hasRead = true
            voice.say(text)
            return ToolOutput("It is being read aloud now. Do not repeat it in your answer.")
        case "change_setting":
            do { return ToolOutput(try settings.set("\(args["name"] ?? "")", "\(args["value"] ?? "")", by: .model)) } catch { return ToolOutput(error.localizedDescription, isError: true) }
        case "sandbox_reset": try await reset(); return ToolOutput("The sandbox is clean.")
        case "sandbox_peek": let v = args["visible"] as? Bool == true; onPeek(v); return ToolOutput(v ? "Peek is open." : "Peek is closed.")
        case "sandbox_list_shared_files": return ToolOutput(try await sandbox.sharedFiles())
        default: return ToolOutput("There is no tool named \(name).", isError: true)
        }
    }

    public func close() async {
        idle?.cancel()
        running?.cancel()
        if recording != nil { recording = nil; recordingWatch?.cancel(); _ = try? await target().call("record", ["action": "stop"]) }
        voice.stop()
        await disconnect()
        await leaveProfile()
        await traces?.flush()
        await learning?.value
        Shell.killAll()
    }
}

/// Lets other programs of this user see and drive a running Axon over a private Unix socket.
public final class ControlServer {
    private let server: HTTPServer
    public init(_ engine: Engine, path: String = Config.controlSocket) async throws {
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if (try? await Self.request("GET", "/status", path: path)) != nil { throw AxonError("Axon is already running.") }
        server = HTTPServer(address: .unix(path: path)) { method, route, body, cancel in
            let j = (try? JSONSerialization.jsonObject(with: body)) as? JSON ?? [:]
            let done = DispatchSemaphore(value: 0)
            var reply: (Int, Data) = (500, Data())
            let work = Task { @MainActor in
                reply = await Self.answer(engine, "\(method) \(route)", j); done.signal()
            }
            // Each connection has its own thread.
            while done.wait(timeout: .now() + 0.1) == .timedOut { if cancel.isCancelled { work.cancel() } }
            return reply
        }
        try server.start()
    }
    public func stop() { server.stop() }

    @MainActor
    private static func answer(_ e: Engine, _ route: String, _ j: JSON) async -> (Int, Data) {
        func ok(_ yes: Bool = true) -> (Int, Data) { (yes ? 200 : 409, Data("{\"ok\":\(yes)}".utf8)) }
        switch route {
        case "GET /status": return (200, (try? JSONEncoder().encode(e.snapshot)) ?? Data())
        case "POST /panic": await e.panic(); return ok()
        case "POST /mute": e.muted = j["muted"] as? Bool == true; return ok()
        case "POST /hush": e.hush(); return ok()
        case "POST /dictate": e.toggleDictation(); return ok()
        // There is no route that answers a question: a coding agent with a shell could use it to say yes to itself.
        case "POST /visit":
            let r = await e.visitors.call(
                session: j["session"] as? String ?? "", client: j["client"] as? String ?? "", start: (j["target"] as? String).flatMap(Mode.init) ?? .vmMacOS, tool: j["tool"] as? String ?? "",
                args: j["args"] as? JSON ?? [:])
            let content: [JSON] = r.images.map { ["type": "image", "data": $0, "mimeType": "image/png"] } + [["type": "text", "text": r.text]]
            return (200, Data(json(["content": content, "isError": r.isError]).utf8))
        case "POST /visit/end": await e.visitors.end(j["session"] as? String ?? ""); return ok()
        case "POST /target":
            guard let m = (j["mode"] as? String).flatMap(Mode.init), !e.busy || e.visitors.working else { return ok(false) }
            await e.setTarget(m); return ok()
        case "POST /task":
            guard !e.busy || e.visitors.working else { return ok(false) }
            Task { _ = try? await e.run(j["text"] as? String ?? "", byPerson: false) } // run() records its own errors
            return ok()
        default: return (404, Data("{\"ok\":false}".utf8))
        }
    }

    /// One request to a running Axon.
    public static func request(_ method: String, _ route: String, _ body: JSON? = nil, path: String = Config.controlSocket) async throws -> Data {
        var args = ["-sS", "-f", "--max-time", "20", "--unix-socket", path, "-X", method]
        let d = try body.map { try JSONSerialization.data(withJSONObject: $0) }
        if d != nil { args += ["-H", "Content-Type: application/json", "--data-binary", "@-"] }
        let r = try await Programs.run("curl", args + ["http://axon\(route)"], input: d)
        guard r.code == 0 else { throw AxonError(r.stderr.trimmed) }
        return Data(r.stdout.utf8)
    }
}
