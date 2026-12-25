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
    }
    public var status: Status, mode: Mode, question: Question?, last: String, heard: String, peek: String?, muted: Bool
    public var recording: Recording?, draft: Skill?
    public init(status: Status, mode: Mode, question: Question? = nil, last: String, heard: String = "", peek: String? = nil, muted: Bool) {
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
    public var muted = false
    /// Asks in the terminal. Without it, a question waits for answer().
    public var ask: ((String) async throws -> Bool)?
    /// The same for a question that wants a text.
    public var askText: ((String) async throws -> String?)?
    public var onLog: (String) -> Void = { _ in }
    public var onPeek: (Bool) -> Void = { _ in }
    /// Set by the voice pipeline.
    var onPanic: () -> Void = {}, onDictate: () -> Void = {}, hearing: Status?
    var phase = Status.thinking
    public let skills: SkillStore
    /// A recorded skill that waits for the person to check and save it.
    public internal(set) var draft: Skill?
    var recording: Recording?, recordingWatch: Task<Void, Never>?

    /// The macOS and Linux VMs.
    public let mac: SandboxControl, linux: SandboxControl
    private var sandbox: SandboxControl { mode == .vmLinux ? linux : mac }
    private let open: Connect
    private var agent: Agent!
    private var client: Task<ToolClient, Error>?
    private var running: Task<String, Error>?
    private var question: (id: String, text: String, reply: CheckedContinuation<Bool, Error>)?
    private var blank: (id: String, text: String, reply: CheckedContinuation<String?, Error>)?
    /// Seconds without work before a VM is suspended. 0 never suspends.
    var idleSuspend = Config.idleSuspend
    private var awake: Set<Mode> = []
    /// What speech recognition understood last. Only kept in memory.
    var heard = ""
    private var last = "", errorUntil = Date.distantPast, idle: Task<Void, Never>?

    public init(
        mode: Mode = .hostCurrent, sandbox: SandboxControl = Sandbox(), linux: SandboxControl = LinuxSandbox(), brain: Brain = Ollama(), skills: SkillStore = SkillStore(),
        open: @escaping Connect = Engine.connect
    ) {
        self.mode = mode; mac = sandbox; self.linux = linux; self.open = open; self.skills = skills
        agent = Agent(host: self, brain: brain)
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
        var s = Snapshot(
            status: status, mode: mode, question: question.map { .init(id: $0.id, text: $0.text) } ?? blank.map { .init(id: $0.id, text: $0.text, wantsText: true) }, last: last, heard: heard,
            peek: mode.isVM ? sandbox.peekURL() : nil, muted: muted)
        s.recording = recording; s.draft = draft
        return s
    }
    private var status: Status {
        if question != nil || blank != nil { return .confirming }
        if running != nil { return phase }
        if muted { return .stopped }
        if Date() < errorUntil { return .error }
        return hearing ?? (recording == nil ? .idle : .recording)
    }

    func target() async throws -> ToolClient {
        if mode.isVM { awake.insert(mode) }
        touch()
        if let client { return try await client.value }
        let opening = Task { try await open(mode, sandbox) }
        client = opening
        do { return try await opening.value } catch { if client == opening { client = nil }; throw error } // a failed start must not be remembered
    }
    private func disconnect() async {
        let c = client
        client = nil
        await (try? c?.value)?.close()
    }
    public func setTarget(_ m: Mode) async {
        guard m != mode, recording == nil else { return }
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
            if running != nil || recording != nil { return touch() }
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

    /// Runs one request in the person's own words and returns the answer.
    @discardableResult
    public func run(_ text: String) async throws -> String {
        if running != nil { throw AxonError("Axon is already working. Stop it first.") }
        phase = .thinking
        let work = Task { try await perform(text) }
        running = work
        defer { running = nil; touch() }
        do { return try await work.value } catch {
            if work.isCancelled { return "Stopped." }
            fail(error)
            throw error
        }
    }
    private func perform(_ text: String) async throws -> String {
        if recording != nil, let answer = try await skillAnswer(text) { log(answer); return answer }
        let intent = Intent.parse(text)
        if let m = intent.mode { await setTarget(m) }
        if intent.reset { try await reset(); return "The sandbox is clean." }
        if intent.task.isEmpty { return "Now using \(mode.rawValue)." }
        let answer = if let a = try await skillAnswer(intent.task) { a } else { try await agent.run(intent.task) }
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
                question = (id, text, k)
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

    /// Ends the current task and nothing else.
    public func cancel() { running?.cancel() }

    /// Stops the agent first, then everything it started.
    public func panic() async {
        muted = true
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
        await disconnect()
        agent.forget()
        try await sandbox.reset()
    }

    func ownTools() -> [Tool] {
        func tool(_ n: String, _ d: String, _ p: JSON = [:], _ required: [String] = []) -> Tool { Tool(name: n, description: d, schema: ["type": "object", "properties": p, "required": required]) }
        let target = tool(
            "set_target", "Switch where actions run: host_current (this screen), host_virtual (hidden display on this Mac), vm_macos or vm_linux (sandbox). Use it only when the user asks.",
            ["mode": ["type": "string", "enum": Mode.allCases.map(\.rawValue)] as JSON], ["mode"])
        guard mode.isVM else { return [target] }
        // Linux windows are on the Mac's screen already, so there is nothing to peek at.
        return [
            target, tool("sandbox_reset", "Delete the sandbox VM and start a clean one. Use it only when the user asks."),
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
        case "POST /answer":
            if let t = j["text"] as? String { return ok(e.fill(j["id"] as? String, t)) }
            return ok(e.answer(j["id"] as? String ?? "", j["yes"] as? Bool == true))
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
