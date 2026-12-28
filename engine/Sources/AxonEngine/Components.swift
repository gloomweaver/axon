import AppKit

/// Something Axon works with but does not bring along: a program, or the image of a sandbox.
public struct Component: Identifiable, Sendable {
    public let id: String, purpose: String
    /// What installing does, for the person to read first.
    public let plan: String
    let isHere: @Sendable () async -> Bool
    /// Reports its progress in short lines. Nil when it can only be installed by hand, as the page explains.
    var install: (@Sendable (_ log: @escaping @Sendable (String) -> Void) async throws -> Void)?
    public var page: URL?
    public var byHand: Bool { install == nil }

    public static let list: [Component] = [
        .init(id: "Ollama", purpose: "Runs the language models", plan: "Runs: brew install --cask ollama-app", isHere: { OllamaLibrary.isInstalled }, install: brew("--cask", "ollama-app")),
        .init(id: "whisper.cpp", purpose: "Turns speech into text", plan: "Runs: brew install whisper-cpp", isHere: { has("whisper-server") }, install: brew("whisper-cpp")),
        .init(id: "Tart", purpose: "Runs the sandboxes", plan: "Runs: brew install openai/tools/tart", isHere: { has("tart") }, install: brew("openai/tools/tart")),
        .init(
            id: "macOS sandbox", purpose: "A separate Mac for Axon to work in", plan: "Downloads about 34 GB and needs about 40 GB on disk. It needs Tart.",
            isHere: { await image(VMConfig().base) }, install: { log in try await VMInit.run(log: log) }),
        .init(
            id: "Linux sandbox", purpose: "Linux apps in windows on this Mac", plan: "Downloads about 5 GB and needs about 6 GB on disk. It needs Tart.",
            isHere: { await image(LinuxSandbox().base) }, install: { log in try await LinuxInit.run(log: log) }),
        .init(
            id: "CuaDriver", purpose: "Runs the hidden display", plan: "", isHere: { FileManager.default.isExecutableFile(atPath: Config.cuaDriver) },
            page: URL(string: "https://github.com/gloomweaver/axon#hidden-display-optional")),
    ]
    private static func has(_ program: String) -> Bool { (try? Programs.path(program)) != nil }
    private static func image(_ name: String) async -> Bool { (try? await Tart().info(name)) != nil }
    private static func brew(_ args: String...) -> @Sendable (@escaping @Sendable (String) -> Void) async throws -> Void {
        { log in
            guard has("brew") else { throw AxonError("This needs Homebrew. Get it from brew.sh.") }
            log("Installing with Homebrew")
            let r = try await Programs.run("brew", ["install"] + args)
            guard r.code == 0 else { throw AxonError(r.stderr.trimmed.split(separator: "\n").last.map(String.init) ?? "Homebrew could not install it.") }
        }
    }
}

/// Knows which components are here and installs the others, one at a time.
@MainActor
public final class ComponentStore: ObservableObject {
    public let list: [Component]
    /// Whether each one is on this Mac, as far as that is known yet.
    @Published public private(set) var here: [String: Bool] = [:]
    @Published public private(set) var installing: String?
    /// What the installation is doing, or why it failed.
    @Published public private(set) var notes: [String: String] = [:]
    public init(_ list: [Component] = Component.list) { self.list = list }

    public func check() async {
        await withTaskGroup(of: (String, Bool).self) { g in
            for c in list { g.addTask { (c.id, await c.isHere()) } }
            for await (id, yes) in g { here[id] = yes }
        }
    }
    public func install(_ c: Component) async {
        guard installing == nil, let install = c.install else { return }
        installing = c.id; notes[c.id] = nil
        do {
            try await install { [weak self] line in Task { @MainActor [weak self] in if self?.installing == c.id { self?.notes[c.id] = line } } }
            notes[c.id] = nil
        } catch { notes[c.id] = error.localizedDescription }
        installing = nil
        await check()
    }
}
