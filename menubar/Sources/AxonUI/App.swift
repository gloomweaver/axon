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
    @Published public var logoVisible = true
    public let engine: Engine
    /// Shows or hides the Peek window when the agent asks for it.
    var onPeek: (Bool) -> Void = { _ in }
    var onEditSkill: (Skill) -> Void = { _ in }, onReview: (Skill) -> Void = { _ in }
    private var control: ControlServer?
    private let linuxWindows = LinuxWindows()

    public init() {
        let box = LinuxSandbox()
        box.windows = linuxWindows; box.screen = LinuxWindows.pixels
        box.onAttach = { [linuxWindows] in linuxWindows.attach($0) }
        engine = Engine(linux: box)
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
        // `defaults write dev.axon.app Listen -bool false` keeps the microphone off for good.
        if UserDefaults.standard.object(forKey: "Listen") as? Bool != false {
            do { try await engine.listen(to: Microphone().chunks()) } catch { engine.fail(error) }
        }
    }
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
        Divider()
        Picker("Run on", selection: Binding(get: { model.state.mode }, set: { m in Task { await model.engine.setTarget(m) } })) {
            ForEach(Self.targets, id: \.0) { Text($0.1).tag($0.0) }
        }.disabled(model.engine.busy)
        if model.state.peek != nil { Button("Peek at the sandbox", action: peek) }
        Button("Dictate") { model.engine.toggleDictation() }.keyboardShortcut("d", modifiers: [.option, .command])
        SkillsMenu(model: model)
        Button(model.state.muted ? "Turn the microphone on" : "Mute the microphone") { model.engine.muted.toggle() }
        Toggle("Show the logo", isOn: $model.logoVisible)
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

/// What is being typed or edited. The Command Line Tools have no macro for @State.
final class Editing<T>: ObservableObject {
    @Published var value: T
    @Published var problem = ""
    init(_ v: T) { value = v }
}

struct Ask: View {
    let question: Snapshot.Question
    let answer: (Bool) -> Void
    var fill: (String?) -> Void = { _ in }
    @ObservedObject var text = Editing("")
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(question.wantsText ? "Axon needs to know:" : "Axon wants to:").font(.caption).foregroundStyle(.secondary)
            Text(question.text).font(.callout).textSelection(.enabled).lineLimit(8).fixedSize(horizontal: false, vertical: true)
            if question.wantsText {
                TextField("", text: $text.value).textFieldStyle(.roundedBorder).onSubmit { fill(text.value) }
                HStack {
                    Spacer(); Button("Cancel") { fill(nil) }; Button("Continue") { fill(text.value) }
                }
            } else {
                HStack {
                    Spacer(); Button("Don't allow") { answer(false) }; Button("Allow once") { answer(true) }
                }
            }
        }
        .padding(14).frame(width: 340).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
    }
}

/// A borderless panel that can take typed text without making Axon the active app.
final class KeyPanel: NSPanel { override var canBecomeKey: Bool { true } }

/// The logo at the top center. It never takes focus and lets every click through.
@MainActor
public final class Panels {
    private let model: Model
    private let logo: NSPanel
    private let ask: NSPanel
    private var asked: String?
    private let recording: NSPanel
    private var review: NSWindow?, reviewed: Skill?
    private var peek: NSPanel?
    private var client: VNCClient?
    private var watch: [Any] = []

    static func panel(_ level: NSWindow.Level, clickThrough: Bool) -> NSPanel {
        let p = KeyPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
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
        recording = Self.panel(.statusBar, clickThrough: true)
        recording.contentView = NSHostingView(rootView: RecordingLine(model: model))
        logo.contentView = NSHostingView(rootView: Overlay(model: model))
        logo.setContentSize(logo.contentView!.fittingSize)
        place()
        model.onEditSkill = { [weak self] in self?.openReview($0, saved: true) }
        model.onReview = { [weak self] in self?.openReview($0, saved: false) }
        model.onPeek = { [weak self] in $0 ? self?.openPeek() : self?.peek?.close() }
        watch.append(model.$logoVisible.sink { [weak self] in $0 ? self?.logo.orderFrontRegardless() : self?.logo.orderOut(nil) })
        watch.append(
            model.$state.sink { [weak self] s in
                self?.show(s.question)
                self?.show(s.recording)
                self?.offer(s.draft)
            })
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
    private func show(_ r: Recording?) {
        guard r != nil else { return recording.orderOut(nil) }
        // The view reads the state right after this, so the size follows in the next turn.
        DispatchQueue.main.async { [self] in
            guard model.state.recording != nil, let v = recording.contentView, let s = NSScreen.screens.first else { return }
            recording.setContentSize(v.fittingSize)
            recording.setFrameTopLeftPoint(NSPoint(x: s.frame.midX - recording.frame.width / 2, y: s.visibleFrame.maxY + 4 - logo.frame.height))
            recording.orderFrontRegardless()
        }
    }
    private func offer(_ draft: Skill?) {
        guard draft != reviewed else { return }
        let had = reviewed != nil
        reviewed = draft
        if let draft { openReview(draft, saved: false) } else if had { review?.close() } // saved or discarded by voice
    }
    /// Shows what was recorded, before it is kept or when it is changed later.
    private func openReview(_ skill: Skill, saved: Bool) {
        let w = review ?? NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 460), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        w.title = saved ? "Edit skill" : "Check the new skill"
        w.isReleasedWhenClosed = false
        w.level = .floating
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
    private func show(_ q: Snapshot.Question?) {
        guard q?.id != asked else { return }
        asked = q?.id
        guard let q else { return ask.orderOut(nil) }
        let v = NSHostingView(
            rootView: Ask(
                question: q,
                answer: { [weak self] yes in
                    self?.ask.orderOut(nil)
                    self?.model.engine.answer(q.id, yes)
                },
                fill: { [weak self] text in
                    self?.ask.orderOut(nil)
                    self?.model.engine.fill(q.id, text)
                }))
        ask.contentView = v
        ask.setContentSize(v.fittingSize)
        place()
        ask.orderFrontRegardless()
        if q.wantsText { ask.makeKey() }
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
