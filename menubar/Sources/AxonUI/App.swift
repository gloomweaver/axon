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
    /// Acts on any spoken phrase without saying the wake word first.
    @Published var alwaysListen = UserDefaults.standard.bool(forKey: "AlwaysListen") {
        didSet {
            UserDefaults.standard.set(alwaysListen, forKey: "AlwaysListen")
            engine.alwaysListen = alwaysListen
        }
    }
    /// Removes the Mac's speaker audio from the microphone.
    @Published var echoCancellation = UserDefaults.standard.object(forKey: "EchoCancellation") as? Bool != false {
        didSet {
            UserDefaults.standard.set(echoCancellation, forKey: "EchoCancellation")
            mic?.setEchoCancellation(echoCancellation)
        }
    }
    /// Plays a soft chime when the wake word is heard.
    @Published var wakeChime = UserDefaults.standard.object(forKey: "WakeChime") as? Bool != false {
        didSet {
            UserDefaults.standard.set(wakeChime, forKey: "WakeChime")
            engine.wakeChime = wakeChime
        }
    }
    /// Live normalized microphone level (0...1) for soundwave meters.
    @Published var audioLevel: Float = 0
    private var ears: Task<Void, Never>?, mic: Microphone?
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
        engine.alwaysListen = alwaysListen
        engine.wakeChime = wakeChime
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
                if abs(engine.audioLevel - audioLevel) > 0.015 || (engine.audioLevel == 0 && audioLevel != 0) { audioLevel = engine.audioLevel }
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
        ears?.cancel(); mic = nil
        guard voice, listens else { audioLevel = 0; return }
        ears = Task {
            do {
                while !models.has(.hearing) { try await Task.sleep(for: .milliseconds(500)) }
                let m = Microphone(sounds: engine.sounds, echoCancellation: echoCancellation)
                mic = m
                try await engine.listen(to: m.chunks(), pause: m.pause, playing: { m.playing })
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
        case .think, .visionThink, .codeThink, .trace, .memories, .openRouterVision: break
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
    @Environment(\.dismiss) private var dismiss
    public init(model: Model, peek: @escaping (Bool) -> Void, reasoning: @escaping () -> Void) { self.model = model; self.peek = peek; self.reasoning = reasoning }
    static let targets: [(Mode, String, String)] = [
        (.hostCurrent, "Screen", "display"),
        (.hostVirtual, "Hidden", "rectangle.dashed"),
        (.vmMacOS, "macOS", "macwindow"),
        (.vmLinux, "Linux", "terminal"),
    ]

    private var moodColor: Color {
        let h = Icons.hue(model.mood)
        return Color(red: h.r, green: h.g, blue: h.b)
    }
    private var moodLabel: String {
        if model.state.muted { return "Muted" }
        switch model.mood {
        case .idle: return model.alwaysListen && model.listens ? "Always listening" : "Ready"
        case .listening: return "Listening"
        case .dictating: return "Dictating"
        case .thinking: return "Thinking"
        case .acting: return "Acting"
        case .confirming: return "Waiting"
        case .recording: return "Recording"
        case .error: return "Error"
        case .stopped: return "Stopped"
        }
    }
    private var activeModelShort: String {
        let m = Config.model
        if m == "apple" { return "Apple" }
        if m.hasPrefix("openrouter/") { return String(m.dropFirst("openrouter/".count)).split(separator: "/").last.map(String.init) ?? m }
        return m
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Header: Mood orb, title, status pill & active model chip
                HStack(spacing: 9) {
                    MoodOrb(mood: model.mood, size: 9)
                    Text("Axon").font(.system(size: 14, weight: .semibold))
                    Text(moodLabel)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(moodColor)
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .background(moodColor.opacity(0.14), in: Capsule())
                        .overlay(Capsule().strokeBorder(moodColor.opacity(0.28), lineWidth: 0.6))
                    Spacer(minLength: 4)
                    Button {
                        dismiss()
                        model.settings.open(model, .models)
                    } label: {
                        Text(activeModelShort)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .padding(.horizontal, 7).padding(.vertical, 3)
                            .background(Color.primary.opacity(0.06), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("Change model in Settings")
                }

                // Missing models alert banner if needed
                if let missing = ModelsLine.text(model.models) {
                    Button {
                        dismiss()
                        model.settings.open(model, .models)
                    } label: {
                        HStack(spacing: 7) {
                            Image(systemName: "arrow.down.circle.fill").foregroundStyle(.orange)
                            Text(missing).font(.system(size: 11.5, weight: .medium)).lineLimit(2)
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 10).padding(.vertical, 7)
                        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.orange.opacity(0.3), lineWidth: 0.75))
                    }
                    .buttonStyle(.plain)
                }

                // Primary Action Row: Ask Axon + Dictate + Mic Mute + Stop
                HStack(spacing: 6) {
                    Button {
                        dismiss()
                        model.typing = true
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "sparkles").font(.system(size: 11.5, weight: .semibold))
                            Text("Ask Axon…").font(.system(size: 12.5, weight: .medium))
                            Spacer(minLength: 4)
                            if let sc = Shortcut(model.shortcut)?.text {
                                Text(sc)
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 5).padding(.vertical, 1.5)
                                    .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                            }
                        }
                        .padding(.horizontal, 10).padding(.vertical, 7)
                        .frame(maxWidth: .infinity)
                        .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75))
                    }
                    .buttonStyle(.plain)

                    Button {
                        dismiss()
                        model.engine.toggleDictation()
                    } label: {
                        Image(systemName: model.mood == .dictating ? "waveform" : "mic.badge.plus")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(model.mood == .dictating ? moodColor : .primary)
                            .frame(width: 32, height: 32)
                            .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75))
                    }
                    .buttonStyle(.plain)
                    .disabled(!model.listens)
                    .help("Dictate (⌥⌘D)")

                    Button {
                        model.alwaysListen.toggle()
                        if model.alwaysListen { model.engine.muted = false }
                    } label: {
                        Image(systemName: model.alwaysListen ? "ear.fill" : "ear")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(model.alwaysListen ? Color(red: 0.22, green: 0.74, blue: 0.97) : .primary)
                            .frame(width: 32, height: 32)
                            .background((model.alwaysListen ? Color(red: 0.22, green: 0.74, blue: 0.97).opacity(0.16) : Color.primary.opacity(0.08)), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder((model.alwaysListen ? Color(red: 0.22, green: 0.74, blue: 0.97).opacity(0.45) : Color.primary.opacity(0.12)), lineWidth: 0.75))
                    }
                    .buttonStyle(.plain)
                    .disabled(!model.listens)
                    .help(model.alwaysListen ? "Always listen is on (no wake word)" : "Turn on Always listen (no wake word)")

                    Button {
                        model.engine.muted.toggle()
                    } label: {
                        Image(systemName: model.state.muted ? "mic.slash.fill" : "mic.fill")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(model.state.muted ? .red : .primary)
                            .frame(width: 32, height: 32)
                            .background((model.state.muted ? Color.red.opacity(0.14) : Color.primary.opacity(0.08)), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder((model.state.muted ? Color.red.opacity(0.35) : Color.primary.opacity(0.12)), lineWidth: 0.75))
                    }
                    .buttonStyle(.plain)
                    .disabled(!model.listens)
                    .help(model.state.muted ? "Unmute microphone" : "Mute microphone")
                }

                if model.engine.busy || model.state.speaking {
                    HStack(spacing: 6) {
                        if model.state.speaking {
                            Button {
                                model.engine.hush()
                            } label: {
                                Label("Stop speaking", systemImage: "speaker.slash.fill")
                                    .font(.system(size: 11.5, weight: .medium))
                                    .frame(maxWidth: .infinity).padding(.vertical, 6)
                                    .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                            }.buttonStyle(.plain)
                        }
                        if model.engine.busy {
                            Button {
                                dismiss()
                                Task { await model.engine.panic() }
                            } label: {
                                Label("Stop task", systemImage: "stop.fill")
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .frame(maxWidth: .infinity).padding(.vertical, 6)
                                    .background(Color.red.opacity(0.85), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                            }.buttonStyle(.plain)
                        }
                    }
                }

                // Last heard / result snippet
                if !model.state.heard.isEmpty || !model.state.last.isEmpty {
                    VStack(alignment: .leading, spacing: 3) {
                        if !model.state.heard.isEmpty {
                            Text("“\(model.state.heard.prefix(90))”")
                                .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                        }
                        if !model.state.last.isEmpty {
                            Text(String(model.state.last.prefix(110)))
                                .font(.system(size: 11.5)).foregroundStyle(.primary.opacity(0.9)).lineLimit(2)
                        }
                    }
                    .padding(.horizontal, 10).padding(.vertical, 7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                }

                if model.shortcutTaken {
                    Text("Shortcut conflict — pick another in Shortcut menu.")
                        .font(.system(size: 11)).foregroundStyle(.orange)
                } else if let app = model.rival {
                    Text("\(app) also uses this shortcut.")
                        .font(.system(size: 11)).foregroundStyle(.orange)
                }

                TendrilRule(accent: moodColor)

                // Run on target segmented glass bar
                VStack(alignment: .leading, spacing: 5) {
                    Text("RUN ON").font(.system(size: 9.5, weight: .semibold)).foregroundStyle(.secondary).tracking(0.6)
                    HStack(spacing: 4) {
                        ForEach(Self.targets, id: \.0) { target, title, icon in
                            let selected = model.state.mode == target
                            Button {
                                Task { await model.engine.setTarget(target) }
                            } label: {
                                VStack(spacing: 3) {
                                    Image(systemName: icon).font(.system(size: 11.5, weight: selected ? .semibold : .regular))
                                    Text(title).font(.system(size: 10.5, weight: selected ? .semibold : .regular))
                                }
                                .frame(maxWidth: .infinity).padding(.vertical, 6)
                                .foregroundStyle(selected ? moodColor : .secondary)
                                .background(selected ? moodColor.opacity(0.15) : Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(selected ? moodColor.opacity(0.35) : Color.clear, lineWidth: 0.75))
                            }
                            .buttonStyle(.plain)
                            .disabled(model.engine.busy)
                        }
                    }
                }

                // Quick actions
                VStack(spacing: 2) {
                    if model.state.peek != nil {
                        MenuRow(icon: "eye", title: "Peek at the sandbox") { dismiss(); peek(false) }
                        MenuRow(icon: "macwindow", title: "Show only its front window") { dismiss(); peek(true) }
                    }
                    MenuRow(icon: "list.bullet.rectangle", title: "Steps & reasoning") { dismiss(); reasoning() }
                    MenuRow(icon: "play.circle", title: "Play overlay demo", disabled: model.engine.busy) { dismiss(); model.playDemo() }
                    MenuRow(icon: "waveform.badge.mic", title: "Change wake phrase…") { dismiss(); model.wakePhrase.open(model.engine) }
                }

                // Compact submenus row
                HStack(spacing: 6) {
                    Menu {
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
                        Divider()
                        Picker("Typing shortcut", selection: $model.shortcut) {
                            ForEach(Shortcut.choices + (Shortcut.choices.contains(model.shortcut) ? [] : [model.shortcut]), id: \.self) {
                                Text(Shortcut($0)?.text ?? "None").tag($0)
                            }
                        }
                    } label: {
                        Text("Overlay").font(.system(size: 11, weight: .medium))
                    }
                    .menuStyle(.borderlessButton)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7, style: .continuous))

                    SkillsMenu(model: model)
                        .font(.system(size: 11, weight: .medium))
                        .menuStyle(.borderlessButton)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7, style: .continuous))

                    TriggersMenu(model: model)
                        .font(.system(size: 11, weight: .medium))
                        .menuStyle(.borderlessButton)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                }

                TendrilRule(accent: moodColor)

                // Footer: Settings + Quit
                HStack {
                    Button {
                        dismiss()
                        model.settings.open(model)
                    } label: {
                        Label("Settings…", systemImage: "gearshape")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(",", modifiers: .command)

                    Spacer()

                    Button {
                        model.quit()
                    } label: {
                        Text("Quit")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut("q", modifiers: .command)
                }
            }
            .padding(14)
            .frame(width: 312)
    }
}

private struct MenuRow: View {
    let icon: String, title: String
    var disabled = false
    let action: () -> Void
    @StateObject private var hover = Editing(false)
    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(width: 16)
                Text(title).font(.system(size: 12.5))
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            .background(hover.value ? Color.primary.opacity(0.08) : Color.clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .onHover { hover.value = $0 }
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
    private let web = panel(clickThrough: true), pods = panel(clickThrough: true), ask = panel(clickThrough: false), cell = panel(clickThrough: false)
    private let recording = panel(clickThrough: true)
    private let stage = Stage(), view = WebView(), button = CellButton()
    private lazy var field = Field(stage: stage)
    private var asked: String?, askPlace = -1, askRect = CGRect.zero, askRoom = CGRect.zero
    private var edge: Edge?, hides = false, podsRoom = Panels.all
    private var review: NSWindow?, reviewed: Skill?
    private var peek: NSWindow?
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
        watch.append(
            model.$audioLevel
                .receive(on: DispatchQueue.main)
                .sink { [weak self] level in
                    MainActor.assumeIsolated {
                        guard let self, self.model.mood == .listening || self.model.mood == .dictating else { return }
                        self.stage.level = level
                    }
                }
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
        let top = model.typing ? field.rect.maxY + 10 : Scene.top
        question(state.question, top, place: rects.count)
        let shown = model.logoVisible || model.typing || state.question != nil
        let plan = shown ? Pod.plan(state, mood: mood, top: top) : []
        rects += plan.map(\.rect)
        if asked != nil { rects.append(askRect) }

        stage.mood = mood
        stage.level = model.audioLevel
        if model.engine.busy, !stage.busy { stage.started = Date() }
        if !model.engine.busy { stage.started = nil }
        stage.busy = model.engine.busy
        stage.stop = { [weak self] in Task { await self?.model.engine.panic() } }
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

        let body = next != .resting ? CGRect(x: -58, y: 0, width: 116, height: 26) : CGRect(x: -58, y: 0, width: 116, height: 26)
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
        // A long answer or active task (with the Stop button) needs mouse clicks on the island, shrinking the window to the card rect so clicks outside pass through.
        let interactive = settled && (stage.pods.contains { $0.value.long } || model.engine.busy)
        let room = interactive ? f.panes.map(\.rect).reduce(CGRect.null) { $0.union($1) }.insetBy(dx: -20, dy: -20).integral : Self.all
        pods.ignoresMouseEvents = !interactive
        if !interactive { model.reading = false }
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

    /// A regular window that shows the headless sandbox, or only the window in front there.
    public func openPeek(oneWindow: Bool = false) {
        guard let url = model.state.peek, let c = VNCClient(url: url) else { return }
        client?.stop(); follow?.cancel()
        let w = peek ?? NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 450), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        w.title = "Sandbox"
        w.level = .normal
        w.collectionBehavior = .fullScreenPrimary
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
        NSApp.activate()
        w.makeKeyAndOrderFront(nil)
    }
    /// Follows the window in front in the sandbox and gives this window its size.
    private func keepUp(_ w: NSWindow?, _ view: PeekView?, _ c: VNCClient) async {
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
