import AppKit
import AxonEngine
import SwiftUI

/// The pages of the settings window. A new page needs a case, a symbol and a view here.
public enum SettingsPage: String, CaseIterable, Identifiable {
    case general = "General"
    case models = "Models"
    case components = "Components"
    case sandbox = "Sandbox"
    case memories = "Memories"
    case programs = "Programs"
    case debug = "Debug"
    public var id: Self { self }

    var symbol: String {
        switch self {
        case .general: "gearshape.fill"
        case .models: "brain.head.profile"
        case .components: "shippingbox.fill"
        case .sandbox: "macwindow.on.rectangle"
        case .memories: "bookmark.fill"
        case .programs: "curlybraces"
        case .debug: "ladybug.fill"
        }
    }
    var subtitle: String {
        switch self {
        case .general: "Voice wake-up and top-edge Liquid Island overlay."
        case .models: "Local Ollama, Apple Intelligence, and Zero Data Retention OpenRouter."
        case .components: "Speech, vision, and sandbox runtimes installed on this Mac."
        case .sandbox: "Idle suspension and shared workspace folder for sandboxes."
        case .memories: "Facts and preferences Axon remembers across sessions."
        case .programs: "Saved UI automation programs and optimization."
        case .debug: "Session traces, retention, and diagnostic tools."
        }
    }
    var accent: Color {
        switch self {
        case .general: Color(red: 0.22, green: 0.74, blue: 0.97)
        case .models: Color(red: 0.65, green: 0.48, blue: 1.0)
        case .components: Color(red: 0.45, green: 0.56, blue: 1.0)
        case .sandbox: Color(red: 0.24, green: 0.85, blue: 0.58)
        case .memories: Color(red: 0.98, green: 0.73, blue: 0.24)
        case .programs: Color(red: 0.18, green: 0.83, blue: 0.75)
        case .debug: Color(red: 0.97, green: 0.44, blue: 0.44)
        }
    }
    @MainActor @ViewBuilder func view(_ model: Model) -> some View {
        switch self {
        case .general: GeneralSettings(model: model)
        case .models: ModelSettings(model: model, store: model.models)
        case .components: ComponentSettings(store: model.components)
        case .sandbox: SandboxSettings(model: model)
        case .memories: MemorySettings(model: model, memories: model.memories)
        case .programs: ProgramSettings(programs: model.programs)
        case .debug: DebugSettings(model: model, traces: model.traces)
        }
    }
}

/// Shared visual accents echoing the Liquid-Tethered Island overlay across Settings and the menu bar popover.
struct MoodOrb: View {
    let mood: Mood
    var size: CGFloat = 9
    private var tint: Color {
        let h = Icons.hue(mood)
        return Color(red: h.r, green: h.g, blue: h.b)
    }
    var body: some View {
        ZStack {
            Circle().fill(tint.opacity(0.32)).frame(width: size * 2.1, height: size * 2.1).blur(radius: size * 0.45)
            Circle().fill(tint).frame(width: size, height: size)
                .overlay(Circle().fill(Color.white.opacity(0.55)).frame(width: size * 0.42, height: size * 0.42).offset(x: -size * 0.12, y: -size * 0.12))
        }
        .frame(width: size * 1.8, height: size * 1.8)
    }
}

/// A subtle luminous liquid-filament divider echoing the overlay's tethered tendrils.
struct TendrilRule: View {
    var accent: Color = Color(red: 0.65, green: 0.48, blue: 1.0)
    var body: some View {
        Canvas { ctx, size in
            let midY = size.height / 2
            var p = Path()
            p.move(to: CGPoint(x: 0, y: midY))
            p.addCurve(
                to: CGPoint(x: size.width, y: midY),
                control1: CGPoint(x: size.width * 0.32, y: midY - 2.2),
                control2: CGPoint(x: size.width * 0.68, y: midY + 2.2))
            let grad = Gradient(stops: [
                .init(color: .clear, location: 0),
                .init(color: Color.primary.opacity(0.14), location: 0.22),
                .init(color: accent.opacity(0.65), location: 0.5),
                .init(color: Color.primary.opacity(0.14), location: 0.78),
                .init(color: .clear, location: 1),
            ])
            ctx.stroke(p, with: .linearGradient(grad, startPoint: .zero, endPoint: CGPoint(x: size.width, y: 0)), lineWidth: 1)
        }
        .frame(height: 6)
        .allowsHitTesting(false)
    }
}

struct PageBadge: View {
    let symbol: String
    let accent: Color
    var size: CGFloat = 24
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [accent.opacity(0.28), accent.opacity(0.12)],
                        startPoint: .topLeading, endPoint: .bottomTrailing))
                .overlay(RoundedRectangle(cornerRadius: size * 0.28, style: .continuous).strokeBorder(accent.opacity(0.35), lineWidth: 0.75))
            Image(systemName: symbol)
                .font(.system(size: size * 0.5, weight: .semibold))
                .foregroundStyle(accent)
        }
        .frame(width: size, height: size)
    }
}

@MainActor
public final class SettingsWindow {
    /// The page on screen. The Command Line Tools have no macro for @State.
    final class Place: ObservableObject { @Published var page = SettingsPage.general }
    private let place = Place()
    private var window: NSWindow?

    /// Shows the window, on a certain page if one is given.
    public func open(_ model: Model, _ page: SettingsPage? = nil) {
        if let page { place.page = page }
        let w = window ?? Self.make(model, place)
        if window == nil { w.center() }
        window = w
        NSApp.activate()
        w.makeKeyAndOrderFront(nil)
        w.orderFrontRegardless() // macOS does not always let a menu bar app become the active one
    }
    static func make(_ model: Model, _ place: Place) -> NSWindow {
        let host = NSHostingController(rootView: SettingsView(model: model, place: place))
        host.sceneBridgingOptions = [.title, .toolbars]
        let w = NSWindow(contentViewController: host)
        w.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        w.title = place.page.rawValue
        w.titlebarAppearsTransparent = true
        w.toolbarStyle = .unified
        w.isReleasedWhenClosed = false
        w.setContentSize(NSSize(width: 780, height: 560))
        return w
    }
}

struct SettingsView: View {
    @ObservedObject var model: Model
    @ObservedObject var place: SettingsWindow.Place
    private var activeModelLabel: String {
        let m = Config.model
        if m == "apple" { return "Apple Intelligence" }
        if m.hasPrefix("openrouter/") { return String(m.dropFirst("openrouter/".count)).split(separator: "/").last.map(String.init) ?? m }
        return m
    }
    var body: some View {
        NavigationSplitView {
            VStack(spacing: 0) {
                // Branded Axon liquid-glass sidebar header
                HStack(spacing: 10) {
                    MoodOrb(mood: model.mood, size: 10)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Axon").font(.system(size: 14, weight: .semibold))
                        Text(activeModelLabel)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 14)
                .padding(.top, 10)
                .padding(.bottom, 8)

                TendrilRule(accent: place.page.accent)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 4)

                List(SettingsPage.allCases, selection: Binding(get: { place.page }, set: { if let p = $0 { place.page = p } })) { p in
                    HStack(spacing: 10) {
                        PageBadge(symbol: p.symbol, accent: p.accent, size: 22)
                        Text(p.rawValue).font(.system(size: 13, weight: place.page == p ? .semibold : .regular))
                    }
                    .padding(.vertical, 2)
                }
                .listStyle(.sidebar)
            }
            .navigationSplitViewColumnWidth(204)
            .toolbar(removing: .sidebarToggle)
        } detail: {
            ZStack(alignment: .top) {
                // Soft ambient top glow matching the selected page accent
                RadialGradient(
                    colors: [place.page.accent.opacity(0.14), .clear],
                    center: .top, startRadius: 8, endRadius: 260)
                    .frame(height: 180)
                    .allowsHitTesting(false)

                VStack(spacing: 0) {
                    HStack(spacing: 12) {
                        PageBadge(symbol: place.page.symbol, accent: place.page.accent, size: 34)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(place.page.rawValue).font(.system(size: 17, weight: .semibold))
                            Text(place.page.subtitle).font(.system(size: 12)).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 22)
                    .padding(.top, 14)
                    .padding(.bottom, 10)

                    TendrilRule(accent: place.page.accent)
                        .padding(.horizontal, 18)

                    SwiftUI.Form { place.page.view(model) }
                        .formStyle(.grouped)
                        .scrollContentBackground(.hidden)
                }
            }
            .navigationTitle(place.page.rawValue)
        }
        .frame(minWidth: 680, minHeight: 440)
    }
}

@MainActor func agrees(_ question: String, _ detail: String, _ yes: String) -> Bool {
    let a = NSAlert()
    a.messageText = question
    a.informativeText = detail
    a.addButton(withTitle: yes); a.addButton(withTitle: "Cancel")
    return a.runModal() == .alertFirstButtonReturn
}

struct GeneralSettings: View {
    @ObservedObject var model: Model
    var body: some View {
        Section("Voice") {
            Toggle(isOn: $model.listens) {
                Text("Listen for “Axon”")
                Text("When this is off, the microphone stays closed, also after a restart. Dictation needs it too.")
            }
        }
        Section("Screen") {
            Toggle(isOn: $model.logoVisible) {
                Text("Show the overlay")
                Text("Hangs as a liquid-tethered island at the top of the screen and shows what Axon is doing.")
            }
        }
    }
}

struct SandboxSettings: View {
    @ObservedObject var model: Model
    private static let minutes = ["5", "10", "30", "60"]
    private var folder: URL { VMConfig().workspace }
    var body: some View {
        let now = Preference.idleMinutes.value ?? "10"
        Section {
            Picker(selection: Binding(get: { now }, set: { model.choose(.idleMinutes, $0) })) {
                ForEach(Self.minutes, id: \.self) { Text("\($0) minutes").tag($0) }
                if !(Self.minutes + ["0"]).contains(now) { Text("\(now) minutes").tag(now) }
                Text("Never").tag("0")
            } label: {
                Text("Suspend an idle sandbox after")
                Text(Preference.idleMinutes.fixedBy.map { "\($0) decides this." } ?? "A suspended sandbox needs no memory and wakes up where it was.")
            }.disabled(Preference.idleMinutes.fixedBy != nil)
        }
        Section {
            LabeledContent {
                Button("Show in Finder") {
                    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    NSWorkspace.shared.open(folder)
                }
            } label: {
                Text("Shared folder")
                Text((folder.path as NSString).abbreviatingWithTildeInPath)
            }
        } footer: {
            note("The sandboxes themselves are installed under Components.")
        }
    }
}
