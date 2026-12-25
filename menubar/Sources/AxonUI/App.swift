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
    let peek: (_ oneWindow: Bool) -> Void
    public init(model: Model, peek: @escaping (Bool) -> Void) { self.model = model; self.peek = peek }
    static let targets = [(Mode.hostCurrent, "This screen"), (.hostVirtual, "Hidden display"), (.vmMacOS, "macOS sandbox"), (.vmLinux, "Linux sandbox")]

    public var body: some View {
        if !model.state.heard.isEmpty { Text(model.state.heard.prefix(80)) }
        Text(model.state.last.prefix(80))
        Divider()
        Picker("Run on", selection: Binding(get: { model.state.mode }, set: { m in Task { await model.engine.setTarget(m) } })) {
            ForEach(Self.targets, id: \.0) { Text($0.1).tag($0.0) }
        }.disabled(model.engine.busy)
        if model.state.peek != nil {
            Button("Peek at the sandbox") { peek(false) }
            Button("Show only its front window") { peek(true) }
        }
        Button("Dictate") { model.engine.toggleDictation() }.keyboardShortcut("d", modifiers: [.option, .command])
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
    private var client: VNCClient?
    private var follow: Task<Void, Never>?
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
