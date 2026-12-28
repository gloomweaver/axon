import AxonDaemonCore
import Foundation

/// Coding agents that use Axon's tools through `axon mcp`. They bring their own model, so nothing here needs one.
///
/// Axon does one thing at a time. The person always comes first: their own request, their choice of target and the stop shortcut
/// take Axon back at once. Among coding agents, the one that has Axon keeps it until it has been quiet for a minute.
@MainActor
final class Visitors {
    private final class Visit {
        let id: String, name: String, start: Mode, agent: Agent
        var mode: Mode, last = Date()
        /// The person let this agent out of the sandbox, or said no after stopping it.
        var allowedOnHost = false, refused = false
        init(id: String, name: String, start: Mode, agent: Agent) { self.id = id; self.name = name; self.start = start; mode = start; self.agent = agent }
    }
    private struct NoModel: Brain {
        func chat(_: [Message], tools _: [Tool]) async throws -> Message { throw AxonError("A coding agent brings its own model.") }
        func look(_: String, _: String) async throws -> String { throw AxonError("A coding agent brings its own model.") }
    }

    private unowned let engine: Engine
    private var visits: [String: Visit] = [:]
    private var holder: Visit?
    /// The person's own target, for when the agent is done.
    private var home: Mode?
    private var paused = false, yielding = false, expiry: Task<Void, Never>?
    /// True during a call.
    private(set) var working = false
    /// Seconds: how long a quiet agent keeps others out, how long its session lasts, and how long a question waits.
    var turn = 60.0, session = 1800.0, patience = 120.0

    init(_ engine: Engine) { self.engine = engine }

    /// True while a coding agent has Axon, also between its calls.
    var present: Bool { holder != nil }

    /// The name of the agent behind the current call, for the question the person sees.
    var asking: String? { working ? holder?.name : nil }

    func call(session id: String, client: String, start: Mode, tool: String, args: JSON) async -> ToolOutput {
        func no(_ why: String) -> ToolOutput { ToolOutput(why, isError: true) }
        guard !id.isEmpty else { return no("The session is missing.") }
        guard AxonMCP.names.contains(tool) else { return no("There is no tool named \(tool).") }
        if yielding || engine.busy && !working { return no("Axon is working on the user's own request. Try again when it is done.") }
        if let h = holder, h.id != id, working || Date().timeIntervalSince(h.last) < turn { return no("\(h.name) is using Axon now. Try again in a minute.") }
        if working { return no("Axon does one call at a time. Wait for the last one.") }

        visits = visits.filter { Date().timeIntervalSince($0.value.last) < 86_400 || $0.value === holder }
        // The name comes from the client, so it must not be able to write a question of its own.
        let name = client.filter { $0.isASCII && ($0.isLetter || $0.isNumber || " -_.".contains($0)) }.prefix(30).trimmingCharacters(in: .whitespaces)
        let v = visits[id] ?? Visit(id: id, name: name.isEmpty ? "a coding agent" : name, start: start, agent: Agent(host: engine, brain: NoModel(), coder: NoModel(), programs: ProgramStore()))
        visits[id] = v
        if holder !== v {
            if holder == nil { home = engine.mode }
            holder?.agent.forget()
            holder = v
        }
        working = true
        var out = no("")
        do { try await engine.lend { out = try await self.perform(v, tool, args) } } catch is CancellationError {
            out = no(paused ? "The user stopped Axon. Ask them before you go on." : "The user took Axon back for something else. Ask them, or try again later.")
        } catch { out = no(error.localizedDescription) }
        working = false
        v.last = Date()
        expire()
        return out
    }

    private func perform(_ v: Visit, _ tool: String, _ args: JSON) async throws -> ToolOutput {
        if paused {
            if v.refused { throw AxonError("The user stopped Axon. Ask them before you go on.") }
            guard try await engine.confirm("Go on, although you stopped everything") else {
                v.refused = true
                throw AxonError("The user stopped Axon and does not want it to go on.")
            }
            paused = false
        }
        if Date().timeIntervalSince(v.last) > session, v.mode != v.start || !v.mode.isVM {
            v.mode = v.start; v.allowedOnHost = false; v.last = Date()
            throw AxonError("This session was quiet for so long that it starts over on \(v.start.rawValue). Call set_target if you need another target.")
        }
        if tool == "set_target" {
            guard let m = (args["mode"] as? String).flatMap(Mode.init) else { throw AxonError("Unknown mode. Use one of \(Mode.allCases.map(\.rawValue).joined(separator: ", ")).") }
            try await allow(v, m)
            await engine.use(m)
            v.mode = m; v.agent.forget()
            if !m.isVM { try await open(m) } // a missing permission shows now, not in the middle of the work
            return ToolOutput("Target is now \(m.rawValue).")
        }
        try await allow(v, v.mode)
        await engine.use(v.mode)
        if !v.mode.isVM, tool == "run_shell" || tool == "sandbox_reset" {
            throw AxonError("\(tool) works only in a sandbox, and the target is \(v.mode.rawValue)." + (tool == "run_shell" ? " For commands on this Mac use your own shell." : ""))
        }
        engine.log("\(v.name): \(tool) \(json(args))")
        if tool == "sandbox_reset" { v.agent.forget(); return try await engine.callOwn(tool, args) }
        try await open(v.mode)
        var out = try await v.agent.perform(tool, args, try await engine.target().listTools())
        if tool == "get_ui_tree", out.structured?["empty"] as? Bool == true { out.text += "\nThis window describes nothing to screen readers. Use screenshot to see it." }
        if tool != "get_ui_tree", let now = out.screen?.text { out.text += "\n\nThe screen now:\n\(now)" }
        return out
    }
    /// A coding agent starts in the sandbox. Only the person, in Axon itself, lets it out.
    private func allow(_ v: Visit, _ m: Mode) async throws {
        if m.isVM { v.allowedOnHost = false; return }
        if v.allowedOnHost { return }
        guard try await engine.confirm(m == .hostVirtual ? "Use apps on this Mac, on a hidden display" : "Use this Mac's screen, mouse and keyboard") else {
            throw AxonError("The user did not let you act on this Mac. The target is still \(v.mode.rawValue). Do not try it another way.")
        }
        v.allowedOnHost = true
    }
    private func open(_ m: Mode) async throws {
        do { _ = try await engine.target() } catch {
            // Shows the system's own dialog, with a button to the right settings.
            if m == .hostCurrent, !Accessibility.trusted { Accessibility.askForPermission() }
            throw error
        }
    }

    /// The stop shortcut. The agents stay out until the person says yes.
    func stop() { if holder != nil { paused = true; for v in visits.values { v.refused = false } } }

    /// Gives Axon back to the person, on the target they had.
    func yield() async {
        guard let h = holder, !yielding else { return }
        yielding = true
        defer { yielding = false }
        if working { await engine.interrupt() }
        h.agent.forget()
        holder = nil
        if let home { await engine.use(home) }
        home = nil
    }
    func end(_ id: String) async {
        if holder?.id == id { await yield() }
        visits[id] = nil
    }
    private func expire() {
        expiry?.cancel()
        expiry = Task { [weak self, session] in
            do { try await Task.sleep(for: .seconds(session)) } catch { return }
            if let self, !working { await yield() }
        }
    }
}
