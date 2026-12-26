import AppKit
import AxonEngine
import Carbon.HIToolbox
import SwiftUI

@MainActor
public final class Model: ObservableObject {
    @Published public var state: Snapshot
    @Published public var mood: Mood
    @Published public var since = Date.now
    var previous: Mood
    @Published public var logoVisible = UserDefaults.standard.object(forKey: "Logo") as? Bool != false { didSet { UserDefaults.standard.set(logoVisible, forKey: "Logo") } }
    /// Off keeps the microphone closed.
    @Published var listens = UserDefaults.standard.object(forKey: "Listen") as? Bool != false {
        didSet {
            UserDefaults.standard.set(listens, forKey: "Listen")
            listen()
        }
    }
    private var ears: Task<Void, Never>?
    public let engine: Engine
    public let models = ModelStore(), components = ComponentStore(), settings = SettingsWindow(), traces = Traces(), memories = Memories()
    /// Shows what has to be downloaded, and asks.
    var onModels: () -> Void = {}
    /// Shows or hides the Peek window when the agent asks for it.
    var onPeek: (Bool) -> Void = { _ in }
    private var control: ControlServer?
    private let linuxWindows = LinuxWindows()

    public init() {
        let box = LinuxSandbox()
        box.windows = linuxWindows; box.screen = LinuxWindows.pixels
        box.onAttach = { [linuxWindows] in linuxWindows.attach($0) }
        engine = Engine(linux: box)
        engine.traces = .shared; engine.memories = memories.store
        traces.onPlay = { [engine] in engine.deaf = $0 }
        let now = engine.snapshot
        state = now; mood = now.status; previous = now.status
    }

    public func begin() async {
        do { control = try await ControlServer(engine) } catch {
            NSLog("%@", error.localizedDescription)
            return NSApp.terminate(nil) // another copy is running
        }
        engine.onPeek = { [weak self] in self?.onPeek($0) }
        Task {
            while !Task.isCancelled {
                let next = engine.snapshot
                if next != state { state = next }
                if next.status != mood { previous = mood; since = .now; mood = next.status }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        Task.detached { [store = traces.store] in
            while true { try? store.prune(); try? store.settle(); try? await Task.sleep(for: .seconds(3600)) } // the old ones go, also when no new one comes
        }
        // The app makes the key, because macOS lets only the program that made it read it without a question. This one asks nothing.
        Task.detached { [store = memories.store] in if store.isOn, store.keyProblem == .none { try? store.unlock() } }
        models.working = { [engine] in engine.busy }
        Task { await prepareModels() }
        listen()
    }
    /// Opens the microphone, or closes it when the person does not want Axon to listen.
    private func listen() {
        ears?.cancel()
        guard listens else { return }
        ears = Task {
            do {
                while !models.has(.hearing) { try await Task.sleep(for: .milliseconds(500)) }
                try await engine.listen(to: Microphone().chunks())
            } catch { if !Task.isCancelled { engine.fail(error) } }
        }
    }
    /// Takes over a choice from the settings window at once. Nil goes back to Axon's own default.
    func choose(_ p: Preference, _ value: String?) {
        objectWillChange.send()
        p.value = value
        switch p {
        case .model:
            // Ollama refuses to let a model think that cannot.
            Preference.think.value = models.thinks(Config.model) ? nil : "0"
            Task { await models.follow() }
        case .visionModel: Task { await models.follow() }
        case .idleMinutes: engine.idleSuspend = Config.idleSuspend
        case .traceDays, .traceSize: Task.detached { [store = traces.store] in try? store.prune() }
        case .traceEncrypt: Task.detached { [store = traces.store] in try? store.settle() }
        case .think, .trace, .memories: break
        }
    }
    /// Downloads what is missing once the person has agreed. Everything that does not need a missing model works meanwhile.
    private func prepareModels() async {
        await models.check()
        var asked = false
        while !models.ready {
            if agreed {
                if models.failure == nil { models.download() }
            } else if !asked, !models.missing.isEmpty {
                asked = true
                onModels()
            }
            try? await Task.sleep(for: .seconds(5))
            if !models.busy { await models.check() } // Ollama may have been opened, or a model pulled by hand
        }
        await models.replace()
    }
    /// Kept, so that a download goes on by itself after a restart, but not after a pause.
    private var agreed: Bool {
        get { UserDefaults.standard.bool(forKey: "DownloadModels") }
        set { UserDefaults.standard.set(newValue, forKey: "DownloadModels") }
    }
    func download() { agreed = true; models.download() }
    func pauseDownload() { agreed = false; Task { await models.pause() } }
    public func quit() {
        Task {
            await engine.close(); control?.stop(); NSApp.terminate(nil)
        }
    }
}

public struct MenuView: View {
    @ObservedObject var model: Model
    let peek: () -> Void
    public init(model: Model, peek: @escaping () -> Void) { self.model = model; self.peek = peek }
    static let targets = [(Mode.hostCurrent, "This screen"), (.hostVirtual, "Hidden display"), (.vmMacOS, "macOS sandbox"), (.vmLinux, "Linux sandbox")]

    public var body: some View {
        if !model.state.heard.isEmpty { Text(model.state.heard.prefix(80)) }
        Text(model.state.last.prefix(80))
        ModelsMenu(store: model.models, model: model)
        Divider()
        Picker("Run on", selection: Binding(get: { model.state.mode }, set: { m in Task { await model.engine.setTarget(m) } })) {
            ForEach(Self.targets, id: \.0) { Text($0.1).tag($0.0) }
        }.disabled(model.engine.busy)
        if model.state.peek != nil { Button("Peek at the sandbox", action: peek) }
        Button("Dictate") { model.engine.toggleDictation() }.keyboardShortcut("d", modifiers: [.option, .command])
        Button(model.state.muted ? "Turn the microphone on" : "Mute the microphone") { model.engine.muted.toggle() }
        Toggle("Show the logo", isOn: $model.logoVisible)
        Button("Settings…") { model.settings.open(model) }.keyboardShortcut(",")
        Divider()
        Button("Stop everything") { Task { await model.engine.panic() } }.keyboardShortcut(.escape, modifiers: [.command, .shift])
        Button("Quit Axon") { model.quit() }
    }
}

struct Overlay: View {
    @ObservedObject var model: Model
    var body: some View {
        Badge(NeuronView(mood: model.mood, from: model.previous, since: model.since, still: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion))
    }
}

struct Ask: View {
    let question: Snapshot.Question
    let answer: (Bool) -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Axon wants to:").font(.caption).foregroundStyle(.secondary)
            Text(question.text).font(.callout).textSelection(.enabled).lineLimit(8).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer(); Button("Don't allow") { answer(false) }; Button("Allow once") { answer(true) }
            }
        }
        .padding(14).frame(width: 340).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
    }
}

/// The logo at the top center. It never takes focus and lets every click through.
@MainActor
public final class Panels {
    private let model: Model
    private let logo: NSPanel
    private let ask: NSPanel
    private var asked: String?
    private var peek: NSPanel?
    private var models: NSPanel?
    private var client: VNCClient?
    private var watch: [Any] = []

    static func panel(_ level: NSWindow.Level, clickThrough: Bool) -> NSPanel {
        let p = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.level = level
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = !clickThrough
        p.hidesOnDeactivate = false
        p.ignoresMouseEvents = clickThrough
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        return p
    }
    public init(model: Model) {
        self.model = model
        logo = Self.panel(.statusBar, clickThrough: true)
        ask = Self.panel(.statusBar, clickThrough: false)
        logo.contentView = NSHostingView(rootView: Overlay(model: model))
        logo.setContentSize(logo.contentView!.fittingSize)
        place()
        model.onModels = { [weak self] in self?.askForModels() }
        model.onPeek = { [weak self] in $0 ? self?.openPeek() : self?.peek?.close() }
        watch.append(model.$logoVisible.sink { [weak self] in $0 ? self?.logo.orderFrontRegardless() : self?.logo.orderOut(nil) })
        watch.append(model.$state.sink { [weak self] in self?.show($0.question) })
        watch.append(
            NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.place() }
            })
    }
    private func place() {
        // Screen 0 has the menu bar. The logo sits just below it, clear of a notch.
        guard let s = NSScreen.screens.first else { return }
        let top = s.visibleFrame.maxY + 4 // the logo's own margin is transparent
        logo.setFrameTopLeftPoint(NSPoint(x: s.frame.midX - logo.frame.width / 2, y: top))
        ask.setFrameTopLeftPoint(NSPoint(x: s.frame.midX - ask.frame.width / 2, y: top - logo.frame.height))
    }
    private func askForModels() {
        let p = Self.panel(.statusBar, clickThrough: false),
            v = NSHostingView(
                rootView: ModelsCard(store: model.models) { [weak self] yes in
                    self?.models?.orderOut(nil); self?.models = nil
                    if yes { self?.model.download() }
                })
        p.contentView = v
        p.setContentSize(v.fittingSize)
        guard let s = NSScreen.screens.first else { return }
        p.setFrameTopLeftPoint(NSPoint(x: s.frame.midX - p.frame.width / 2, y: s.visibleFrame.maxY + 4 - logo.frame.height))
        p.orderFrontRegardless()
        models = p
    }
    private func show(_ q: Snapshot.Question?) {
        guard q?.id != asked else { return }
        asked = q?.id
        guard let q else { return ask.orderOut(nil) }
        let v = NSHostingView(
            rootView: Ask(question: q) { [weak self] yes in
                self?.ask.orderOut(nil)
                self?.model.engine.answer(q.id, yes)
            })
        ask.contentView = v
        ask.setContentSize(v.fittingSize)
        place()
        ask.orderFrontRegardless()
    }

    /// A small window above all others that shows the headless sandbox.
    public func openPeek() {
        guard let url = model.state.peek, let c = VNCClient(url: url) else { return }
        client?.stop()
        let w = peek ?? NSPanel(contentRect: NSRect(x: 0, y: 0, width: 560, height: 350), styleMask: [.titled, .closable, .resizable, .utilityWindow], backing: .buffered, defer: false)
        w.title = "Sandbox"
        w.level = .floating
        w.hidesOnDeactivate = false
        w.isReleasedWhenClosed = false
        w.contentAspectRatio = NSSize(width: 1440, height: 900)
        w.contentView = PeekView(client: c)
        c.onEnd = { [weak w] in w?.title = "Sandbox: \($0)" }
        if peek == nil {
            w.center()
            watch.append(
                NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.client?.stop(); self?.client = nil
                    }
                })
        }
        peek = w; client = c
        c.start()
        w.makeKeyAndOrderFront(nil)
    }
}

/// System-wide shortcuts. They work without the Accessibility permission.
public final class HotKeys {
    private static var actions: [UInt32: () -> Void] = [:]
    /// Returns false when another app already owns the shortcut.
    @discardableResult
    public static func add(key: Int, modifiers: Int, _ action: @escaping () -> Void) -> Bool {
        if actions.isEmpty {
            var kind = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(
                GetApplicationEventTarget(),
                { _, e, _ in
                    var id = EventHotKeyID()
                    GetEventParameter(e, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
                    HotKeys.actions[id.id]?()
                    return noErr
                }, 1, &kind, nil, nil)
        }
        let id = UInt32(actions.count + 1)
        actions[id] = action
        var ref: EventHotKeyRef?
        return RegisterEventHotKey(UInt32(key), UInt32(modifiers), EventHotKeyID(signature: 0x4158_4F4E, id: id), GetApplicationEventTarget(), 0, &ref) == noErr
    }
}
