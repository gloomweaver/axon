import AxonDaemonCore
import Foundation

public enum Status: String, CaseIterable, Codable, Sendable {
    case idle, listening, dictating, thinking, acting, confirming, stopped, error
}
public struct Snapshot: Codable, Equatable, Sendable {
    public struct Question: Codable, Equatable, Sendable { public let id: String, text: String }
    public var status: Status, mode: Mode, question: Question?, last: String, heard: String, peek: String?, muted: Bool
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
    /// While Axon itself plays a recording of a request, which it would obey otherwise.
    public var deaf = false
    /// Asks in the terminal. Without it, a question waits for answer().
    public var ask: ((String) async throws -> Bool)?
    public var onLog: (String) -> Void = { _ in }
    public var onPeek: (Bool) -> Void = { _ in }
    /// Set by the voice pipeline.
    var onPanic: () -> Void = {}, onDictate: () -> Void = {}, hearing: Status?
    var phase = Status.thinking

    /// Where requests are recorded. Nil records nothing.
    public var traces: TraceStore?
    /// What Axon remembers. Nil remembers nothing.
    public var memories: MemoryStore?

    /// The macOS and Linux VMs.
    public let mac: SandboxControl, linux: SandboxControl
    private var sandbox: SandboxControl { mode == .vmLinux ? linux : mac }
    private let open: Connect
    private var agent: Agent!
    private var client: Task<ToolClient, Error>?
    private var running: Task<String, Error>?
    private var question: (id: String, text: String, reply: CheckedContinuation<Bool, Error>)?
    /// Seconds without work before a VM is suspended. 0 never suspends.
    public var idleSuspend = Config.idleSuspend { didSet { if !awake.isEmpty { touch() } } }
    private var awake: Set<Mode> = []
    /// What speech recognition understood last. Only kept in memory.
    var heard = ""
    private var last = "", errorUntil = Date.distantPast, idle: Task<Void, Never>?

    public init(mode: Mode = .hostCurrent, sandbox: SandboxControl = Sandbox(), linux: SandboxControl = LinuxSandbox(), brain: Brain = Ollama(), open: @escaping Connect = Engine.connect) {
        self.mode = mode; mac = sandbox; self.linux = linux; self.open = open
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

    var remembers: Bool { memories?.isOn == true }
    func recall(_ task: String, at place: Memory.Place?, except given: [Memory]) async -> [Memory] {
        guard let memories else { return [] }
        let known = Set(given.map(\.id)), room = Memory.room - given.reduce(0) { $0 + $1.line.count }, most = Memory.most - given.count
        return most > 0 ? await Task.detached { memories.find(task, at: place, room: room, most: most, except: known) }.value : []
    }
    func log(_ line: String) { last = line; onLog(line) }
    public var busy: Bool { running != nil }
    public var snapshot: Snapshot {
        Snapshot(status: status, mode: mode, question: question.map { .init(id: $0.id, text: $0.text) }, last: last, heard: heard, peek: mode.isVM ? sandbox.peekURL() : nil, muted: muted)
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
        do { return try await opening.value } catch { if client == opening { client = nil }; throw error } // a failed start must not be remembered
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

    /// Runs one request in the person's own words and returns the answer.
    /// `byPerson` is false when another program sent it. Such a request cannot change the memories.
    @discardableResult
    public func run(_ text: String, spoken: Bool = false, sound: PCM = [], byPerson: Bool = true) async throws -> String {
        if running != nil { throw AxonError("Axon is already working. Stop it first.") }
        phase = .thinking
        let work = Task { try await Trace.record(text, spoken: spoken, sound: sound, in: traces) { try await perform(text, byPerson) } }
        running = work
        defer { running = nil; touch() }
        do { return try await work.value } catch {
            if work.isCancelled { return "Stopped." }
            fail(error)
            throw error
        }
    }
    private func perform(_ text: String, _ byPerson: Bool) async throws -> String {
        if byPerson, memories != nil, let answer = try await talk(text) {
            log(answer)
            return answer
        }
        let intent = Intent.parse(text)
        if let m = intent.mode { await setTarget(m) }
        if intent.reset { try await reset(); return "The sandbox is clean." }
        Trace.note(
            .route, "Step by step, with \(ModelRecord.load().model(Config.model, for: .thinking))",
            "On \(mode.rawValue), \(intent.mode == nil ? "which was chosen before" : "which the request names"). Thinking is \(Config.think ? "on" : "off").")
        if intent.task.isEmpty { return "Now using \(mode.rawValue)." }
        previous = (intent.task, Date())
        let answer = try await agent.run(intent.task)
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
        let asked = Date(), yes = try await wait(for: text)
        Trace.note(.question, yes ? "Allowed" : "Not allowed", text, took: -asked.timeIntervalSinceNow)
        return yes
    }
    private func wait(for text: String) async throws -> Bool {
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

    /// Ends the current task and nothing else.
    public func cancel() { running?.cancel() }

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
        agent.forget(); previous = nil; unclear = nil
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
        await disconnect()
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
