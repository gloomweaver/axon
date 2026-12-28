import AppKit
import AxonDaemonCore
import AxonEngine
import Carbon.HIToolbox
import Combine
import SwiftUI

@MainActor
public final class Model: ObservableObject {
    @Published public var state: Snapshot
    @Published public var mood: Mood
    @Published public var since = Date.now
    var previous: Mood
    @Published public var logoVisible = true {
        didSet {
            let want = logoVisible ? "on" : "off"
            if engine.settings["logo"] != want { try? engine.settings.set("logo", want, by: .hand) }
        }
    }
    /// Off keeps the microphone closed.
    @Published var listens = UserDefaults.standard.object(forKey: "Listen") as? Bool != false {
        didSet {
            UserDefaults.standard.set(listens, forKey: "Listen")
            listenMic()
        }
    }
    private var ears: Task<Void, Never>?
    @Published var trail: [Activity] = []
    /// The text field is open.
    @Published public var typing = false { didSet { if typing { stopDemo() } } }
    /// The shortcut that opens it, such as "opt+cmd+a".
    @Published public var shortcut = Shortcut.chosen { didSet { Shortcut.chosen = shortcut; listen() } }
    /// Something to tell outside of a task. It goes away by itself.
    @Published var notice = ""
    /// Another app already has the shortcut.
    @Published var shortcutTaken = false
    /// The app that opens on the same shortcut, once that is certain.
    @Published var rival: String?
    private var watcher = Rival()
    /// The mouse is over a long answer, which then stays.
    var reading = false
    /// The value of every setting, so that the menu follows changes made by voice.
    @Published var choices: [String: String] = [:]
    public let engine: Engine
    public let models = ModelStore(), components = ComponentStore(), settings = SettingsWindow(), traces = Traces(), memories = Memories(), programs = Programs()
    public let gaze = GazeTracker()
    /// Shows what has to be downloaded, and asks.
    var onModels: () -> Void = {}
    /// Shows or hides the Peek window when the agent asks for it.
    var onPeek: (Bool) -> Void = { _ in }
    var onEditSkill: (Skill) -> Void = { _ in }, onReview: (Skill) -> Void = { _ in }
    private var control: ControlServer?
    private let linuxWindows = LinuxWindows()
    let wakePhrase = WakePhraseWindow()

    /// False when a coding agent opened Axon, which must not ask for the microphone.
    public let voice: Bool

    public init(voice: Bool = true) {
        // Without the speech models there is nothing to listen with.
        self.voice = voice && FileManager.default.fileExists(atPath: Config.modelFile("silero_vad.onnx").path)
        let box = LinuxSandbox()
        box.windows = linuxWindows; box.screen = LinuxWindows.pixels
        box.onAttach = { [linuxWindows] in linuxWindows.attach($0) }
        engine = Engine(linux: box)
        engine.traces = .shared; engine.memories = memories.store
        traces.onPlay = { [engine] in engine.deaf = $0 }
        let now = engine.snapshot
        state = now; mood = now.status; previous = now.status
        follow()
    }

    public func begin() async {
        do { control = try await ControlServer(engine) } catch {
            NSLog("%@", error.localizedDescription)
            return NSApp.terminate(nil) // another copy is running
        }
        engine.onPeek = { [weak self] in self?.onPeek($0) }
        listen()
        engine.onType = { [weak self] in self?.typing = true }
        Task {
            var working = false, seenTrail = -1
            while !Task.isCancelled {
                if engine.busy { stopDemo() }
                let next = engine.busy || typing ? engine.snapshot : (demo ?? engine.snapshot)
                if next != state { state = next }
                if reading { engine.keepResult() }
                if engine.trailVersion != seenTrail { seenTrail = engine.trailVersion; trail = engine.trail }
                if !engine.busy, working { Pointer.hide() }
                working = engine.busy
                follow()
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
        listenMic()
    }
    /// Opens the microphone, or closes it when the person does not want Axon to listen.
    private func listenMic() {
        ears?.cancel()
        guard voice, listens else { return }
        ears = Task {
            do {
                while !models.has(.hearing) { try await Task.sleep(for: .milliseconds(500)) }
                let mic = Microphone(sounds: engine.sounds)
                try await engine.listen(to: mic.chunks(), pause: mic.pause, playing: { mic.playing })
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
            if !models.thinks(Config.visionModel) { Preference.visionThink.value = "0" }
            if !models.thinks(Config.codeModel) { Preference.codeThink.value = "0" }
            Task { await models.follow() }
        case .visionModel:
            if !models.thinks(Config.visionModel) { Preference.visionThink.value = "0" }
            Task { await models.follow() }
        case .codeModel:
            if !models.thinks(Config.codeModel) { Preference.codeThink.value = "0" }
            Task { await models.follow() }
        case .idleMinutes: engine.idleSuspend = Config.idleSuspend
        case .traceDays, .traceSize: Task.detached { [store = traces.store] in try? store.prune() }
        case .traceEncrypt: Task.detached { [store = traces.store] in try? store.settle() }
        case .think, .visionThink, .codeThink, .trace, .memories: break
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
    func follow() {
        let now = Dictionary(uniqueKeysWithValues: engine.settings.list.map { ($0.id, engine.settings[$0.id]) })
        if now != choices { choices = now }
        if logoVisible != (now["logo"] != "off") { logoVisible.toggle() }
    }
    func choose(_ s: Setting, _ value: String) {
        do { try engine.settings.set(s.id, value, by: .hand) } catch { engine.fail(error) }
        follow()
    }
    public func quit() {
        Task {
            await engine.close(); control?.stop(); NSApp.terminate(nil)
        }
    }
    /// The moment of the demo that is on screen.
    private var demo: Snapshot?, playing: Task<Void, Never>?
    private func stopDemo() {
        playing?.cancel(); playing = nil; demo = nil
    }
    /// Plays every state of the overlay. A real task ends it.
    public func playDemo() {
        stopDemo()
        playing = Task { [weak self] in
            for c in Demo.tour {
                guard let self, !engine.busy, !typing, !Task.isCancelled else { break }
                demo = c.s
                try? await Task.sleep(for: .seconds(c.lasts))
            }
            if !Task.isCancelled { self?.demo = nil }
        }
    }
    private func listen() {
        shortcutTaken = !HotKeys.open(shortcut) { [weak self] in self?.pressed() }
        rival = nil; watcher = Rival()
        guard shortcutTaken, let s = Shortcut(shortcut)?.text else {
            notice = ""
            return
        }
        tell("\(s) already belongs to another app.\nChoose another shortcut in Axon's menu.")
    }
    private func pressed() {
        typing.toggle()
        guard typing, rival == nil else { return }
        let before = Rival.windows(), keys = shortcut
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard let self, keys == shortcut else { return }
            let app = Rival.newcomer(before, Rival.windows(), own: getpid()).flatMap(Rival.name)
            guard let app = watcher.saw(app), let s = Shortcut(keys)?.text else { return }
            rival = app
            while typing { try? await Task.sleep(for: .milliseconds(200)) } // the message needs the room of the text field
            tell("\(s) opens \(app) too.\nYou can choose another shortcut in Axon's menu.")
        }
    }
    private func tell(_ text: String) {
        notice = text
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            if self?.notice == text { self?.notice = "" }
        }
    }
}

public struct MenuView: View {
    @ObservedObject var model: Model
    let peek: (_ oneWindow: Bool) -> Void, reasoning: () -> Void
    public init(model: Model, peek: @escaping (Bool) -> Void, reasoning: @escaping () -> Void) { self.model = model; self.peek = peek; self.reasoning = reasoning }
    static let targets = [(Mode.hostCurrent, "This screen"), (.hostVirtual, "Hidden display"), (.vmMacOS, "macOS sandbox"), (.vmLinux, "Linux sandbox")]

    /// Only what is needed often. Everything else has its place in the settings window.
    public var body: some View {
        if !model.state.heard.isEmpty { Text(model.state.heard.prefix(80)) }
        if !model.state.last.isEmpty { Text(model.state.last.prefix(80)) }
        ModelsLine(store: model.models) { model.settings.open(model, .models) }
        Divider()
        Picker("Run on", selection: Binding(get: { model.state.mode }, set: { m in Task { await model.engine.setTarget(m) } })) {
            ForEach(Self.targets, id: \.0) { Text($0.1).tag($0.0) }
        }.disabled(model.engine.busy)
        if #available(macOS 27, *) {
            Picker("Model", selection: Binding(get: { Config.model == "apple" }, set: { Config.model = $0 ? "apple" : Config.defaultModel })) {
                Text("Apple, built in").tag(true)
                Text("Ollama").tag(false)
            }.disabled(model.engine.busy)
        }
        if model.state.peek != nil {
            Button("Peek at the sandbox") { peek(false) }
            Button("Show only its front window") { peek(true) }
        }
        Button("Show steps and reasoning", action: reasoning)
        Button("Type a request\(Shortcut(model.shortcut).map { "  \($0.text)" } ?? "")") { model.typing = true }
        Picker("Shortcut for typing", selection: $model.shortcut) {
            ForEach(Shortcut.choices + (Shortcut.choices.contains(model.shortcut) ? [] : [model.shortcut]), id: \.self) { Text(Shortcut($0)?.text ?? "None").tag($0) }
        }
        if model.shortcutTaken { Text("Another app already uses this shortcut. Choose another one.") }
        if let app = model.rival { Text("\(app) opens on this shortcut too.") }
        SkillsMenu(model: model)
        TriggersMenu(model: model)
        if model.state.speaking { Button("Stop speaking") { model.engine.hush() } }
        Menu("Voice & Overlay") {
            ForEach(model.engine.settings.list.filter(\.inMenu)) { s in
                let options = model.engine.settings.options(s)
                if options.map(\.value) == ["on", "off"] {
                    Toggle(s.title, isOn: Binding(get: { model.choices[s.id] == "on" }, set: { model.choose(s, $0 ? "on" : "off") }))
                } else {
                    Picker(s.title, selection: Binding(get: { model.choices[s.id] ?? "" }, set: { model.choose(s, $0) })) {
                        ForEach(options, id: \.value) { Text($0.title).tag($0.value) }
                    }
                }
            }
        }
        Button("Play a demo of the overlay") { model.playDemo() }.disabled(model.engine.busy)
        Button("Change the wake phrase…") { model.wakePhrase.open(model.engine) }
        GazeMenu(gaze: model.gaze)
        Divider()
        Button("Dictate") { model.engine.toggleDictation() }.keyboardShortcut("d", modifiers: [.option, .command]).disabled(!model.listens)
        Button(model.state.muted ? "Turn the microphone on" : "Mute the microphone") { model.engine.muted.toggle() }.disabled(!model.listens)
        Button("Stop everything") { Task { await model.engine.panic() } }.keyboardShortcut(.escape, modifiers: [.command, .shift])
        Divider()
        Button("Settings…") { model.settings.open(model) }.keyboardShortcut(",")
        Button("Quit Axon") { model.quit() }.keyboardShortcut("q")
    }
}

/// What is being typed or edited. The Command Line Tools have no macro for @State.
final class Editing<T>: ObservableObject {
    @Published var value: T
    @Published var problem = ""
    init(_ v: T) { value = v }
}

/// A borderless panel that can take typed text without making Axon the active app.
final class KeyPanel: NSPanel { override var canBecomeKey: Bool { true } }

struct Ask: View {
    @ObservedObject var model: Model
    let question: Snapshot.Question
    let answer: (Bool) -> Void
    var fill: (String?) -> Void = { _ in }
    @ObservedObject var text = Editing("")
    @Environment(\.ink) private var ink
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(question.wantsText ? "Axon needs to know:" : "Axon wants to:").font(.system(size: 13.5)).foregroundStyle(ink.quiet)
            Text(question.text).font(.system(size: 13.5, weight: .medium)).foregroundStyle(ink.color).textSelection(.enabled).lineLimit(8).fixedSize(horizontal: false, vertical: true)
            if question.wantsText {
                TextField("", text: $text.value).textFieldStyle(.roundedBorder).onSubmit { fill(text.value) }
                HStack {
                    Spacer(); Button("Cancel") { fill(nil) }; Button("Continue") { fill(text.value) }
                }
            } else {
                if model.engine.hears { SpokenHint(question: model.state.question) }
                HStack {
                    Spacer(); Button("Don't allow") { answer(false) }; Button("Allow once") { answer(true) }
                }
            }
        }
        .padding(.horizontal, Pod.side).padding(.vertical, Pod.pad + 2).frame(width: 340)
    }
}

/// What to say, and the time that is left. It keeps its height while there is nothing to say yet.
struct SpokenHint: View {
    let question: Snapshot.Question?
    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.25)) { t in
            let left = question?.expires.map { max(0, $0.timeIntervalSince(t.date)) }
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Label(question?.hint ?? "", systemImage: "mic.fill"); Spacer()
                    Text("\(Int((left ?? 0).rounded(.up))) s").monospacedDigit()
                }
                Capsule().fill(.tint).frame(height: 3).scaleEffect(x: min(1, (left ?? 0) / Engine.patience), anchor: .leading)
            }
            .font(.caption).foregroundStyle(.secondary).opacity(left == nil ? 0 : 1)
        }
        .help("No answer in time counts as no.")
    }
}

/// Everything that hangs from the top of the screen. The web lies on top and lets every click through. The panes are
/// windows of their own, so nothing around them blocks a click either.
@MainActor
public final class Panels {
    private let model: Model
    private let gaze: GazePanels
    private let web = panel(clickThrough: true), pods = panel(clickThrough: true), ask = panel(clickThrough: false), cell = panel(clickThrough: false)
    private let recording = panel(clickThrough: true)
    private let stage = Stage(), view = WebView(), button = CellButton()
    private lazy var field = Field(stage: stage)
    private var asked: String?, askPlace = -1, askRect = CGRect.zero, askRoom = CGRect.zero
    private var edge: Edge?, hides = false, podsRoom = Panels.all
    private var review: NSWindow?, reviewed: Skill?
    private var peek: NSPanel?
    private var models: NSPanel?
    private var client: VNCClient?
    private var trail: NSPanel?
    private var follow: Task<Void, Never>?
    private var watch: [Any] = []
    /// The display it hangs from. Opening the text field brings it to the one with the mouse pointer.
    private var display: CGDirectDisplayID?

    static func float(_ p: NSPanel) {
        p.level = .statusBar
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.hidesOnDeactivate = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    }
    static func panel(clickThrough: Bool) -> NSPanel {
        let p = KeyPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        float(p)
        p.ignoresMouseEvents = clickThrough
        return p
    }
    /// The window keeps the size it is given. By itself SwiftUI shrinks a window to nothing as long as it is empty.
    static func hosting(_ v: some View) -> NSView {
        let h = NSHostingView(rootView: v)
        h.sizingOptions = []
        return h
    }
    static func podsView(_ stage: Stage) -> NSView { hosting(PodsView(stage: stage).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)) }
    public init(model: Model) {
        self.model = model
        gaze = GazePanels(model.gaze)
        web.level = .statusBar + 1; cell.level = .statusBar + 2
        web.setContentSize(Scene.size); web.contentView = view
        recording.contentView = NSHostingView(rootView: RecordingLine(model: model))
        pods.contentView = Self.podsView(stage)
        stage.close = { [weak model] in model?.engine.dismissResult() }
        stage.hover = { [weak self] in self?.model.reading = $0 && self?.pods.ignoresMouseEvents == false }
        view.moved = { [weak self] in self?.follow($0, settled: $1) }
        cell.contentView = button
        button.action = { [weak model] in model?.typing = true }
        field.submit = { [weak model] text in
            guard let model else { return false }
            if model.engine.busy { return model.engine.take(text) }
            // The field gives the keyboard back first, so the request finds the person's own app and selection.
            DispatchQueue.main.async { model.engine.take(text) }
            return true
        }
        field.closed = { [weak model] in model?.typing = false }
        field.resized = { [weak self] in self?.refresh(typed: true) }
        model.onModels = { [weak self] in self?.askForModels() }
        model.onPeek = { [weak self] in $0 ? self?.openPeek() : self?.peek?.close() }
        model.onEditSkill = { [weak self] in self?.openReview($0, saved: true) }
        model.onReview = { [weak self] in self?.openReview($0, saved: false) }
        watch.append(
            Publishers.MergeMany(
                model.$state.map { _ in () }.eraseToAnyPublisher(),
                model.$mood.map { _ in () }.eraseToAnyPublisher(),
                model.$typing.map { _ in () }.eraseToAnyPublisher(),
                model.$notice.map { _ in () }.eraseToAnyPublisher(),
                model.$logoVisible.map { _ in () }.eraseToAnyPublisher(),
                model.$shortcut.map { _ in () }.eraseToAnyPublisher()
            )
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in MainActor.assumeIsolated { self?.refresh() } }
        )
        for (center, name) in [
            (NotificationCenter.default, NSApplication.didChangeScreenParametersNotification),
            (NSWorkspace.shared.notificationCenter, NSWorkspace.didActivateApplicationNotification),
            (NSWorkspace.shared.notificationCenter, NSWorkspace.accessibilityDisplayOptionsDidChangeNotification),
        ] {
            watch.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } })
        }
        watch.append(
            NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.refresh()
                    if self?.model.typing == true { self?.field.spaceChanged() }
                }
            })
        // The slider for Liquid Glass and the switch between light and dark, while Axon runs.
        looks = LookWatch { [weak self] in self?.refresh() }
        refresh()
    }
    private var looks: LookWatch?

    /// Where things hang from: under a notch, under the menu bar, or at the very top when an app fills the screen.
    struct Edge: Equatable {
        var point: CGPoint, full: Bool
        init(_ s: NSScreen, full: Bool) {
            self.full = full
            var x = s.frame.midX, y = full ? s.frame.maxY : s.visibleFrame.maxY
            if s.safeAreaInsets.top > 0 {
                if let l = s.auxiliaryTopLeftArea, let r = s.auxiliaryTopRightArea { x = (l.maxX + r.minX) / 2 }
                y = min(y, s.frame.maxY - s.safeAreaInsets.top)
            }
            point = CGPoint(x: x, y: y)
        }
        func place(_ r: CGRect) -> CGRect { CGRect(x: point.x + r.minX, y: point.y - r.maxY, width: r.width, height: r.height) }
    }
    private func screen() -> NSScreen? { NSScreen.screens.first { $0.id == display } ?? NSScreen.screens.first }
    /// An app in full screen has a window that covers the display down to the notch, with no menu bar above it.
    private static func filled(_ s: NSScreen) -> Bool {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? [], d = CGDisplayBounds(s.id)
        if s.safeAreaInsets.top > 0 {
            let hasMenuBar = list.contains { w in
                w[kCGWindowLayer as String] as? Int == 24
                    && (w[kCGWindowBounds as String] as? NSDictionary).flatMap(CGRect.init(dictionaryRepresentation:)).map { $0.intersects(d) } == true
            }
            if hasMenuBar { return false }
        }
        return list.contains { w in
            guard w[kCGWindowLayer as String] as? Int == 0, let b = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: b) else { return false }
            return r.width >= d.width && r.minX <= d.minX && r.maxY >= d.maxY && r.minY <= d.minY + s.safeAreaInsets.top
        }
    }

    /// `typed` means that only the size of the text field has changed.
    private func refresh(typed: Bool = false) {
        var state = model.state, mood = model.mood
        if !model.notice.isEmpty, state.step.isEmpty, !model.typing { state.step = model.notice; state.done = true; state.failed = true; mood = .error }
        if model.typing, !field.isVisible {
            display = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) }?.id
            field.prepare(busy: model.engine.busy)
        }
        guard let screen = screen() else { return }
        let edge = typed ? self.edge ?? Edge(screen, full: false) : Edge(screen, full: Self.filled(screen)) // every letter comes by here

        // The panes, from top to bottom.
        var rects: [CGRect] = []
        if model.typing { rects.append(field.rect) }
        let top = model.typing ? field.rect.maxY + 13 : Scene.top
        question(state.question, top, place: rects.count)
        let shown = model.logoVisible || model.typing || state.question != nil
        let plan = shown ? Pod.plan(state, mood: mood, top: top) : []
        rects += plan.map(\.rect)
        if asked != nil { rects.append(askRect) }

        let next: Scene = !rects.isEmpty ? .holding(rects) : mood == .listening || mood == .dictating ? .spread : .resting
        if next == .resting, !model.engine.busy { display = nil }

        // What fills the panes. A text that has gone stays until its pane has melted away.
        let first = model.typing ? 1 : 0
        for i in 0..<max(stage.panes.count, rects.count) where i < rects.count {
            let pod = plan.indices.contains(i - first) ? plan[i - first] : nil
            if stage.pods[i] != pod { stage.pods[i] = pod }
        }
        var taken: Set<Int> = model.typing ? [0] : []
        if asked != nil { taken.insert(rects.count - 1) }
        if stage.taken != taken { stage.taken = taken }

        let still = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        // At rest it gets out of the way of an app in full screen, such as a film.
        hides = !shown || next == .resting && edge.full
        if self.edge != edge {
            self.edge = edge
            web.setFrame(edge.place(Self.all), display: true); pods.setFrame(edge.place(Self.all), display: true)
            podsRoom = Self.all; stage.origin = Self.all.origin
        }
        if !hides { web.orderFrontRegardless() }
        view.show(next, mood, scale: screen.backingScaleFactor, look: .system, still: still, flow: typed)
        if view.settled { follow(next.form, settled: true) }

        if asked != nil {
            ask.setFrame(edge.place(askRoom), display: true); ask.orderFrontRegardless()
            if model.state.question?.wantsText == true { ask.makeKey() }
        } else { ask.orderOut(nil) }
        if model.state.recording != nil {
            let size = recording.contentView?.fittingSize ?? .zero
            recording.setFrame(edge.place(CGRect(x: -size.width / 2, y: 0, width: size.width, height: size.height)), display: true)
            recording.orderFrontRegardless()
        } else { recording.orderOut(nil) }
        if let draft = model.state.draft, draft != reviewed { reviewed = draft; openReview(draft, saved: false) } else if model.state.draft == nil { reviewed = nil }
        if model.typing {
            if !typed { field.setFrame(edge.place(Field.room), display: true) }
            if !field.isVisible { field.open() }
        } else {
            if field.isVisible { pods.orderFrontRegardless() } // it takes over the glass, so that nothing blinks
            field.close()
        }
        guard shown, !hides else { return cell.orderOut(nil) }

        let body = next != .resting ? CGRect(x: -34, y: 0, width: 68, height: 32) : CGRect(x: -26, y: 0, width: 52, height: 20)
        cell.setFrame(edge.place(body), display: false)
        // While Axon works it may have to click there itself.
        if model.typing || model.engine.busy { cell.orderOut(nil) } else { cell.orderFrontRegardless() }
        button.setAccessibilityLabel("Axon: \(mood.rawValue). Type a request")
        button.toolTip = "Type to Axon\(Shortcut(model.shortcut).map { " (\($0.text))" } ?? "")"
    }
    private static let all = CGRect(x: -Scene.size.width / 2, y: 0, width: Scene.size.width, height: Scene.size.height)
    /// Moves the real glass along with the drawn glass, in the same frame.
    private func follow(_ f: Form, settled: Bool) {
        if stage.panes != f.panes { stage.panes = f.panes }
        pods.alphaValue = f.panes.contains { $0.alpha >= 1 } ? 1 : f.panes.map(\.alpha).max() ?? 1
        field.follow(f.panes.first)
        guard let edge else { return }
        if f.panes.count <= stage.taken.count { pods.orderOut(nil) } else { pods.orderFrontRegardless() }
        if settled {
            for i in stage.pods.keys where i >= f.panes.count { stage.pods[i] = nil }
            if hides { web.orderOut(nil) }
        }
        // Only a long answer needs the mouse. Its window then shrinks to the panes, so nothing next to them blocks a click.
        let long = settled && stage.pods.contains { $0.value.long }
        let room = long ? f.panes.map(\.rect).reduce(CGRect.null) { $0.union($1) }.integral : Self.all
        pods.ignoresMouseEvents = !long
        if !long { model.reading = false }
        if podsRoom != room { podsRoom = room; stage.origin = room.origin; pods.setFrame(edge.place(room), display: true) }
    }
    private func question(_ q: Snapshot.Question?, _ top: Double, place: Int) {
        guard let q else { asked = nil; askPlace = -1; return }
        // Its place changes when the text field opens above it.
        if q.id != asked || place != askPlace {
            let isNew = q.id != asked
            asked = q.id; askPlace = place
            let view = Ask(
                model: model, question: q,
                answer: { [weak self] yes in self?.model.engine.answer(q.id, yes) },
                fill: { [weak self] text in self?.model.engine.fill(q.id, text) })
            askRect.size = NSHostingView(rootView: view).fittingSize
            ask.contentView = Self.hosting(StagePane(stage: stage, place: place, origin: CGPoint(x: -askRect.width / 2 - 10, y: 0)) { view })
            if isNew { model.engine.shown(q.id) }
        }
        askRect.origin = CGPoint(x: -askRect.width / 2, y: top)
        askRoom = CGRect(x: askRect.minX - 10, y: 0, width: askRect.width + 20, height: askRect.maxY + 10)
    }

    private func askForModels() {
        let p = Self.panel(clickThrough: false),
            v = NSHostingView(
                rootView: ModelsCard(store: model.models) { [weak self] yes in
                    self?.models?.orderOut(nil); self?.models = nil
                    if yes { self?.model.download() }
                })
        p.contentView = v
        p.setContentSize(v.fittingSize)
        guard let s = NSScreen.screens.first else { return }
        p.setFrameTopLeftPoint(NSPoint(x: s.frame.midX - p.frame.width / 2, y: s.visibleFrame.maxY - 40))
        p.orderFrontRegardless()
        models = p
    }
    private func openReview(_ skill: Skill, saved: Bool) {
        let w = review ?? NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 420), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        w.title = saved ? "Edit skill" : "Review recorded skill"
        w.isReleasedWhenClosed = false
        w.contentView = NSHostingView(
            rootView: SkillReview(edit: Editing(skill), saved: saved) { [weak self] changed in
                if let changed {
                    do { try self?.model.engine.save(changed, replacing: saved ? skill.name : nil) } catch { return error.localizedDescription }
                } else if !saved {
                    self?.model.engine.discardDraft()
                }
                self?.review?.close()
                return nil
            })
        if review == nil { w.center() }
        review = w
        NSApp.activate()
        w.makeKeyAndOrderFront(nil)
    }

    public func openTrail() {
        let w =
            trail
            ?? NSPanel(contentRect: NSRect(x: 0, y: 0, width: 400, height: 440), styleMask: [.titled, .closable, .resizable, .utilityWindow, .nonactivatingPanel], backing: .buffered, defer: false)
        if trail == nil {
            w.title = "Steps and reasoning"
            w.level = .floating
            w.hidesOnDeactivate = false
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: TrailView(model: model))
            if let s = NSScreen.main?.visibleFrame { w.setFrameTopLeftPoint(NSPoint(x: s.maxX - w.frame.width - 20, y: s.maxY - 20)) }
        }
        trail = w
        w.orderFrontRegardless()
    }

    /// A small window above all others that shows the headless sandbox, or only the window in front there.
    public func openPeek(oneWindow: Bool = false) {
        guard let url = model.state.peek, let c = VNCClient(url: url) else { return }
        client?.stop(); follow?.cancel()
        let w = peek ?? NSPanel(contentRect: NSRect(x: 0, y: 0, width: 560, height: 350), styleMask: [.titled, .closable, .resizable, .utilityWindow], backing: .buffered, defer: false)
        w.title = "Sandbox"
        w.level = .floating
        w.hidesOnDeactivate = false
        w.isReleasedWhenClosed = false
        w.contentAspectRatio = NSSize(width: 1440, height: 900)
        let view = PeekView(client: c)
        w.contentView = view
        if oneWindow { follow = Task { [weak self, weak w, weak view] in await self?.keepUp(w, view, c) } }
        c.onEnd = { [weak w] in w?.title = "Sandbox: \($0)" }
        if peek == nil {
            w.center()
            watch.append(
                NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.client?.stop(); self?.client = nil; self?.follow?.cancel()
                    }
                })
        }
        peek = w; client = c
        c.start()
        w.makeKeyAndOrderFront(nil)
    }
    /// Follows the window in front in the sandbox and gives this window its size.
    private func keepUp(_ w: NSPanel?, _ view: PeekView?, _ c: VNCClient) async {
        while !Task.isCancelled, let w, let view {
            let part = await model.engine.sandboxWindow() ?? CGRect(x: 0, y: 0, width: 1, height: 1)
            if !Task.isCancelled, part != view.part, c.size.width > 0 {
                if abs(part.width - view.part.width) + abs(part.height - view.part.height) > 0.001 {
                    let s = w.screen ?? NSScreen.main, pixel = s?.backingScaleFactor ?? 2, room = s?.visibleFrame.size ?? c.size
                    let full = CGSize(width: c.size.width * part.width / pixel, height: c.size.height * part.height / pixel)
                    let k = min(1, room.width * 0.8 / full.width, room.height * 0.8 / full.height), top = NSPoint(x: w.frame.minX, y: w.frame.maxY)
                    w.contentAspectRatio = full
                    w.setContentSize(NSSize(width: full.width * k, height: full.height * k))
                    w.setFrameTopLeftPoint(top)
                }
                view.part = part
            }
            try? await Task.sleep(for: .milliseconds(300))
        }
    }
}

/// System-wide shortcuts. They work without the Accessibility permission.
public final class HotKeys {
    private static var actions: [UInt32: () -> Void] = [:], opener: EventHotKeyRef?
    /// Registers the shortcut for the text field in place of the one before.
    /// Returns false when another app already uses it. Axon then leaves it to that app.
    static func open(_ s: String, _ action: @escaping () -> Void) -> Bool {
        if let opener { UnregisterEventHotKey(opener) }
        opener = nil
        guard let s = Shortcut(s) else { return true }
        // Only an exclusive request tells whether another app has the keys. It is given back at once, so Axon takes no
        // shortcut away from anybody.
        var probe: EventHotKeyRef?
        guard RegisterEventHotKey(UInt32(s.key), UInt32(s.modifiers), EventHotKeyID(signature: 0x4158_4F4E, id: 0), GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &probe) == noErr
        else { return false }
        if let probe { UnregisterEventHotKey(probe) }
        return add(key: s.key, modifiers: s.modifiers, action, &opener)
    }
    /// Returns false when another app already owns the shortcut.
    @discardableResult
    public static func add(key: Int, modifiers: Int, _ action: @escaping () -> Void) -> Bool {
        var ref: EventHotKeyRef?
        return add(key: key, modifiers: modifiers, action, &ref)
    }
    private static func add(key: Int, modifiers: Int, _ action: @escaping () -> Void, _ ref: inout EventHotKeyRef?) -> Bool {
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
        return RegisterEventHotKey(UInt32(key), UInt32(modifiers), EventHotKeyID(signature: 0x4158_4F4E, id: id), GetApplicationEventTarget(), 0, &ref) == noErr
    }
}

/// Tells when the look of glass changes in System Settings.
private final class LookWatch: NSObject {
    let changed: @MainActor () -> Void
    private var appearance: NSKeyValueObservation?
    @MainActor init(_ changed: @escaping @MainActor () -> Void) {
        self.changed = changed
        super.init()
        UserDefaults.standard.addObserver(self, forKeyPath: GlassLook.tintKey, context: nil)
        appearance = NSApplication.shared.observe(\.effectiveAppearance) { _, _ in DispatchQueue.main.async { changed() } }
    }
    deinit { UserDefaults.standard.removeObserver(self, forKeyPath: GlassLook.tintKey) }
    override func observeValue(forKeyPath _: String?, of _: Any?, change _: [NSKeyValueChangeKey: Any]?, context _: UnsafeMutableRawPointer?) { DispatchQueue.main.async { [changed] in changed() } }
}
extension NSWindow.Level { static func + (l: Self, n: Int) -> Self { Self(rawValue: l.rawValue + n) } }
extension NSScreen { var id: CGDirectDisplayID { deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID ?? 0 } }
