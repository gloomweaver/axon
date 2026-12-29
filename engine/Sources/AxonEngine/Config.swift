import Foundation

public enum Mode: String, CaseIterable, Codable, Sendable {
    case hostCurrent = "host_current"
    case hostVirtual = "host_virtual"
    case vmMacOS = "vm_macos"
    case vmLinux = "vm_linux"
    public var isVM: Bool { self == .vmMacOS || self == .vmLinux }
    /// Short names for the command line.
    public static func parse(_ s: String) -> Mode? {
        let alias: [String: Mode] = [
            "host": .hostCurrent, "current": .hostCurrent, "virtual": .hostVirtual, "background": .hostVirtual,
            "tart": .vmMacOS, "sandbox": .vmMacOS, "vm": .vmMacOS, "linux": .vmLinux,
        ]
        return Mode(rawValue: s) ?? alias[s]
    }
}

public struct VMConfig: Sendable {
    public var image = env("AXON_IMAGE", "ghcr.io/cirruslabs/macos-golden-gate-base:latest")
    public var base = env("AXON_BASE", "axon-base")
    public var session = env("AXON_SESSION", "axon-session")
    public var workspace = URL(fileURLWithPath: env("AXON_WORKSPACE", NSHomeDirectory() + "/axon-workspace"))
    public var port = 7391
    public init() {}
}

func env(_ name: String, _ fallback: String) -> String {
    let v = ProcessInfo.processInfo.environment[name] ?? ""
    return v.isEmpty ? fallback : v
}

public enum Config {
    public static let state = URL(fileURLWithPath: env("AXON_STATE", NSHomeDirectory() + "/.axon"))
    public static let ollama = URL(string: env("AXON_OLLAMA", "http://127.0.0.1:11434"))!
    /// "apple" is the model built into macOS, any other name is an Ollama model. The menu's choice counts when AXON_MODEL is not set.
    public static var model: String {
        get { Preference.model.value ?? defaultModel }
        set { Preference.model.value = newValue }
    }
    public static let defaultModel = "qwen3.6:35b-a3b"
    /// Lets the model reason before each step. Off, because it is much slower and the default model gets fewer tasks right with it.
    public static var think: Bool { (Preference.think.value ?? "0") == "1" }
    public static var visionModel: String {
        if let v = Preference.visionModel.value { return v }
        return OpenRouter.isOpenRouter(model) ? defaultModel : model
    }
    public static var visionThink: Bool { (Preference.visionThink.value ?? "0") == "1" }
    /// Writes the programs for tasks where single steps are too slow.
    public static var codeModel: String { Preference.codeModel.value ?? model }
    public static var codeThink: Bool { (Preference.codeThink.value ?? "0") == "1" }
    /// Opt-in: allows sending screenshots of non-sensitive windows to ZDR OpenRouter models.
    public static var openRouterVision: Bool { (Preference.openRouterVision.value ?? "0") == "1" }
    /// A saved program is deleted when it was not used for this long.
    public static let programDays = Double(env("AXON_PROGRAM_DAYS", "7")) ?? 7
    /// The folder with the small model that finds things in pictures, as text.gguf and eyes.gguf.
    public static let finder = URL(fileURLWithPath: env("AXON_FINDER", state.appendingPathComponent("finder").path))
    public static let finderServer = env("AXON_LLAMA_SERVER", "")
    public static let cuaDriver = env("AXON_CUA_DRIVER", "/Applications/CuaDriver.app/Contents/MacOS/cua-driver")
    /// Who turns speech into text. The app started from Finder has no environment, so `defaults write dev.axon.app Speech apple` works too.
    public static let speech = SpeechChoice(rawValue: env("AXON_SPEECH", CFPreferencesCopyAppValue("Speech" as CFString, "dev.axon.app" as CFString) as? String ?? "")) ?? .whisper
    /// The VM is suspended after this long without a call. 0 turns that off.
    public static var idleSuspend: Double { (Preference.idleMinutes.value.flatMap(Double.init) ?? 10) * 60 }

    /// The checkout, when Axon runs from one. Axon.app carries everything in its own Resources instead.
    public static let checkout: URL? = {
        if let r = ProcessInfo.processInfo.environment["AXON_ROOT"] { return URL(fileURLWithPath: r) }
        var d = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { d.deleteLastPathComponent() }
        return FileManager.default.fileExists(atPath: d.appendingPathComponent("daemon/Package.swift").path) ? d : nil
    }()
    /// Contents/Resources of Axon.app, for the app itself and for the command line tool inside it.
    private static let resources: URL? = {
        guard let exe = Bundle.main.executableURL?.resolvingSymlinksInPath() else { return nil }
        let c = exe.deletingLastPathComponent().deletingLastPathComponent()
        return c.lastPathComponent == "Contents" ? c.appendingPathComponent("Resources") : nil
    }()
    /// Axon.app itself.
    static var app: URL? { resources.map { $0.deletingLastPathComponent().deletingLastPathComponent() } }
    private static func find(_ bundled: String, _ local: String) -> URL {
        if let resources, case let r = resources.appendingPathComponent(bundled), FileManager.default.fileExists(atPath: r.path) { return r }
        return (checkout ?? URL(fileURLWithPath: "/")).appendingPathComponent(local)
    }
    public static var daemon: URL { find("axon-daemon", "daemon/.build/release/axon-daemon") }
    public static var relay: URL { find("axon-relay", "engine/.build/release/axon-relay") }
    static var linuxView: URL { find("axon-linux-view", "menubar/.build/release/axon-linux-view") }
    public static var onnxRuntime: URL { find("libonnxruntime.dylib", "vendor/onnxruntime-osx-arm64-1.32.0/lib/libonnxruntime.dylib") }
    /// Where Axon keeps the files it downloads.
    static let models = state.appendingPathComponent("models")
    public static func modelFile(_ name: String) -> URL {
        if let f = ModelSpec.list.first(where: { $0.name == name })?.place(in: models), FileManager.default.fileExists(atPath: f.path) { return f }
        // After an update, the version that is already here works until the new one has arrived.
        if let f = older(name, in: models) { return f }
        return find("models/\(name)", "models/\(name)")
    }
    static func older(_ name: String, in folder: URL) -> URL? {
        let kept = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return kept.map { $0.appendingPathComponent(name) }.first { FileManager.default.fileExists(atPath: $0.path) }
    }
    public static var controlSocket: String { state.appendingPathComponent("control.sock").path }
}

public struct AxonError: Error, LocalizedError, CustomStringConvertible {
    public let description: String
    public init(_ d: String) { description = d }
    public var errorDescription: String? { description }
}

extension String {
    /// The groups of the first match, or nil. Group 0 is the whole match.
    func match(_ pattern: String) -> [String?]? {
        guard let r = try? NSRegularExpression(pattern: pattern), let m = r.firstMatch(in: self, range: NSRange(startIndex..., in: self)) else { return nil }
        return (0..<m.numberOfRanges).map { Range(m.range(at: $0), in: self).map { String(self[$0]) } }
    }
    func has(_ pattern: String) -> Bool { range(of: pattern, options: .regularExpression) != nil }
    func replacing(_ pattern: String, with s: String) -> String { replacingOccurrences(of: pattern, with: s, options: .regularExpression) }
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
