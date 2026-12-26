import AxonEngine
import SwiftUI

/// The line about models in the menu, which opens their settings. There is none once everything is here.
struct ModelsLine: View {
    @ObservedObject var store: ModelStore
    let open: () -> Void
    var body: some View { if let t = Self.text(store) { Button(t, action: open) } }

    static func text(_ store: ModelStore) -> String? {
        if store.busy { return store.current == nil ? "Trying the new models…" : "Downloading models, \(percent(store))%…" }
        if let p = store.problem { return p }
        return store.total > 0 ? "\(store.done > 0 ? "Continue the download" : "Download the models") (\(ModelStore.amount(store.total - store.done)))…" : nil
    }
    static func percent(_ store: ModelStore) -> Int64 { store.done * 100 / max(1, store.total) }
}

extension ModelSpec.Use {
    var title: String {
        switch self {
        case .hearing: "Hearing you"
        case .thinking: "Working out what to do"
        case .seeing: "Looking at pictures"
        }
    }
}

/// Axon's symbol in the menu bar, with the progress of a download next to it.
public struct MenuLabel: View {
    @ObservedObject var store: ModelStore
    let symbol: String
    public init(store: ModelStore, symbol: String) { self.store = store; self.symbol = symbol }
    public var body: some View {
        Image(systemName: symbol)
        if store.busy, store.current != nil { Text("\(ModelsLine.percent(store))%") }
    }
}

/// Asks before the first download, with the sizes.
struct ModelsCard: View {
    @ObservedObject var store: ModelStore
    let answer: (Bool) -> Void

    /// One line for each use. A model with two uses counts for the first.
    private var lines: [(title: String, size: Int64)] {
        ModelSpec.Use.allCases.compactMap { use in
            let mine = store.unready.filter { s in ModelSpec.Use.allCases.first(where: s.uses.contains) == use }
            return mine.isEmpty ? nil : (use.title + (mine.allSatisfy(\.optional) ? " (optional)" : ""), mine.reduce(0) { $0 + $1.size })
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(store.updating ? "Axon has newer models" : "Axon needs its models").font(.headline)
            Text(store.updating ? "Axon works meanwhile, and then deletes the ones they replace." : "They run on this Mac and are downloaded once.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if !lines.isEmpty {
                Grid(alignment: .leading, verticalSpacing: 4) {
                    ForEach(lines, id: \.title) { l in
                        GridRow {
                            Text(l.title); Text(ModelStore.amount(l.size)).monospacedDigit().gridColumnAlignment(.trailing)
                        }
                    }
                }.font(.callout)
                Text("\(store.states.values.contains(.unknown) ? "Up to " : "")\(ModelStore.amount(store.ahead)) to download, \(ModelStore.amount(store.freeSpace)) free").font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let p = store.problem { Text(p).font(.callout).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Spacer(); Button("Not now") { answer(false) }; Button("Download") { answer(true) }
            }
        }
        .padding(14).frame(width: 340).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
    }
}
