import AppKit
import AxonDaemonCore
import AxonEngine
import AxonUI
import Carbon.HIToolbox
import SwiftUI

if let i = CommandLine.arguments.firstIndex(of: "--render"), i + 1 < CommandLine.arguments.count {
    MainActor.assumeIsolated { Preview.write(to: URL(fileURLWithPath: CommandLine.arguments[i + 1]), papers: Array(CommandLine.arguments.dropFirst(i + 2))) }
    exit(0)
}

// A whole request as numbered frames: --film folder [typed | field] [dark] [wallpaper file]
if let i = CommandLine.arguments.firstIndex(of: "--film"), i + 1 < CommandLine.arguments.count {
    let more = Array(CommandLine.arguments.dropFirst(i + 2))
    MainActor.assumeIsolated {
        let dir = URL(fileURLWithPath: CommandLine.arguments[i + 1]), paper = more.first { $0.contains("/") }, dark = more.contains("dark")
        if more.contains("field") { Preview.typingFilm(to: dir, paper: paper, dark: dark) } else { Preview.film(to: dir, paper: paper, dark: dark, typed: more.contains("typed")) }
    }
    exit(0)
}
// build-app.sh draws the app icon this way.
if let i = CommandLine.arguments.firstIndex(of: "--icon"), i + 1 < CommandLine.arguments.count {
    exit(Preview.icon(to: URL(fileURLWithPath: CommandLine.arguments[i + 1])) ? 0 : 1)
}

@MainActor
final class Delegate: NSObject, NSApplicationDelegate {
    static let model = Model(voice: !CommandLine.arguments.contains("--no-voice"))
    static var panels: Panels?
    func applicationDidFinishLaunching(_: Notification) {
        Self.panels = Panels(model: Self.model)
        Task {
            await Self.model.begin()
        }
        if CommandLine.arguments.contains("--demo") {
            Task {
                try? await Task.sleep(for: .seconds(2)); Self.model.playDemo()
            }
        }
        let engine = Self.model.engine
        if !HotKeys.add(key: kVK_Escape, modifiers: cmdKey | shiftKey, { Task { await engine.panic() } }) { NSLog("Cmd+Shift+Escape is taken by another app.") }
        // Asks once, and only when the permission is missing. A coding agent in the sandbox does not need it.
        if Self.model.voice { Accessibility.askForPermission() }
        HotKeys.add(key: kVK_ANSI_D, modifiers: cmdKey | optionKey) { Task { @MainActor in engine.toggleDictation() } }
    }
}

struct AxonApp: App {
    @NSApplicationDelegateAdaptor(Delegate.self) var delegate
    @ObservedObject var model = Delegate.model
    var body: some SwiftUI.Scene {
        MenuBarExtra {
            MenuView(model: model, peek: { Delegate.panels?.openPeek(oneWindow: $0) }, reasoning: { Delegate.panels?.openTrail() })
        } label: {
            MenuLabel(store: model.models, icon: Preview.menuBar(model.mood))
        }
        .menuBarExtraStyle(.window)
    }
}
AxonApp.main()
