import AppKit
import AxonEngine
import SwiftUI
import UniformTypeIdentifiers

/// One line of a comparison. Lines that are far from every change are left out, except the first one, which says what the program is for.
struct DiffLine: Equatable {
    enum Kind { case same, old, new, gap }
    let kind: Kind, text: String

    static func between(_ old: String, _ new: String, around: Int = 3) -> [DiffLine] {
        let a = lines(old), b = lines(new), d = b.difference(from: a)
        var gone = Set<Int>(), come = Set<Int>(), all: [DiffLine] = []
        for c in d {
            switch c {
            case .remove(let i, _, _): gone.insert(i);
            case .insert(let i, _, _): come.insert(i)
            }
        }
        var i = 0, j = 0
        while i < a.count || j < b.count {
            if gone.contains(i) {
                all.append(.init(kind: .old, text: a[i])); i += 1
            } else if come.contains(j) {
                all.append(.init(kind: .new, text: b[j])); j += 1
            } else {
                all.append(.init(kind: .same, text: a[i])); i += 1; j += 1
            }
        }
        var near = [Bool](repeating: false, count: all.count)
        for (n, l) in all.enumerated() where l.kind != .same { for k in max(0, n - around)...min(all.count - 1, n + around) { near[k] = true } }
        if !near.isEmpty { near[0] = true }
        var out: [DiffLine] = []
        for (n, l) in all.enumerated() { if near[n] { out.append(l) } else if out.last?.kind != .gap { out.append(.init(kind: .gap, text: "…")) } }
        return out
    }
    private static func lines(_ s: String) -> [String] { s.isEmpty ? [] : (s.hasSuffix("\n") ? String(s.dropLast()) : s).split(separator: "\n", omittingEmptySubsequences: false).map(String.init) }

    /// Characters that cannot be seen, or that turn the direction of the text, are spelled out. They could hide what a program does.
    static func visible(_ s: String) -> String {
        s.unicodeScalars.map { u in
            switch u.properties.generalCategory {
            case .control where u != "\t" && u != "\n", .format, .lineSeparator, .paragraphSeparator, .privateUse, .unassigned: "\\u{\(String(u.value, radix: 16))}"
            case .spaceSeparator where u != " ": "\\u{\(String(u.value, radix: 16))}"
            default: String(u)
            }
        }.joined()
    }
}

/// The saved programs. The list is read again while the page is open.
@MainActor
public final class Programs: ObservableObject {
    struct Change: Equatable { let old: String, new: String }
    let store: ProgramStore
    @Published private(set) var list: [ProgramInfo] = []
    @Published private(set) var days = 7.0
    @Published private(set) var keyProblem: Keys.Problem?
    @Published private(set) var problem: String?
    /// The program that is shown in full.
    @Published private(set) var open: String?
    @Published private(set) var text = ""
    @Published private(set) var change: Change?
    /// False for a moment after the change on screen became another one, so that nobody agrees to what they have not seen.
    @Published private(set) var settled = true
    @Published private(set) var optimizing = false
    private var turn = 0
    init(_ store: ProgramStore = .init()) { self.store = store }

    var shown: ProgramInfo? { list.first { $0.id == open } }

    private struct Now: Sendable { var list: [ProgramInfo] = [], days = 7.0, text = "", change: Change? }
    func refresh() async {
        let store = store, id = open, turn = turn
        let now = await Task.detached {
            Result {
                var n = Now(list: try store.list(), days: try store.defaultDays())
                if let id, n.list.contains(where: { $0.id == id }) { n.text = try store.text(id); n.change = try store.change(id).map { Change(old: $0.old, new: $0.new) } }
                return n
            }
        }.value
        guard turn == self.turn else { return } // the person did something meanwhile
        var key: Keys.Problem?, other: String?
        switch now {
        case .success(let n):
            if list != n.list { list = n.list }
            if days != n.days { days = n.days }
            if text != n.text { text = n.text }
            if change != n.change { change = n.change; settle() }
            if open != nil, shown == nil { open = nil }
        case .failure(let e):
            key = e as? Keys.Problem
            if key == nil { other = e.localizedDescription } else { list = []; open = nil; change = nil; text = "" }
        }
        if keyProblem != key { keyProblem = key }
        if problem != other { problem = other }
    }
    private func settle() {
        settled = false
        let c = change
        Task {
            try? await Task.sleep(for: .seconds(1))
            if change == c { settled = true }
        }
    }
    func show(_ id: String?) async {
        turn += 1; open = id; text = ""; change = nil
        await refresh()
    }
    /// Shows an error in a dialog, because it answers a click.
    func act(_ work: (ProgramStore) throws -> Void) {
        turn += 1
        do { try work(store) } catch { NSAlert(error: error).runModal() }
        Task { await refresh() }
    }
    /// Takes over the text on screen, and no other.
    func approve() {
        guard settled, let id = open, let c = change, !c.new.isEmpty else { return }
        act { try $0.approve(id, c.new) }
    }
    /// Opens a copy in the person's editor.
    func edit() {
        guard let id = open else { return }
        act { store in
            let f = try store.draft(id)
            guard let app = Self.editor(for: f) else { throw CocoaError(.fileNoSuchFile) }
            NSWorkspace.shared.open([f], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
        }
    }
    /// Asks the program-writing model to rewrite the saved program as a draft so the person can review the diff before approving.
    func optimize() async {
        guard !optimizing, let id = open, let p = shown, p.state == .ready else { return }
        optimizing = true
        defer { optimizing = false }
        let store = store
        do {
            let current = try await Task.detached { try store.text(id) }.value
            let better = try await ProgramOptimizer.optimize(current)
            try await Task.detached { try store.saveDraft(id, code: better) }.value
            turn += 1
            await refresh()
        } catch {
            NSAlert(error: error).runModal()
        }
    }
    /// What opens such files, or what opens plain text when that is a browser, which could not edit it.
    static func editor(for f: URL) -> URL? {
        let w = NSWorkspace.shared, app = w.urlForApplication(toOpen: f)
        if let app, !w.urlsForApplications(toOpen: URL(string: "https://example.com")!).contains(app) { return app }
        return w.urlForApplication(toOpen: .plainText)
    }
}

struct ProgramSettings: View {
    @ObservedObject var programs: Programs
    var body: some View {
        Group { if let p = programs.shown { program(p) } else { list } }
            .task {
                while !Task.isCancelled {
                    await programs.refresh()
                    try? await Task.sleep(for: .seconds(1))
                }
            }
    }

    @ViewBuilder private var list: some View {
        Section {
            if let k = programs.keyProblem {
                LabeledContent {
                    switch k {
                    case .none: Button("Keep programs…") { programs.act { try $0.unlock() } }
                    case .refused: Button("Unlock…") { programs.act { try $0.unlock() } }
                    case .lost: Button("Make a new key…") { startOver() }
                    }
                } label: {
                    if k == .none { Text("Axon does not keep its programs yet") } else { Text(k.localizedDescription).foregroundStyle(.red) }
                    Text(k == .none ? "Axon then makes a key in your Keychain, so that no other program can change them unnoticed." : "Until this is solved, no program is saved or used again.")
                }
            } else {
                Picker(selection: Binding(get: { programs.days }, set: { d in programs.act { try $0.setDefaultDays(d) } })) {
                    ForEach(Self.days(with: programs.days), id: \.self) { Text(Self.name($0)).tag($0) }
                } label: {
                    Text("Delete a program when unused for")
                    Text("Each one can have its own time.")
                }
            }
        } footer: {
            note("When a program did its task, Axon can keep it and use it again. One that was changed outside this page does not run until you agree.")
        }
        if programs.keyProblem == nil {
            Section("Programs") {
                if let p = programs.problem { Text(p).foregroundStyle(.red) } else if programs.list.isEmpty { Text("There are none.").foregroundStyle(.secondary) }
                ForEach(programs.list) { p in
                    Button {
                        Task { await programs.show(p.id) }
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(Self.title(p)).lineLimit(1)
                                Text(p.state == .added ? "Not from Axon" : "\(p.app), \(Self.uses(p))\(p.times == 0 ? "" : ", last \(p.used.formatted(date: .abbreviated, time: .shortened))")").font(
                                    .callout
                                ).foregroundStyle(
                                    .secondary)
                            }
                            Spacer()
                            if p.state != .ready { Text("Blocked").foregroundStyle(.red) } else if p.hasDraft { Text("Being edited").foregroundStyle(.secondary) }
                            Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
            }
        }
    }

    @ViewBuilder private func program(_ p: ProgramInfo) -> some View {
        Section {
            HStack {
                Button {
                    Task { await programs.show(nil) }
                } label: {
                    Label("All programs", systemImage: "chevron.left")
                }
                Spacer()
                if p.state == .ready {
                    Button(programs.optimizing ? "Optimizing…" : "Optimize") { Task { await programs.optimize() } }
                        .disabled(programs.optimizing)
                    Button("Edit") { programs.edit() }
                        .disabled(programs.optimizing)
                }
                Button("Delete") { if agrees("Delete this program?", "This cannot be undone.", "Delete") { programs.act { try $0.delete(p.id) } } }
            }
        }
        Section(Self.title(p)) {
            if p.state != .added {
                LabeledContent("App", value: p.app)
                LabeledContent("Used", value: p.times == 0 ? "Not yet" : "\(p.times == 1 ? "Once" : "\(p.times) times"), last \(p.used.formatted(date: .abbreviated, time: .shortened))")
                if p.times > 0 { LabeledContent("Worked", value: "\(p.successes) of \(p.times)") }
                LabeledContent("Saved", value: p.created.formatted(date: .abbreviated, time: .shortened))
                Picker(selection: Binding(get: { p.keep }, set: { k in programs.act { try $0.setKeep(p.id, k) } })) {
                    Text("Standard, \(Self.name(programs.days))").tag(Keep.standard)
                    ForEach(Self.days(with: Self.own(p.keep)), id: \.self) { Text(Self.name($0)).tag(Keep.days($0)) }
                    Text("Never delete it").tag(Keep.forever)
                } label: {
                    Text("Delete it when unused for")
                    if let e = p.expires { Text("Without another use, it goes on \(e.formatted(date: .abbreviated, time: .omitted)).") }
                }
            }
        }
        if let c = programs.change {
            change(p, c)
        } else if p.hasDraft {
            Section("Your edit") {
                HStack {
                    Text("Save the copy in your editor, and the difference shows up here.").foregroundStyle(.secondary)
                    Spacer()
                    Button("Drop the copy") { programs.act { try $0.discard(p.id) } }
                }
            }
        }
        if p.state != .added { Section(programs.change == nil ? "Code" : "Code that Axon saved") { Self.code(DiffLine.visible(programs.text)) } }
    }
    @ViewBuilder private func change(_ p: ProgramInfo, _ c: Programs.Change) -> some View {
        Section {
            VStack(spacing: 0) {
                ForEach(Array(DiffLine.between(c.old, c.new).enumerated()), id: \.offset) { _, l in
                    HStack(alignment: .top, spacing: 8) {
                        Text(l.kind == .new ? "+" : l.kind == .old ? "−" : " ").font(.system(.callout, design: .monospaced)).accessibilityLabel(
                            l.kind == .new ? "Added" : l.kind == .old ? "Removed" : "")
                        if l.kind == .gap {
                            Text(l.text).font(.system(.callout, design: .monospaced)).frame(maxWidth: .infinity, alignment: .leading)
                        } else {
                            Self.code(DiffLine.visible(l.text))
                        }
                    }
                    .foregroundStyle(l.kind == .gap ? .secondary : .primary).padding(.horizontal, 4).padding(.vertical, 1)
                    .background((l.kind == .new ? Color.green : l.kind == .old ? .red : .clear).opacity(0.18))
                }
            }
            HStack {
                Spacer()
                if p.state != .added { Button(p.state == .ready ? "Drop my edit" : "Put the saved one back") { programs.act { try $0.discard(p.id) } } }
                if !c.new.isEmpty { Button("Use this version") { programs.approve() }.disabled(!programs.settled) }
            }
        } header: {
            switch p.state {
            case .ready: Text("Your edit")
            case .changed: Text(c.new.isEmpty ? "Its file is gone or cannot be read" : "Changed outside Axon").foregroundStyle(.red)
            case .added: Text("Axon did not save this file").foregroundStyle(.red)
            }
        } footer: {
            note(
                p.state == .ready
                    ? "Until you agree, Axon goes on using the saved one. The first line says for which task and app Axon offers the program."
                    : "It does not run until you decide. The first line says for which task and app Axon offers the program.")
        }
    }
    private static func code(_ s: String) -> some View {
        Text(JSHighlight.highlight(s)).font(.system(.callout, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
    }
    private func startOver() {
        if agrees("Make a new key?", "Recorded requests that were encrypted with the old key stay unreadable for good. You have to look at each saved program again before it runs.", "Make a new key")
        {
            programs.act { try $0.startOver() }
        }
    }
    private static func title(_ p: ProgramInfo) -> String { p.goal.isEmpty ? p.id : DiffLine.visible(p.goal) }
    private static func uses(_ p: ProgramInfo) -> String { p.times == 1 ? "used once" : p.times == 0 ? "not used yet" : "used \(p.times) times" }
    private static func name(_ d: Double) -> String { d == 1 ? "1 day" : "\(d.formatted()) days" }
    private static func own(_ k: Keep) -> Double? { if case .days(let d) = k { d } else { nil } }
    private static func days(with d: Double?) -> [Double] { Set([1, 7, 30, 90] + (d.map { [$0] } ?? [])).sorted() }
}

/// Lightweight JavaScript syntax highlighter for program code and diffs.
enum JSHighlight {
    private static let pattern = try! NSRegularExpression(
        pattern:
            #"(\/\/[^\n]*|\/\*[\s\S]*?\*\/)|("(?:\\.|[^"\\\n])*"|'(?:\\.|[^'\\\n])*'|`(?:\\.|[^`\\])*`)|\b(const|let|var|function|return|if|else|for|while|do|break|continue|switch|case|default|try|catch|finally|throw|new|typeof|in|of|true|false|null|undefined|async|await|class|this)\b|\b(screen|changes|objects|compare|watch|ui|click|drag|scroll|fill|waitFor|press|type|sleep|log|find|show|ask|answer|goal|last)\b|\b(\d+(?:\.\d+)?)\b"#
    )

    static func highlight(_ source: String) -> AttributedString {
        var out = AttributedString(source)
        let nsRange = NSRange(source.startIndex..., in: source)
        for m in pattern.matches(in: source, range: nsRange) {
            let color: Color
            if m.range(at: 1).location != NSNotFound {
                color = .secondary
            } else if m.range(at: 2).location != NSNotFound {
                color = .red
            } else if m.range(at: 3).location != NSNotFound {
                color = .purple
            } else if m.range(at: 4).location != NSNotFound {
                color = .blue
            } else if m.range(at: 5).location != NSNotFound {
                color = .teal
            } else {
                continue
            }
            if let r = Range(m.range, in: source), let ar = Range(r, in: out) {
                out[ar].foregroundColor = color
            }
        }
        return out
    }
}
