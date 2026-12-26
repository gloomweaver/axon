import AVKit
import AppKit
import AxonEngine
import SwiftUI

/// The recorded requests. The list is read again while the page is open.
@MainActor
public final class Traces: ObservableObject {
    let store: TraceStore
    @Published private(set) var list: [Trace] = []
    /// The space that all of them take.
    @Published private(set) var used = 0
    /// The request that is shown in full.
    @Published private(set) var open: Trace?
    /// The steps whose long text is shown whole.
    @Published var whole: Set<Int> = []
    init(_ store: TraceStore = .shared) { self.store = store }

    /// Why the records could not be read or deleted.
    @Published private(set) var problem: String?

    func refresh() async {
        let store = store
        let (now, key, failed) = await Task.detached { (Result { try store.list() }, store.keyProblem, store.failure) }.value
        if keyProblem != key { keyProblem = key }
        if failure != failed { failure = failed }
        if used != store.used { used = store.used }
        attempt {
            let l = try now.get(); if l != list { list = l }
        }
    }
    @Published private(set) var keyProblem: Keys.Problem?
    /// Why the last request was not recorded.
    @Published private(set) var failure: String?
    /// Gets the key, for which macOS may ask. The first time, it is made.
    func unlock() -> Bool { key(store.unlock) }
    func startOver() { _ = key(store.startOver) }
    private func key(_ work: () throws -> Void) -> Bool {
        do { try work() } catch { NSAlert(error: error).runModal(); return false }
        keyProblem = nil
        return true
    }
    func show(_ id: String?) {
        stop(); whole = []
        attempt { open = try id.flatMap(store.load) }
    }
    func delete(_ id: String) {
        stop()
        attempt {
            try store.delete(id); open = nil; list.removeAll { $0.id == id }
        }
    }
    func deleteAll() {
        stop()
        attempt {
            try store.deleteAll(); open = nil; list = []
        }
    }

    /// Called with true before a recording is played, and with false after it. Axon must not listen meanwhile.
    var onPlay: (Bool) -> Void = { _ in }
    @Published private(set) var player: AVAudioPlayer?
    /// Plays what the person said, or stops.
    func play() {
        guard player == nil, let v = open?.voice else { return stop() }
        attempt {
            let p = try AVAudioPlayer(data: v, fileTypeHint: "public.aac-audio")
            player = p
            onPlay(true)
            p.play()
            Task {
                try? await Task.sleep(for: .seconds(p.duration))
                if player === p { stop() }
            }
        }
    }
    private func stop() {
        guard let p = player else { return }
        p.stop(); player = nil
        Task {
            try? await Task.sleep(for: .milliseconds(500)) // until the room is quiet
            if player == nil { onPlay(false) }
        }
    }
    private func attempt(_ work: () throws -> Void) {
        var p: String?
        do { try work() } catch { p = error.localizedDescription }
        if p != problem { problem = p }
    }
}

struct DebugSettings: View {
    @ObservedObject var model: Model
    @ObservedObject var traces: Traces

    var body: some View {
        Group { if let t = traces.open { request(t) } else { requests } }
            .task {
                while !Task.isCancelled {
                    await traces.refresh()
                    try? await Task.sleep(for: .seconds(1))
                }
            }
    }

    @ViewBuilder private var requests: some View {
        Section {
            Toggle(isOn: Binding(get: { Preference.trace.value != "0" }, set: { model.choose(.trace, $0 ? nil : "0") })) {
                Text("Record every request")
                Text(Preference.trace.fixedBy.map { "\($0) decides this." } ?? "While this is off, nothing is recorded at all.")
            }.disabled(Preference.trace.fixedBy != nil)
            limit("Keep them for", .traceDays, TraceStore.days, ["1", "7", "14", "30", "90"]) { $0 == "1" ? "1 day" : "\($0) days" }
            limit("Use at most", .traceSize, TraceStore.megabytes, ["250", "1000", "5000", "20000"]) { Self.size((Int($0) ?? 0) * 1_000_000) }
            LabeledContent("Used now", value: Self.size(traces.used))
            Toggle(isOn: Binding(get: { Preference.traceEncrypt.value == "1" }, set: encrypt)) {
                Text("Encrypt the records")
                Text(
                    Preference.traceEncrypt.fixedBy.map { "\($0) decides this." }
                        ?? "Axon keeps the key in your Keychain, as “Axon”. If you delete it there, the encrypted records can never be read again.")
            }.disabled(Preference.traceEncrypt.fixedBy != nil)
            if let k = traces.keyProblem, k != .none, Preference.traceEncrypt.value == "1" || traces.list.contains(where: \.hidden) {
                LabeledContent {
                    if k == .lost { Button("Make a new key…") { startOver() } } else { Button("Unlock…") { _ = traces.unlock() } }
                } label: {
                    Text(k.localizedDescription).foregroundStyle(.red)
                    if Preference.traceEncrypt.value == "1" { Text("Until this is solved, no request is recorded.") }
                }
            }
        } footer: {
            note(
                "The records stay on this Mac, with your voice when you spoke and the pictures that Axon took. When Axon types a password, the sound and the pictures of that request are left out. Anything else on the screen can be in them."
            )
        }
        Section {
            if let p = traces.problem { Text(p).foregroundStyle(.red) }
            if let f = traces.failure { Text("The last request was not recorded. \(f)").foregroundStyle(.red) }
            if traces.list.isEmpty { Text("Nothing is recorded.").foregroundStyle(.secondary) }
            ForEach(traces.list.prefix(200)) { t in
                Button {
                    traces.show(t.id)
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(t.hidden ? "Encrypted" : t.steps.first?.text ?? "").lineLimit(1)
                            Text(t.started.formatted(date: .abbreviated, time: .standard)).font(.callout).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(t.end.map { "\($0.title)\(t.hidden ? "" : ", ")\(String(format: "%.1f", $0.at)) s" } ?? "").foregroundStyle(t.end?.title == "Failed" ? .red : .secondary)
                        Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
        } header: {
            HStack {
                Text("Requests"); Spacer()
                Button("Delete all") { deleteAll() }.disabled(traces.list.isEmpty && traces.problem == nil)
            }
        }
    }
    private static func size(_ bytes: Int) -> String { bytes.formatted(.byteCount(style: .file)) }
    private func limit(_ title: String, _ p: Preference, _ now: String, _ all: [String], _ name: @escaping (String) -> String) -> some View {
        Picker(title, selection: Binding(get: { now }, set: { model.choose(p, $0) })) {
            ForEach(all.contains(now) ? all : all + [now], id: \.self) { Text(name($0)).tag($0) }
        }.disabled(p.fixedBy != nil)
    }
    private func deleteAll() { if agrees("Delete all recorded requests?", "This cannot be undone.", "Delete all") { traces.deleteAll() } }
    private func encrypt(_ on: Bool) {
        if on {
            if traces.unlock() { model.choose(.traceEncrypt, "1") }
        } else if agrees("Stop encrypting the records?", "Axon decrypts those it has. Then every program that you run can read them.", "Decrypt") {
            model.choose(.traceEncrypt, nil)
        }
    }
    private func startOver() {
        if agrees("Make a new key?", "Everything that Axon encrypted with the old key stays unreadable for good.", "Make a new key") { traces.startOver() }
    }

    @ViewBuilder private func request(_ t: Trace) -> some View {
        Section {
            HStack {
                Button {
                    traces.show(nil)
                } label: {
                    Label("All requests", systemImage: "chevron.left")
                }
                Spacer()
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(t.plain, forType: .string)
                }
                Button("Export…") { export(t) }
                Button("Delete") { traces.delete(t.id) }
            }
        }
        Section(t.started.formatted(date: .abbreviated, time: .standard)) {
            if t.voice != nil {
                Button {
                    traces.play()
                } label: {
                    Label(traces.player == nil ? "Play what you said" : "Stop", systemImage: traces.player == nil ? "play.fill" : "stop.fill")
                }
            }
            ForEach(Array(t.steps.enumerated()), id: \.offset) { i, s in
                StepRow(step: s, media: i == 0 ? nil : t.media[i], whole: traces.whole.contains(i)) { traces.whole.formSymmetricDifference([i]) }
            }
        }
    }
    private func export(_ t: Trace) {
        let p = NSSavePanel()
        p.nameFieldStringValue = "Axon request.txt"
        guard p.runModal() == .OK, let u = p.url else { return }
        do { try t.plain.write(to: u, atomically: true, encoding: .utf8) } catch { NSAlert(error: error).runModal() }
    }
}

/// Asks before something that cannot be undone.
@MainActor func agrees(_ question: String, _ detail: String, _ yes: String) -> Bool {
    let a = NSAlert()
    a.messageText = question
    a.informativeText = detail
    a.addButton(withTitle: yes); a.addButton(withTitle: "Cancel")
    return a.runModal() == .alertFirstButtonReturn
}

struct StepRow: View {
    let step: Trace.Step, media: Media?, whole: Bool
    let toggle: () -> Void
    private static let looks: [Trace.Kind: (name: String, symbol: String)] = [
        .request: ("Request", "person"), .route: ("Route", "arrow.triangle.branch"), .thinking: ("Thinking", "brain"), .model: ("Model", "text.bubble"), .code: ("Code", "curlybraces"),
        .action: ("Action", "cursorarrow.click"), .result: ("Result", "arrow.turn.down.right"), .screen: ("Screen", "macwindow"), .question: ("Question", "questionmark.circle"),
        .error: ("Error", "exclamationmark.triangle"), .end: ("End", "flag.checkered"),
    ]
    private var long: Bool { step.text.count > 400 || step.text.filter(\.isNewline).count > 5 }
    var body: some View {
        let look = Self.looks[step.kind] ?? ("", "circle")
        HStack(alignment: .top, spacing: 10) {
            Text(String(format: "+%.1f s", step.at)).font(.caption).monospacedDigit().foregroundStyle(.secondary).frame(width: 52, alignment: .trailing)
            Image(systemName: look.symbol).frame(width: 18).foregroundStyle(step.kind == .error || step.title == "Failed" ? .red : .accentColor)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline) {
                    Text(look.name).bold(); Text(step.title).foregroundStyle(.secondary).lineLimit(1)
                    Spacer()
                    if let t = step.took { Text(String(format: "%.1f s", t)).font(.caption).monospacedDigit().foregroundStyle(.secondary) }
                }
                if !step.text.isEmpty {
                    Text(step.text).font(.system(.callout, design: .monospaced)).textSelection(.enabled).lineLimit(whole ? nil : 6).frame(maxWidth: .infinity, alignment: .leading)
                }
                if let media { MediaView(media: media, whole: whole, toggle: toggle) }
                if long { Button(whole ? "Show less" : "Show all", action: toggle).buttonStyle(.link).font(.caption) }
            }
        }
    }
}
