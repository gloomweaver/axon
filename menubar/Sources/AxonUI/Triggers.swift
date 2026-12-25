import AppKit
import AxonEngine
import SwiftUI

/// What Axon does when it hears a sound.
struct TriggersMenu: View {
    @ObservedObject var model: Model
    var body: some View {
        Menu("Sound triggers") {
            ForEach(model.engine.triggers.all, id: \.sound) { t in
                Menu("\(t.name.prefix(1).uppercased() + t.name.dropFirst()): \(t.task.prefix(50))\(t.on ? "" : " (off)")") {
                    Button(t.on ? "Turn off" : "Turn on") { save { try model.engine.setTrigger(SoundTrigger(sound: t.sound, task: t.task, on: !t.on)) } }
                    Button("Change…") { change(t) }
                    Button("Remove") { save { try model.engine.setTriggers(model.engine.triggers.all.filter { $0.sound != t.sound }) } }
                }
            }
            if !model.engine.triggers.all.isEmpty { Divider() }
            Button("Add…") { change(nil) }
        }
    }
    private func save(_ body: () throws -> Void) { do { try body() } catch { model.engine.fail(error) } }

    /// Asks for the sound and the request. A new trigger can use any sound the classifier knows.
    private func change(_ old: SoundTrigger?) {
        let a = NSAlert()
        a.messageText = old.map { "When Axon hears \($0.name)" } ?? "Add a sound trigger"
        a.informativeText = "Axon runs this each time it hears the sound, without its name. It still asks before anything that needs a yes."
        let task = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        task.stringValue = old?.task ?? ""
        task.placeholderString = "Open Safari"
        let sound = NSPopUpButton(frame: NSRect(x: 0, y: 32, width: 300, height: 26))
        let names = SoundWatch.known.subtracting(["speech", "silence"]).sorted()
        sound.addItems(withTitles: names.map { SoundTrigger(sound: $0, task: "").name })
        sound.selectItem(withTitle: old?.name ?? "finger snapping")
        sound.isEnabled = old == nil
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 60))
        box.addSubview(sound); box.addSubview(task)
        a.accessoryView = box
        a.addButton(withTitle: "Save"); a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = task
        NSApp.activate()
        guard a.runModal() == .alertFirstButtonReturn, sound.indexOfSelectedItem >= 0 else { return }
        let text = task.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty { save { try model.engine.setTrigger(SoundTrigger(sound: names[sound.indexOfSelectedItem], task: text)) } }
    }
}
