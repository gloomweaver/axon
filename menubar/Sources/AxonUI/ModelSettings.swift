import AxonEngine
import SwiftUI

@MainActor
private final class OpenRouterKeyBox: ObservableObject {
    @Published var key = ""
    @Published var hasKey = OpenRouter.hasAPIKey
    @Published var editing = false
    @Published var status = ""
    @Published var models: [String] = OpenRouter.presets

    func refresh() async {
        hasKey = OpenRouter.hasAPIKey
        if hasKey { models = await OpenRouter.fetchZDRModels() }
    }
    func save() {
        do {
            try OpenRouter.saveAPIKey(key)
            key = ""
            editing = false
            hasKey = OpenRouter.hasAPIKey
            status = hasKey ? "Saved in Keychain." : "Removed."
            if hasKey { Task { models = await OpenRouter.fetchZDRModels() } }
        } catch { status = error.localizedDescription }
    }
    func remove() {
        do {
            try OpenRouter.saveAPIKey("")
            key = ""
            editing = false
            hasKey = false
            status = "Removed from Keychain."
        } catch { status = error.localizedDescription }
    }
}

/// Which models Axon uses, and what is on this Mac.
struct ModelSettings: View {
    @ObservedObject var model: Model
    @ObservedObject var store: ModelStore
    @StateObject private var openRouter = OpenRouterKeyBox()

    var body: some View {
        Section {
            choice("Working out what to do", .model, .thinking, now: Config.model, allowCloud: true)
            thinkToggle("Think before each step", .think, on: Config.think, modelName: Config.model)
            choice("Looking at pictures", .visionModel, .seeing, now: Config.visionModel, allowCloud: false)
            thinkToggle("Think when looking at pictures", .visionThink, on: Config.visionThink, modelName: Config.visionModel)
            choice("Writing programs", .codeModel, .seeing, now: Config.codeModel, allowCloud: true)
            thinkToggle("Think before writing programs", .codeThink, on: Config.codeThink, modelName: Config.codeModel)
        } header: {
            Text("Models to use")
        } footer: {
            note("Local models run in Ollama on this Mac. Pictures always stay local, even when OpenRouter is selected for thinking or coding.")
        }
        .disabled(model.engine.busy || store.busy)
        .task {
            await openRouter.refresh()
            await store.check()
        }

        Section {
            if openRouter.hasKey, !openRouter.editing {
                LabeledContent {
                    HStack(spacing: 8) {
                        Label("Saved in Keychain", systemImage: "checkmark.circle.fill")
                            .font(.callout)
                            .foregroundStyle(.green)
                        Button("Change…") {
                            openRouter.key = ""
                            openRouter.status = ""
                            openRouter.editing = true
                        }
                        Button("Remove", role: .destructive) { openRouter.remove() }
                    }
                } label: {
                    Text("API key")
                }
            } else {
                LabeledContent {
                    HStack(spacing: 8) {
                        SecureField("", text: $openRouter.key, prompt: Text("sk-or-v1-…"))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .frame(minWidth: 200, maxWidth: 260)
                            .onSubmit {
                                if !openRouter.key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { openRouter.save() }
                            }
                        Button("Save") { openRouter.save() }
                            .disabled(openRouter.key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        if openRouter.editing {
                            Button("Cancel") {
                                openRouter.key = ""
                                openRouter.editing = false
                            }
                        }
                    }
                } label: {
                    Text("API key")
                }
            }
            if openRouter.hasKey {
                Toggle(isOn: Binding(get: { Config.openRouterVision }, set: { model.choose(.openRouterVision, $0 ? "1" : "0") })) {
                    Text("Send screenshots to OpenRouter")
                    Text("Off keeps screenshots 100% local (Ollama describes them for OpenRouter). Password managers and secure fields are always blocked.")
                }
                .disabled(Preference.openRouterVision.fixedBy != nil)
            }
            if !openRouter.status.isEmpty {
                Text(openRouter.status).font(.caption).foregroundStyle(.secondary)
            }
        } header: {
            Text("OpenRouter (Zero Data Retention)")
        } footer: {
            note("Enforces Zero Data Retention (data_collection: deny). Screenshots, personal memories, emails, phone numbers, usernames, paths, tokens, and password/secure fields are never sent — sensitive contexts fall back to local Ollama automatically.")
        }
        .disabled(model.engine.busy)

        Section("Axon’s own models") {
            ForEach(ModelSpec.Use.allCases.filter { !models(for: $0).isEmpty }, id: \.self) { use in
                let mine = models(for: use)
                LabeledContent {
                    Text(state(mine))
                } label: {
                    Text(use.title)
                    Text("\(ModelStore.amount(mine.reduce(0) { $0 + $1.size })): \(mine.map(\.name).joined(separator: ", "))")
                }
            }
            if let p = store.problem { Text(p).foregroundStyle(.secondary) }
            download
        }
    }

    @ViewBuilder private var download: some View {
        if store.busy, store.current != nil {
            HStack {
                ProgressView(value: Double(store.done), total: Double(max(1, store.total))) { Text("\(ModelStore.amount(store.done)) of \(ModelStore.amount(store.total))").monospacedDigit() }
                Button("Pause") { model.pauseDownload() }
            }
        } else if store.busy {
            Text("Trying the new models").foregroundStyle(.secondary)
        } else if store.total > 0 {
            LabeledContent {
                Button(store.done > 0 ? "Continue" : "Download") { model.download() }
            } label: {
                Text("\(ModelStore.amount(store.total - store.done)) to download")
                Text("\(ModelStore.amount(store.freeSpace)) free on this Mac")
            }
        }
    }
    /// A model with two uses counts for the first.
    private func models(for use: ModelSpec.Use) -> [ModelSpec] { store.specs.filter { s in ModelSpec.Use.allCases.first(where: s.uses.contains) == use } }
    private func state(_ all: [ModelSpec]) -> String {
        let states = all.map { store.states[$0.name] ?? .unknown }
        if all.contains(where: { $0.name == store.current }) { return "Downloading" }
        if states.contains(.missing) { return all.allSatisfy(\.optional) ? "Missing, optional" : "Missing" }
        return states.contains(.unknown) ? "Unknown" : "Ready"
    }
    private func thinkToggle(_ title: String, _ p: Preference, on: Bool, modelName: String) -> some View {
        Toggle(isOn: Binding(get: { on }, set: { model.choose(p, $0 ? "1" : "0") })) {
            Text(title)
            if let v = p.fixedBy {
                Text("\(v) decides this.")
            } else {
                Text(store.thinks(modelName) ? "Slower, but some models make fewer mistakes with it." : "\(modelName) cannot do this.")
            }
        }.disabled(p.fixedBy != nil || !store.thinks(modelName))
    }
    /// The first entry follows Axon's own list, so a new version of Axon can bring a newer model.
    private func choice(_ title: String, _ p: Preference, _ use: ModelSpec.Use, now: String, allowCloud: Bool) -> some View {
        let own = p == .model ? Config.defaultModel : (!allowCloud && OpenRouter.isOpenRouter(Config.model) ? Config.defaultModel : Config.model)
        let cloud = allowCloud && openRouter.hasKey ? openRouter.models : []
        let others = Set(store.choices(for: use) + cloud + [now]).subtracting([own]).sorted()
        return Picker(selection: Binding(get: { now == own ? "" : now }, set: { model.choose(p, $0.isEmpty ? nil : $0) })) {
            Text("\(own) (recommended)").tag("")
            ForEach(others, id: \.self) { Text($0).tag($0) }
        } label: {
            Text(title)
            if let v = p.fixedBy { Text("\(v) decides this.") }
        }.disabled(p.fixedBy != nil)
    }
}

/// Programs and sandbox images, with a button for what is missing.
struct ComponentSettings: View {
    @ObservedObject var store: ComponentStore
    var body: some View {
        Section {
            ForEach(store.list) { c in
                LabeledContent {
                    if store.here[c.id] == true {
                        Label("Installed", systemImage: "checkmark.circle.fill").foregroundStyle(.secondary)
                    } else if store.installing == c.id {
                        ProgressView().controlSize(.small)
                    } else if store.here[c.id] == false {
                        if let page = c.page { Link("How to install", destination: page) } else { Button("Install…") { ask(c) }.disabled(store.installing != nil) }
                    }
                } label: {
                    Text(c.id)
                    Text(store.notes[c.id] ?? c.purpose)
                }
            }
        } footer: {
            note("Axon needs Ollama and whisper.cpp. The rest is for the sandboxes and the hidden display.")
        }
        .task { await store.check() }
    }
    private func ask(_ c: Component) {
        let a = NSAlert()
        a.messageText = "Install \(c.id)?"
        a.informativeText = c.plan
        a.addButton(withTitle: "Install"); a.addButton(withTitle: "Cancel")
        if a.runModal() == .alertFirstButtonReturn { Task { await store.install(c) } }
    }
}

/// Small print under a group of settings.
func note(_ text: String) -> some View { Text(text).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading) }
