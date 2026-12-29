import Foundation

/// A choice from the settings window that the engine needs. The app and the command line share it.
public enum Preference: String, CaseIterable, Sendable {
    case model = "Model"
    case visionModel = "VisionModel"
    case codeModel = "CodeModel"
    case think = "Think"
    case visionThink = "VisionThink"
    case codeThink = "CodeThink"
    case idleMinutes = "IdleMinutes"
    /// Whether requests are recorded for the Debug page.
    case trace = "Trace"
    /// How many days and megabytes of them are kept.
    case traceDays = "TraceDays"
    case traceSize = "TraceSize"
    case traceEncrypt = "TraceEncrypt"
    /// Whether Axon keeps and uses memories.
    case memories = "Memories"
    /// Whether screenshots may be sent to ZDR OpenRouter models (non-sensitive windows only).
    case openRouterVision = "OpenRouterVision"

    var variable: String {
        switch self {
        case .model: "AXON_MODEL"
        case .visionModel: "AXON_VISION_MODEL"
        case .codeModel: "AXON_CODE_MODEL"
        case .think: "AXON_THINK"
        case .visionThink: "AXON_VISION_THINK"
        case .codeThink: "AXON_CODE_THINK"
        case .idleMinutes: "AXON_IDLE_MINUTES"
        case .trace: "AXON_TRACE"
        case .traceDays: "AXON_TRACE_DAYS"
        case .traceSize: "AXON_TRACE_MB"
        case .traceEncrypt: "AXON_TRACE_ENCRYPT"
        case .memories: "AXON_MEMORIES"
        case .openRouterVision: "AXON_OPENROUTER_VISION"
        }
    }
    private static let app = "dev.axon.app"
    /// A program may not open its own settings by name.
    nonisolated(unsafe) static let store = Bundle.main.bundleIdentifier == app ? .standard : UserDefaults(suiteName: app) ?? .standard

    /// Nil stands for Axon's own default, which can change with a new version.
    public var value: String? {
        get { value(in: Self.store, ProcessInfo.processInfo.environment) }
        nonmutating set { Self.store.set(newValue, forKey: rawValue) }
    }
    /// An environment variable counts more than the settings window.
    func value(in store: UserDefaults, _ environment: [String: String]) -> String? {
        if let v = environment[variable], !v.isEmpty { return v }
        return store.string(forKey: rawValue)
    }
    /// The variable that decides instead of the settings window, if there is one.
    public var fixedBy: String? { ProcessInfo.processInfo.environment[variable]?.isEmpty == false ? variable : nil }
}
