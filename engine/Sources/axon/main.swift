import AppKit
import AxonEngine

let usage = """
    axon [--target MODE] ["task"]    run one task, or start a prompt
    axon --profile NAME ["task"]     the same, in a sandbox that sees only what the profile shares
    axon profile ...                 make and change profiles, see: axon profile --help
    axon skills                      list what Axon learned. In the prompt, "learn how I ..." records and "done" ends it
    axon listen                      show what the microphone and the wake word hear, without recording
    axon models [download]           show the models Axon needs, or download the missing ones
    axon mcp [--target MODE]         give a coding agent Axon's tools, over stdin and stdout
    axon vm init [--linux] [--force] build the sandbox image once
    axon vm start [--window]         start the macOS sandbox, optionally with its own window
    axon vm suspend|reset|delete|status|peek

    MODE: \(Mode.allCases.map(\.rawValue).joined(separator: ", ")) (host, virtual, vm and linux also work)
    """

func flag(_ n: String) -> Bool { if let i = args.firstIndex(of: n) { args.remove(at: i); return true }; return false }
func option(_ n: String) throws -> String? {
    guard let i = args.firstIndex(of: n) else { return nil }
    guard i + 1 < args.count else { throw AxonError("\(n) needs a value.") }
    defer { args.removeSubrange(i...(i + 1)) }
    return args[i + 1]
}
var args = Array(CommandLine.arguments.dropFirst())

func vm(_ command: String?, force: Bool, window: Bool, linux: Bool) async throws {
    if linux {
        let box = LinuxSandbox()
        switch command {
        case "init": return try await LinuxInit.run(force: force) { print($0) }
        case "start": return try await box.boot()
        case "suspend": return try await box.suspend()
        case "reset": return try await box.reset()
        case "delete": return try await box.destroy()
        case "status": return print(await box.running() ? "running" : "stopped")
        default: throw AxonError(usage)
        }
    }
    let box = Sandbox()
    switch command {
    case "init": try await VMInit.run(force: force) { print($0) }
    case "start": print(try await (window ? box.display(visible: true) : box.start()).url)
    case "suspend": try await box.suspend()
    case "reset": try await box.reset(); print("clean")
    case "delete": try await box.destroy()
    case "status": print(try await box.state())
    case "peek":
        guard try await box.state() == .running, let u = box.peekURL().flatMap(URL.init) else { throw AxonError("The sandbox is not running headless.") }
        NSWorkspace.shared.open(u)
    default: throw AxonError(usage)
    }
}

/// Shows how well the wake word hears the person. Nothing is stored.
func listen() async throws {
    print("Starting...")
    let (phrase, head) = WakeStore().current
    let ears = try ModelEars(head), recognizer = try await startRecognizer(Config.speech) { print($0) }
    (recognizer as? Whisper)?.phrase = phrase
    defer { recognizer.stop() }
    print("Say \"\(phrase.text)\" a few times, with a pause after each. Control-C ends this.\n\nlevel  voice  wake   heard as")
    var speech: PCM = [], before: [PCM] = [], quiet = 0, loud = 0, voice: Float = 0, wake: Float = 0, silent = 0
    for try await c in Microphone().chunks() {
        let v = try ears.voice(c), w = try ears.wake(c), peak = c.map { abs(Int($0)) }.max() ?? 0
        silent = peak == 0 ? silent + 1 : 0
        if silent == 50 { print("The microphone gives only silence. Allow it for this terminal in System Settings, Privacy & Security, Microphone.") }
        if speech.isEmpty, v <= 0.5 {
            before = before.suffix(5) + [c]
            continue
        }
        if speech.isEmpty { speech = before.flatMap { $0 } }
        speech += c
        loud = max(loud, peak); voice = max(voice, v); wake = max(wake, w); quiet = v > 0.5 ? 0 : quiet + 1
        guard quiet >= 9 || speech.count > 160_000 else { continue }
        let text = try await recognizer.transcribe(speech)
        print(String(format: "%4d%%  %4.2f   %4.2f   ", loud * 100 / 32768, voice, wake) + text)
        speech = []; before = []; quiet = 0; loud = 0; voice = 0; wake = 0
    }
}

/// Reads a line without blocking the main thread, which the tools need.
@MainActor func models(download: Bool) async throws {
    let store = ModelStore()
    await store.check()
    for s in store.specs {
        let state =
            switch store.states[s.name] {
            case .ready: "ready"
            case .missing: s.optional ? "missing, optional" : "missing"
            default: "unknown"
            }
        print("\(s.name.padding(toLength: 30, withPad: " ", startingAt: 0)) \(ModelStore.amount(s.size))  \(s.license), \(state)")
    }
    if let p = store.problem { print(p) }
    if store.missing.isEmpty { return }
    print("To download: \(ModelStore.amount(store.total - store.done)). Free on this Mac: \(ModelStore.amount(store.freeSpace)).")
    guard download else { return }
    store.download()
    var shown = ""
    while store.busy {
        let now = "\(store.current ?? "")  \(ModelStore.amount(store.done)) of \(ModelStore.amount(store.total))"
        if now != shown { print(now); shown = now }
        try await Task.sleep(for: .milliseconds(500))
    }
    if let p = store.problem { throw AxonError(p) }
    print("All models are here.")
}

func line(_ prompt: String) async -> String? {
    await withCheckedContinuation { k in
        DispatchQueue.global().async {
            print(prompt, terminator: ""); fflush(stdout); k.resume(returning: readLine())
        }
    }
}

@MainActor func main() async throws {
    if args.first == "profile" { return try await profileCommand(Array(args.dropFirst())) }
    if flag("--help") || flag("-h") { return print(usage) }
    let force = flag("--force"), window = flag("--window"), linux = flag("--linux")
    if args == ["listen"] { return try await listen() }
    if args == ["models"] || args == ["models", "download"] { return try await models(download: args.count == 2) }
    if args == ["skills"] {
        for s in SkillStore().all() { print("\(s.name)\n" + s.steps.enumerated().map { "  \($0 + 1). \($1.summary)" }.joined(separator: "\n")) }
        return
    }
    if args.first == "vm" { return try await vm(args.dropFirst().first, force: force, window: window, linux: linux) }
    let mcp = args.first == "mcp"
    let profile = try option("--profile"), target = try option("--target") ?? option("-t")
    if profile != nil, target != nil { throw AxonError("A profile has its own target, so leave out --target.") }
    let name = target ?? (mcp ? "vm_macos" : "host_current")
    guard let mode = Mode.parse(name) else { throw AxonError("Unknown target \(name). Use one of \(Mode.allCases.map(\.rawValue).joined(separator: ", ")).") }
    if mcp {
        guard args == ["mcp"] else { throw AxonError(usage) }
        return await withCheckedContinuation { k in
            Thread.detachNewThread {
                AxonMCP.serve(start: mode); k.resume()
            }
        }
    }
    let engine = Engine(mode: mode)
    engine.traces = .shared; engine.memories = .shared
    engine.onLog = { FileHandle.standardError.write(Data("  \($0)\n".utf8)) }
    engine.ask = { q in (await line("\(q)\nAllow? [y/N] "))?.lowercased().hasPrefix("y") ?? false }
    engine.askText = { q in await line("\(q) ") }
    signal(SIGINT, SIG_IGN)
    let stop = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
    stop.setEventHandler {
        MainActor.assumeIsolated {
            if engine.busy {
                Task {
                    await engine.panic(); engine.muted = false
                }
            } else {
                exit(130)
            }
        }
    }
    stop.resume()
    func close() async {
        await engine.close()
        if let f = TraceStore.shared.failure { FileHandle.standardError.write(Data("This was not recorded. \(f)\n".utf8)) }
    }
    if let profile { try await engine.setProfile(profile) }
    if !args.isEmpty {
        do {
            print(try await engine.run(args.joined(separator: " ")))
            try await engine.voice.quiet() // it may still be reading something aloud
        } catch { await close(); throw error }
        return await close()
    }
    while let l = await line("axon> "), l != "exit" {
        if l.isEmpty { continue }
        do { print(try await engine.run(l)) } catch { print("Error: \(error.localizedDescription)") }
    }
    await engine.close()
}

NSApplication.shared.setActivationPolicy(.prohibited)
Task { @MainActor in
    do { try await main(); exit(0) } catch { FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8)); exit(1) }
}
// The run loop keeps the list of running apps current and draws highlights.
NSApplication.shared.run()
