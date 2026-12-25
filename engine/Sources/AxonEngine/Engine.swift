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
    }
    public var status: Status, mode: Mode, question: Question?, last: String, heard: String, peek: String?, muted: Bool
    /// Axon is saying something.
    public var speaking = false
    public init(status: Status, mode: Mode, question: Question? = nil, last: String, heard: String = "", peek: String? = nil, muted: Bool) {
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
    public var muted = false
    /// Asks in the terminal. Without it, a question waits for answer().
    public var ask: ((String) async throws -> Bool)?
    public var onLog: (String) -> Void = { _ in }
    public var onPeek: (Bool) -> Void = { _ in }
    /// Set by the voice pipeline.
    var onPanic: () -> Void = {}, onDictate: () -> Void = {}, hearing: Status?
    var phase = Status.thinking

    public let settings: Settings, voice: Voice
    /// The request that runs now was spoken, so its answer is spoken too.
    private(set) var aloud = false
    /// The request has read something aloud already.
    private var hasRead = false

    /// The macOS and Linux VMs.
    public let mac: SandboxControl, linux: SandboxControl
    private var sandbox: SandboxControl { mode == .vmLinux ? linux : mac }
    private let open: Connect
    private(set) var agent: Agent!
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

    public init(
        mode: Mode = .hostCurrent, sandbox: SandboxControl = Sandbox(), linux: SandboxControl = LinuxSandbox(), brain: Brain = Ollama(), settings: Settings? = nil, speaker: Speaker? = nil,
        open: @escaping Connect = Engine.connect
    ) {
        let settings = settings ?? Settings()
        self.settings = settings; voice = Voice(speaker ?? SystemSpeaker(), settings)
        self.mode = mode; mac = sandbox; self.linux = linux; self.open = open
        agent = Agent(host: self, brain: brain)
        addSettings()
    }

    /// Opens the client for each target.
    public static func connect(_ mode: Mode, _ sandbox: SandboxControl) async throws -> ToolClient {
        switch mode {
        case .hostCurrent:
            // Without this the model could open apps but not see them, and would look for a way around.
            guard Accessibility.trusted else { throw AxonError("Axon needs the Accessibility permission. Switch it on in System Settings, Privacy & Security, Accessibility.") }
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
        let ask = question.map { q in
            Snapshot.Question(id: q.id, text: q.text, hint: q.expires == nil ? "" : needsName(Date()) ? "Say “Axon, yes” or “no”" : "Say “yes” or “no”", expires: q.expires)
        }
        var s = Snapshot(status: status, mode: mode, question: ask, last: last, heard: heard, peek: mode.isVM ? sandbox.peekURL() : nil, muted: muted)
        s.speaking = voice.active
        return s
    }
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
                if m == mode { await disconnect() }
                awake.remove(m)
                if (try? await box.suspend()) != nil { log("Suspended the idle VM") }
            }
            if !awake.isEmpty { touch() }
        }
    }

    /// Runs one request in the person's own words and returns the answer. `aloud` also speaks the answer, unless the person
    /// switched that off. A request that ends in "read it aloud" is read in any case.
    @discardableResult
    public func run(_ text: String, aloud: Bool = false) async throws -> String {
        if let change = settings.hear(text) {
            let said = change()
            log(said)
            if aloud, !voice.active, settings["answers"] == "on", question == nil { voice.say(said) }
            return said
        }
        return try await run(Intent.parse(text), aloud: aloud)
    }
    /// The note goes in front of the answer.
    func run(_ intent: Intent, aloud: Bool = false, note: String = "") async throws -> String {
        if running != nil { throw AxonError("Axon is already working. Stop it first.") }
        voice.stop()
        phase = .thinking
        self.aloud = aloud; hasRead = false
        request = intent.task; self.note = note
        let work = Task { try await perform(intent, note) }
        running = work
        defer { running = nil; touch() }
        do {
            let result = try await work.value
            if work.isCancelled { return Self.stopped }
            if aloud, !hasRead { answer(result) }
            return result
        } catch {
            if work.isCancelled { return Self.stopped }
            fail(error)
            if aloud { answer(error.localizedDescription) }
            throw error
        }
    }
    /// Speaks a short version of an answer, when the person wants that.
    private func answer(_ text: String) {
        guard settings["answers"] == "on", question == nil else { return }
        voice.say(agent.private ? "The answer is on the screen." : Speakable.short(text))
    }
    /// Ends what Axon is saying and nothing else.
    public func hush() { voice.stop() }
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
        // What Axon says must not be heard as the answer, so it finishes first, and nothing is said while a question is open.
        try await voice.quiet()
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

    /// Ends the current task and what Axon is saying, or with `whole` false only the latter.
    public func cancel(whole: Bool = true) {
        voice.stop()
        guard whole, let running else { return }
        running.cancel(); log("Stopped")
    }

    /// Stops the agent first, then everything it started.
    public func panic() async {
        muted = true
        voice.stop()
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
        let common = [
            tool(
                "speak", "Read text aloud to the user. Use it only when the user asks to hear something, such as \"read it aloud\". Put everything they should hear in text, in its own language.",
                ["text": ["type": "string"]], ["text"]),
            tool(
                "change_setting", "Change one of Axon's own settings. Use it only when the user asks for that. Values: \(settings.forModel)",
                ["name": ["type": "string", "enum": settings.list.filter(\.byModel).map(\.id)] as JSON, "value": ["type": "string"]], ["name", "value"]),
        ]
        guard mode.isVM else { return [target] + common }
        // Linux windows are on the Mac's screen already, so there is nothing to peek at.
        return [
            target
        ] + common + [
            tool("sandbox_reset", "Delete the sandbox VM and start a clean one. Use it only when the user asks."),
            tool("sandbox_list_shared_files", "List the files shared between this Mac and the sandbox."),
        ]
            + (mode == .vmMacOS ? [tool("sandbox_peek", "Show or hide the sandbox screen for the user.", ["visible": ["type": "boolean"]], ["visible"])] : [])
    }
    func callOwn(_ name: String, _ args: JSON) async throws -> ToolOutput {
        switch name {
        case "set_target":
            guard let m = (args["mode"] as? String).flatMap(Mode.init) else { return ToolOutput("Unknown mode. Use one of \(Mode.allCases.map(\.rawValue).joined(separator: ", ")).", isError: true) }
            await setTarget(m)
            return ToolOutput("Target is now \(m.rawValue).")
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
        voice.stop()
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
        case "POST /hush": e.hush(); return ok()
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
