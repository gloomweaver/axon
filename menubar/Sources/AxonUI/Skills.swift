import AxonDaemonCore
import AxonEngine
import SwiftUI

struct SkillsMenu: View {
    @ObservedObject var model: Model
    var body: some View {
        if model.state.recording != nil {
            Button("Finish recording") { run("done") }
        } else {
            if let d = model.state.draft { Button("Check the new skill…") { model.onReview(d) } }
            Menu("Skills") {
                ForEach(model.engine.skills.all(), id: \.name) { s in
                    Menu(s.name) {
                        Button("Run") { run(s.name) }.disabled(model.engine.busy)
                        Button("Edit…") { model.onEditSkill(s) }
                        Button("Move to Trash") { model.engine.deleteSkill(s.name) }
                    }
                }
                Divider()
                Button("Teach a new skill") { run("learn a skill") }.disabled(model.engine.busy)
            }
        }
    }
    private func run(_ text: String) { Task { _ = try? await model.engine.run(text) } } // run() records its own errors
}

/// Says that Axon is watching, for as long as it is.
struct RecordingLine: View {
    @ObservedObject var model: Model
    var body: some View {
        if let r = model.state.recording {
            HStack(spacing: 7) {
                Circle().fill(.red).frame(width: 9, height: 9)
                Text("Recording “\(r.name.prefix(40))”, \(r.steps) \(r.steps == 1 ? "step" : "steps")").bold()
                Text("Say “Axon, done” to end").foregroundStyle(.secondary)
            }
            .font(.callout).padding(.horizontal, 12).padding(.vertical, 7)
            .background(.regularMaterial, in: Capsule()).overlay(Capsule().strokeBorder(.red.opacity(0.6)))
        }
    }
}

struct SkillReview: View {
    @ObservedObject var edit: Editing<Skill>
    let saved: Bool
    /// Gets the changed skill, or nil to throw a new one away. Returns what went wrong.
    let finish: (Skill?) -> String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Name"); TextField("", text: $edit.value.name).textFieldStyle(.roundedBorder)
            }
            Text("Say “Axon, \(edit.value.name)” to run it.").font(.callout).foregroundStyle(.secondary)
            List {
                ForEach(edit.value.steps.indices, id: \.self) { i in
                    HStack(alignment: .firstTextBaseline) {
                        Text("\(i + 1).").foregroundStyle(.secondary).monospacedDigit()
                        VStack(alignment: .leading, spacing: 4) {
                            Text(edit.value.steps[i].summary).fixedSize(horizontal: false, vertical: true)
                            if edit.value.steps[i].kind == .type || edit.value.steps[i].kind == .keys {
                                HStack {
                                    TextField("", text: Binding(get: { edit.value.steps[i].text ?? "" }, set: { edit.value.steps[i].text = $0 })).textFieldStyle(.roundedBorder)
                                    Button("Ask each time") { edit.value.steps[i].text = Self.blank(edit.value.steps[i], taken: edit.value.blanks) }
                                }
                            }
                        }
                        Spacer()
                        Button {
                            edit.value.steps.remove(at: i)
                        } label: {
                            Image(systemName: "trash")
                        }.buttonStyle(.borderless).help("Leave this step out")
                    }
                }
            }
            Text("{date:d MMM} is the day it runs. {any name} is asked for each time. In a skill's file, * in a title stands for any text.").font(.caption).foregroundStyle(.secondary)
            if !edit.problem.isEmpty { Text(edit.problem).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button(saved ? "Cancel" : "Discard") { edit.problem = finish(nil) ?? "" }
                Button("Save") { edit.problem = finish(edit.value) ?? "" }.keyboardShortcut(.defaultAction).disabled(edit.value.steps.isEmpty)
            }
        }
        .padding(16).frame(minWidth: 480, minHeight: 360)
    }
    /// A blank named after the field.
    static func blank(_ s: SkillStep, taken: [String]) -> String {
        let label = (s.label ?? "").filter { !"{}:*".contains($0) }.trimmingCharacters(in: .whitespaces), base = label.isEmpty ? "text" : label
        var name = base, n = 2
        while taken.contains(name) { name = "\(base) \(n)"; n += 1 }
        return "{\(name)}"
    }
}
