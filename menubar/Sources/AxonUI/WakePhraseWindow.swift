import AppKit
import AxonEngine
import SwiftUI

/// What is typed in the window. The Command Line Tools have no macro for @State.
@MainActor
final class Draft: ObservableObject { @Published var text = ""; @Published var problem = "" }

/// The window that teaches Axon a new wake phrase.
struct WakePhraseView: View {
    @ObservedObject var setup: WakeSetup
    let current: String, own: Bool
    @ObservedObject var draft: Draft
    let useDefault: () -> Void, close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            content
            Spacer(minLength: 0)
            buttons
        }
        .padding(20).frame(width: 440, height: 300, alignment: .topLeading)
    }

    @ViewBuilder private var content: some View {
        switch setup.step {
        case .choosing: choosing
        case .recording:
            title("Say “\(setup.phrase.text)”")
            Text("Say it the way you will call Axon, with a short pause after each time. Vary your distance and tone a little.").foregroundStyle(.secondary)
            progress(WakeSetup.takes); microphone
        case .reading:
            title("Read this aloud")
            Text("“\(setup.sentences[min(setup.done, setup.sentences.count - 1)])”").font(.title3)
            Text("This teaches Axon that ordinary speech in your voice is not the phrase.").foregroundStyle(.secondary)
            progress(setup.sentences.count); microphone
        case .training(let p):
            title("Learning “\(setup.phrase.text)”")
            ProgressView(value: p)
            Text("This takes a few minutes at most and runs only on this Mac. “\(current)” works until you accept the new phrase.").foregroundStyle(.secondary)
        case .trying:
            title("Try it: say “\(setup.phrase.text)”")
            Text("Axon only counts here and runs nothing. Try it from where you usually sit.").foregroundStyle(.secondary)
            progress(WakeSetup.tries); microphone
            if setup.falseTriggersPerHour >= 8 {
                Label(
                    "In recorded sound this phrase woke up \(Int(setup.falseTriggersPerHour.rounded())) times an hour by mistake. A longer or rarer phrase works better.",
                    systemImage: "exclamationmark.triangle"
                )
                .font(.callout)
            }
        case .failed(let why):
            title("That did not work")
            Text(why)
        }
    }
    @ViewBuilder private var choosing: some View {
        title("Choose what wakes Axon")
        Text("Now: “\(current)”. A rare name or two words work best. You can also type “Axon” to teach it your voice.").foregroundStyle(.secondary)
        TextField("New phrase", text: $draft.text).textFieldStyle(.roundedBorder).font(.title3).onSubmit { start() }
        let advice = WakePhrase(draft.text).advice
        if let advice, !draft.text.isEmpty { Label(advice.text, systemImage: advice.blocks ? "xmark.circle" : "exclamationmark.triangle").font(.callout) }
        Text("You will say it \(WakeSetup.takes) times and read \(setup.sentences.count) sentences. The recordings are never written to disk, and Axon forgets them when you finish.")
            .font(.callout).foregroundStyle(.secondary)
        if !draft.problem.isEmpty { Label(draft.problem, systemImage: "exclamationmark.triangle").font(.callout) }
    }
    private func title(_ s: String) -> some View { Text(s).font(.title2).bold() }
    private func progress(_ total: Int) -> some View {
        HStack(spacing: 6) { ForEach(0..<total, id: \.self) { Image(systemName: $0 < setup.done ? "checkmark.circle.fill" : "circle") } }
            .font(.title3).accessibilityElement(children: .ignore).accessibilityLabel("\(min(setup.done, total)) of \(total)")
    }
    @ViewBuilder private var microphone: some View {
        if setup.microphoneOff {
            HStack {
                Text("The microphone is off."); Button("Turn it on") { setup.turnMicrophoneOn() }
            }
        } else {
            ProgressView(value: setup.level).tint(.secondary).accessibilityLabel("Microphone level")
            Text(setup.note.isEmpty ? " " : setup.note).font(.callout).lineLimit(2)
        }
    }
    private var buttons: some View {
        HStack {
            if setup.step == .choosing, own {
                Button("Go back to “Axon”") {
                    useDefault(); close()
                }
            }
            Spacer()
            Button("Cancel") { close() }.keyboardShortcut(.cancelAction)
            switch setup.step {
            case .choosing: Button("Start recording") { start() }.keyboardShortcut(.defaultAction).disabled(WakePhrase(draft.text).advice?.blocks == true)
            case .trying:
                Button("Record again") { setup.record(setup.phrase.text) }
                Button("Use “\(setup.phrase.text)”") {
                    do { try setup.accept(); close() } catch { draft.problem = error.localizedDescription; setup.cancel() }
                }.keyboardShortcut(.defaultAction).disabled(!setup.recommended)
            case .failed: Button("Start over") { setup.cancel() }.keyboardShortcut(.defaultAction)
            default: EmptyView()
            }
        }
    }
    private func start() {
        draft.problem = setup.blocked ?? ""
        if draft.problem.isEmpty { setup.record(draft.text) }
    }
}

@MainActor
public final class WakePhraseWindow: NSObject, NSWindowDelegate {
    private var window: NSWindow?, setup: WakeSetup?
    public func open(_ engine: Engine) {
        if let window { return front(window) }
        let s = WakeSetup(engine)
        let w = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.title = "Wake phrase"
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.contentView = NSHostingView(
            rootView: WakePhraseView(
                setup: s, current: engine.phrase.text, own: engine.hasOwnPhrase, draft: Draft(),
                useDefault: { do { try engine.useDefaultPhrase() } catch { engine.fail(error) } },
                close: { [weak w] in w?.close() }))
        w.setContentSize(w.contentView!.fittingSize)
        w.center()
        window = w; setup = s
        front(w)
    }
    private func front(_ w: NSWindow) { NSApp.activate(); w.makeKeyAndOrderFront(nil) }
    public func windowWillClose(_: Notification) { setup?.cancel(); setup = nil; window = nil }
}
