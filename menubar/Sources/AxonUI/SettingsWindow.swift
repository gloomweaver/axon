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
        case .general: "gearshape"
        case .models: "brain"
        case .components: "shippingbox"
        case .sandbox: "macwindow.on.rectangle"
        case .memories: "bookmark"
        case .programs: "curlybraces"
        case .debug: "ladybug"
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
        w.toolbarStyle = .unified
        w.isReleasedWhenClosed = false
        w.setContentSize(NSSize(width: 720, height: 520))
        return w
    }
}

struct SettingsView: View {
    let model: Model
    @ObservedObject var place: SettingsWindow.Place
    var body: some View {
        NavigationSplitView {
            List(SettingsPage.allCases, selection: Binding(get: { place.page }, set: { if let p = $0 { place.page = p } })) { p in Label(p.rawValue, systemImage: p.symbol) }
                .navigationSplitViewColumnWidth(180)
                .toolbar(removing: .sidebarToggle)
        } detail: {
            SwiftUI.Form { place.page.view(model) }.formStyle(.grouped).navigationTitle(place.page.rawValue)
        }
        .frame(minWidth: 640, minHeight: 400)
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
                Text("Show the logo")
                Text("It hangs at the top of the screen and shows what Axon is doing.")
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
