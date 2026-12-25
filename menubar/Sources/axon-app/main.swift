import AppKit
import AxonEngine
import AxonUI
import Carbon.HIToolbox
import SwiftUI

if let i = CommandLine.arguments.firstIndex(of: "--render"), i + 1 < CommandLine.arguments.count {
    MainActor.assumeIsolated { Preview.write(to: URL(fileURLWithPath: CommandLine.arguments[i + 1]), papers: Array(CommandLine.arguments.dropFirst(i + 2))) }
    exit(0)
}

@MainActor
final class Delegate: NSObject, NSApplicationDelegate {
    static let model = Model()
    static var panels: Panels?
    func applicationDidFinishLaunching(_: Notification) {
        Self.panels = Panels(model: Self.model)
        Task { await Self.model.begin() }
        let engine = Self.model.engine
        if !HotKeys.add(key: kVK_Escape, modifiers: cmdKey | shiftKey, { Task { await engine.panic() } }) { NSLog("Cmd+Shift+Escape is taken by another app.") }
        // Asks once, and only when the permission is missing.
        AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
        HotKeys.add(key: kVK_ANSI_D, modifiers: cmdKey | optionKey) { Task { @MainActor in engine.toggleDictation() } }
    }
}

struct AxonApp: App {
    @NSApplicationDelegateAdaptor(Delegate.self) var delegate
    @ObservedObject var model = Delegate.model
    static let symbols: [Mood: String] = [
        .idle: "circle", .listening: "waveform", .dictating: "text.cursor", .thinking: "ellipsis.circle", .acting: "bolt.fill", .confirming: "questionmark.circle.fill", .stopped: "stop.circle",
        .error: "exclamationmark.triangle",
    ]
    var body: some Scene {
        MenuBarExtra("Axon", systemImage: Self.symbols[model.mood] ?? "circle") {
            MenuView(model: model, peek: { Delegate.panels?.openPeek() }, reasoning: { Delegate.panels?.openTrail() })
        }
    }
}
AxonApp.main()
