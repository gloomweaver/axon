import AxonDaemonCore
import Foundation

public enum Status: String, CaseIterable, Codable, Sendable {
    case idle, listening, dictating, thinking, acting, confirming, stopped, error
}
public struct Snapshot: Codable, Equatable, Sendable {
    public struct Question: Codable, Equatable, Sendable {
        public let id: String, text: String
        /// What to say, and when silence becomes a no. Without a microphone there is neither.
        public var hint = "", expires: Date?
        public init(id: String, text: String, hint: String = "", expires: Date? = nil) { self.id = id; self.text = text; self.hint = hint; self.expires = expires }
    }
    public var status: Status, mode: Mode, question: Question?, last: String, heard: String, peek: String?, muted: Bool
    /// What Axon is doing and the gist of why. Empty when there is nothing to show.
    public var step: String, gist: String
    /// The task is over and `step` holds its answer, or what went wrong.
    public var done = false, failed = false
    /// The request in the person's own words, for as long as there is a step.
    public var request = ""
    public init(
        status: Status, mode: Mode, question: Question? = nil, last: String, heard: String = "", peek: String? = nil, muted: Bool, step: String = "", gist: String = ""
    ) {
        self.step = step; self.gist = gist
        self.status = status; self.mode = mode; self.question = question; self.last = last; self.heard = heard; self.peek = peek; self.muted = muted
    }
}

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
    public var muted = false { didSet { if muted != oldValue { onMute(muted) } } }
    /// Asks in the terminal. Without it, a question waits for answer().
    public var ask: ((String) async throws -> Bool)?
    public var onLog: (String) -> Void = { _ in }
    public var onPeek: (Bool) -> Void = { _ in }
    /// The person asked for the text field by voice.
    public var onType: () -> Void = {}
    /// Set by the voice pipeline.
    var onPanic: () -> Void = {}, onDictate: () -> Void = {}, onMute: (Bool) -> Void = { _ in }, hearing: Status?
    var phase = Status.thinking

    /// The macOS and Linux VMs.
    public let mac: SandboxControl, linux: SandboxControl
    private var sandbox: SandboxControl { mode == .vmLinux ? linux : mac }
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
    /// How long a question waits for a voice.
    var patience = Engine.patience
    /// True while the voice pipeline runs.
    public internal(set) var hears = false
    /// The voice pipeline has worked through all sound up to here.
    var reached = Date.distantPast
    /// When the Mac last played something.
    var played = Date.distantPast
    /// Seconds without work before a VM is suspended. 0 never suspends.
    var idleSuspend = Config.idleSuspend
    private var awake: Set<Mode> = []
    /// What speech recognition understood last. Only kept in memory.
    var heard = ""
    private var last = "", errorUntil = Date.distantPast, idle: Task<Void, Never>?
    /// The current or latest task, step by step, with the full reasoning. Only kept in memory.
    public private(set) var trail: [Activity] = []
    /// Incremented whenever `trail` changes, so observers avoid deep array comparisons.
    public private(set) var trailVersion = 0
    /// Cached gist of the active step's reasoning.
    private var cachedGist = ""
    /// The result stays readable for a moment after the task.
    private var resultUntil = Date.distantPast, failed = false

    public init(mode: Mode = .hostCurrent, sandbox: SandboxControl = Sandbox(), linux: SandboxControl = LinuxSandbox(), brain: Brain = makeBrain(), open: @escaping Connect = Engine.connect) {
        self.mode = mode; mac = sandbox; self.linux = linux; self.open = open
        agent = Agent(host: self, brain: brain)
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

    func log(_ line: String) { last = line; onLog(line) }
    public var busy: Bool { running != nil }
    public var snapshot: Snapshot {
        let now = current
        let ask = question.map { q in
            Snapshot.Question(id: q.id, text: q.text, hint: q.expires == nil ? "" : needsName(Date()) ? "Say “Axon, yes” or “no”" : "Say “yes” or “no”", expires: q.expires)
        }
        var s = Snapshot(
            status: status, mode: mode, question: ask, last: last, heard: heard, peek: mode.isVM ? sandbox.peekURL() : nil, muted: muted, step: now.step,
            gist: now.gist)
        s.done = running == nil && !now.step.isEmpty && now.step != Self.listening
        s.failed = s.done && failed
        if !now.step.isEmpty, now.step != Self.listening { s.request = trail.first?.text ?? "" }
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
        if question != nil { return .confirming }
        if running != nil { return phase }
        if muted { return .stopped }
        if Date() < errorUntil { return .error }
        return hearing ?? .idle
    }

    func target() async throws -> ToolClient {
        if mode.isVM { awake.insert(mode) }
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
    private func disconnect() async {
        let c = client
        client = nil
        await (try? c?.value)?.close()
    }
    public func setTarget(_ m: Mode) async {
        guard m != mode else { return }
        await disconnect()
        mode = m
        log("Target: \(m.rawValue)")
    }

    /// Suspends the VMs once nothing has used them for a while, also after a switch to another target.
    private func touch() {
        idle?.cancel()
        guard idleSuspend > 0 else { return }
        idle = Task { [weak self, idleSuspend] in
            do { try await Task.sleep(for: .seconds(idleSuspend)) } catch { return }
            guard let self else { return }
            if running != nil { return touch() }
            for m in awake {
                let box = m == .vmLinux ? linux : mac
                if box.inUse { continue }
                if m == mode { await disconnect() }
                awake.remove(m)
                if (try? await box.suspend()) != nil { log("Suspended the idle VM") }
            }
            if !awake.isEmpty { touch() }
        }
    }

    /// Takes a request the same way whether it was spoken or typed. A running task can only be stopped. Returns false when nothing came of the words.
    @discardableResult
    public func take(_ text: String, then: @escaping @MainActor () async -> Void = {}) -> Bool {
        if busy {
            guard text.has(#"(?i)^\W*(stop|cancel|abort|halt)\W*$"#) else { return false }
            cancel(); return true
        }
        if Intent.wantsToType(text) { onType(); return true }
        // Not awaited, so that "Axon, stop" is still heard while the task runs.
        Task {
            _ = try? await run(text); await then()
        }
        return true
    }

    /// Runs one request in the person's own words and returns the answer.
    @discardableResult
    public func run(_ text: String) async throws -> String { try await run(Intent.parse(text)) }
    /// The note goes in front of the answer.
    func run(_ intent: Intent, note: String = "") async throws -> String {
        if running != nil { throw AxonError("Axon is already working. Stop it first.") }
        phase = .thinking
        request = intent.task; self.note = note
        trail = [Activity(text: "“\(intent.task.trimmed)”")]
        cachedGist = ""
        trailVersion += 1
        let work = Task { try await perform(intent, note) }
        running = work
        defer { running = nil; touch() }
        do {
            let answer = try await work.value
            finish(answer)
            return answer
        } catch {
            if work.isCancelled { finish("Stopped"); return Self.stopped }
            fail(error)
            finish(error.localizedDescription, failed: true)
            throw error
        }
    }
    static let stopped = "Stopped."
    private func perform(_ intent: Intent, _ note: String) async throws -> String {
        if let m = intent.mode { await setTarget(m) }
        if intent.reset { try await reset(); return "The sandbox is clean." }
        if intent.task.isEmpty { return "Now using \(mode.rawValue)." }
        if !note.isEmpty { log(note) }
        let answer = (note.isEmpty ? "" : note + " ") + (try await agent.run(intent.task))
        log(answer)
        return answer
    }
    public func fail(_ e: Error) { errorUntil = Date(timeIntervalSinceNow: 4); log("Error: \(e.localizedDescription)") }

    /// Speech goes straight into the focused field, always on the current display.
    public func dictate(_ text: String) async throws {
        let own = mode == .hostCurrent ? nil : try await open(.hostCurrent, sandbox)
        let r: ToolOutput
        do {
            let c = if let own { own } else { try await target() }
            r = try await c.call("type_focused", ["text": text.replacing(#"[\r\n]+"#, with: " ")])
        } catch { await own?.close(); throw error }
        await own?.close()
        if r.isError { throw AxonError(r.text) }
    }
    public func toggleDictation() { muted = false; onDictate() }

    func confirm(_ text: String) async throws -> Bool {
        if let ask { return try await ask(text) }
        let id = UUID().uuidString
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { k in
                if Task.isCancelled { return k.resume(throwing: CancellationError()) }
                question = OpenQuestion(id: id, text: text, reply: k)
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

    /// Ends the current task and nothing else.
    public func cancel() {
        guard let running else { return }
        running.cancel(); log("Stopped")
    }

    /// Stops the agent first, then everything it started.
    public func panic() async {
        muted = true
        onPanic()
        let work = running
        work?.cancel()
        if let q = question { take(q.id)?.resume(throwing: CancellationError()) }
        log("Stopped")
        await disconnect()
        if mode.isVM { do { try await sandbox.suspend() } catch { fail(error) } }
        _ = try? await work?.value
    }

    private func reset() async throws {
        await disconnect()
        agent.forget()
        try await sandbox.reset()
    }

    func ownTools() -> [Tool] {
        func tool(_ n: String, _ d: String, _ p: JSON = [:], _ required: [String] = []) -> Tool { Tool(name: n, description: d, schema: ["type": "object", "properties": p, "required": required]) }
        let target = tool(
            "set_target", "Switch where actions run: host_current (this screen), host_virtual (hidden display on this Mac), vm_macos or vm_linux (sandbox). Use it only when the user asks.",
            ["mode": ["type": "string", "enum": Mode.allCases.map(\.rawValue)] as JSON], ["mode"])
        let web = Online.works(in: mode) ? [Online.tool, FullScreen.tool] : []
        guard mode.isVM else { return [target] + web }
        // Linux windows are on the Mac's screen already, so there is nothing to peek at.
        return [
            target, tool("sandbox_reset", "Delete the sandbox VM and start a clean one. Use it only when the user asks."),
            tool("sandbox_list_shared_files", "List the files shared between this Mac and the sandbox."),
        ]
            + web + (mode == .vmMacOS ? [tool("sandbox_peek", "Show or hide the sandbox screen for the user.", ["visible": ["type": "boolean"]], ["visible"])] : [])
    }
    func callOwn(_ name: String, _ args: JSON) async throws -> ToolOutput {
        switch name {
        case "set_target":
            guard let m = (args["mode"] as? String).flatMap(Mode.init) else { return ToolOutput("Unknown mode. Use one of \(Mode.allCases.map(\.rawValue).joined(separator: ", ")).", isError: true) }
            await setTarget(m)
            return ToolOutput("Target is now \(m.rawValue).")
        case "find_online": return try await online.open(args, on: try await target())
        case "full_screen": return try await FullScreen.set(args["on"] as? Bool ?? true, on: try await target())
        case "sandbox_reset": try await reset(); return ToolOutput("The sandbox is clean.")
        case "sandbox_peek": let v = args["visible"] as? Bool == true; onPeek(v); return ToolOutput(v ? "Peek is open." : "Peek is closed.")
        case "sandbox_list_shared_files": return ToolOutput(try await sandbox.sharedFiles())
        default: return ToolOutput("There is no tool named \(name).", isError: true)
        }
    }

    public func close() async {
        idle?.cancel()
        running?.cancel()
        await disconnect()
        Shell.killAll()
    }
}

/// Lets other programs of this user see and drive a running Axon over a private Unix socket.
public final class ControlServer {
    private let server: HTTPServer
    public init(_ engine: Engine, path: String = Config.controlSocket) async throws {
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if (try? await Self.request("GET", "/status", path: path)) != nil { throw AxonError("Axon is already running.") }
        server = HTTPServer(address: .unix(path: path)) { method, route, body in
            let j = (try? JSONSerialization.jsonObject(with: body)) as? JSON ?? [:]
            let done = DispatchSemaphore(value: 0)
            var reply: (Int, Data) = (500, Data())
            Task { @MainActor in
                reply = await Self.answer(engine, "\(method) \(route)", j); done.signal()
            }
            done.wait() // each connection has its own thread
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
        case "POST /dictate": e.toggleDictation(); return ok()
        case "POST /answer": return ok(e.answer(j["id"] as? String ?? "", j["yes"] as? Bool == true))
        case "POST /target":
            guard let m = (j["mode"] as? String).flatMap(Mode.init), !e.busy else { return ok(false) }
            await e.setTarget(m); return ok()
        case "POST /task":
            guard !e.busy else { return ok(false) }
            Task { _ = try? await e.run(j["text"] as? String ?? "") } // run() records its own errors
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
