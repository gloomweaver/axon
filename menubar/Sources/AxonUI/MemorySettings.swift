import AppKit
import AxonEngine
import SwiftUI

/// What Axon remembers, for the settings window. The list is read again while the page is open.
@MainActor
public final class Memories: ObservableObject {
    let store: MemoryStore
    @Published private(set) var list: [Memory] = []
    /// How many cannot be read, because their key is gone.
    @Published private(set) var unreadable = 0
    @Published private(set) var keyProblem: Keys.Problem?
    @Published private(set) var problem: String?
    @Published var search = ""
    /// The one that is being written, and where it belongs.
    @Published var draft: Memory?
    @Published var place = ""
    public init(_ store: MemoryStore = .shared) { self.store = store }
    /// Made up ones for a picture of the page, which must not show the person's own.
    var sample: [Memory]? { didSet { list = sample ?? [] } }

    var shown: [Memory] {
        let s = search.trimmingCharacters(in: .whitespaces)
        return s.isEmpty ? list : list.filter { $0.text.localizedStandardContains(s) || $0.place?.name.localizedStandardContains(s) == true }
    }
    func refresh() async {
        if sample != nil { return }
        let store = store
        let (now, key) = await Task.detached { (Result { try store.list() }, store.keyProblem) }.value
        if keyProblem != key { keyProblem = key }
        switch now {
        case .success(let r):
            if list != r.all { list = r.all }
            if unreadable != r.unreadable { unreadable = r.unreadable }
        case .failure(let e):
            if !list.isEmpty { list = [] }
            if !(e is Keys.Problem) { problem = e.localizedDescription }
        }
    }
    func edit(_ m: Memory?) { draft = m ?? Memory(own: true, text: ""); place = m?.place?.name ?? ""; problem = nil }
    func save() {
        guard var m = draft else { return }
        if m.place?.name ?? "" != place { m.place = Memory.Place(place) }
        m.own = true // what the person changed is theirs
        attempt {
            if store.keyProblem == .some(.none) { try store.unlock() }
            try store.save(m); draft = nil
        }
    }
    func delete(_ id: String) {
        attempt {
            try store.delete(id); list.removeAll { $0.id == id }; draft = nil
        }
    }
    func deleteAll() {
        attempt {
            try store.deleteAll(); list = []; unreadable = 0; draft = nil
        }
    }
    func unlock() { attempt(store.unlock) }
    func startOver() { attempt(store.startOver) }
    private func attempt(_ work: () throws -> Void) {
        do { try work(); problem = nil } catch { problem = error.localizedDescription }
        Task { await refresh() }
    }
}

struct MemorySettings: View {
    @ObservedObject var model: Model
    @ObservedObject var memories: Memories
    private var fixed: String? { Preference.memories.fixedBy }

    var body: some View {
        Group { if memories.draft != nil { editor } else { all } }
            .task {
                while !Task.isCancelled {
                    await memories.refresh()
                    try? await Task.sleep(for: .seconds(1))
                }
            }
    }

    @ViewBuilder private var all: some View {
        Section {
            Toggle(isOn: Binding(get: { memories.store.isOn }, set: { model.choose(.memories, $0 ? nil : "0") })) {
                Text("Use memories")
                Text(fixed.map { "\($0) decides this." } ?? "While this is off, Axon remembers nothing new and uses nothing from this list.")
            }.disabled(fixed != nil)
            if let k = memories.keyProblem, k != .none {
                LabeledContent {
                    if k == .lost { Button("Make a new key…") { startOver() } } else { Button("Unlock…") { memories.unlock() } }
                } label: {
                    Text(k.localizedDescription).foregroundStyle(.red)
                    Text("Until this is solved, Axon works without memories.")
                }
            }
        } footer: {
            note("Axon learns from the requests it does, not from what you do yourself. It looks for the few memories that fit a request and leaves the rest out. They stay on this Mac, encrypted with a key in your Keychain.")
        }
        Section {
            if let p = memories.problem { Text(p).foregroundStyle(.red) }
            if memories.unreadable > 0 { Text("\(memories.unreadable) cannot be read, because their key is gone.").foregroundStyle(.secondary) }
            if !memories.list.isEmpty { TextField("Search", text: $memories.search, prompt: Text("Search")).labelsHidden() }
            if memories.shown.isEmpty { Text(memories.list.isEmpty ? "There are no memories yet." : "Nothing fits.").foregroundStyle(.secondary) }
            ForEach(memories.shown) { m in
                Button {
                    memories.edit(m)
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(m.text).lineLimit(2)
                            Text(detail(m)).font(.callout).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
        } header: {
            HStack {
                Text("Memories"); Spacer()
                Button("Add…") { memories.edit(nil) }.disabled(!memories.store.isOn)
                Button("Delete all") {
                    if agrees("Delete all memories?", "This also deletes your own. It cannot be undone.", "Delete all") { memories.deleteAll() }
                }.disabled(memories.list.isEmpty && memories.unreadable == 0 && memories.keyProblem != .refused)
            }
        }
    }
    private func detail(_ m: Memory) -> String {
        var d = [m.own ? "Yours" : "Learned"]
        if let p = m.place?.name, !p.isEmpty { d.append(p) }
        if m.uses > 0 { d.append(m.uses == 1 ? "used once" : "used \(m.uses) times") }
        return d.joined(separator: ", ")
    }
    private func startOver() {
        if agrees("Make a new key?", "Everything that Axon encrypted with the old key stays unreadable for good, also recorded requests.", "Make a new key") { memories.startOver() }
    }

    @ViewBuilder private var editor: some View {
        let isNew = !memories.list.contains { $0.id == memories.draft?.id }
        Section {
            TextField("Memory", text: Binding(get: { memories.draft?.text ?? "" }, set: { memories.draft?.text = $0 }), prompt: Text("When I say calendar, I mean the work calendar"), axis: .vertical)
                .lineLimit(2...6)
            TextField("Only in this app or site", text: $memories.place, prompt: Text("Everywhere"))
            if let p = memories.problem { Text(p).foregroundStyle(.red) }
        } header: {
            HStack {
                Text(isNew ? "New memory" : memories.draft?.own == true ? "Your memory" : "What Axon learned"); Spacer()
                if !isNew { Button("Delete") { if let id = memories.draft?.id { memories.delete(id) } } }
                Button("Cancel") {
                    memories.edit(nil); memories.draft = nil
                }
                Button("Save") { memories.save() }.keyboardShortcut(.defaultAction).disabled(memories.draft?.text.isEmpty != false || !memories.store.isOn)
            }
        } footer: {
            note(
                "\(memories.draft?.text.count ?? 0) of \(Memory.longest) characters. Do not write passwords here. A memory never lets Axon skip a question to you.\(memories.draft?.own == false ? " When you change what Axon learned, it becomes yours." : "")"
            )
        }
    }
}
