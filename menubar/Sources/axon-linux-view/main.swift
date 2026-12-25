// axon-linux-view PROGRAM ARG...   shows the Linux windows behind any connection. Used by the tests.
import AppKit
import AxonEngine
import AxonUI

let args = Array(CommandLine.arguments.dropFirst())
guard let program = args.first else { fputs("usage: axon-linux-view PROGRAM ARG...\n", stderr); exit(2) }
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let windows = MainActor.assumeIsolated { LinuxWindows() }
Task { @MainActor in
    do { _ = try await XpraClient(program: program, args: Array(args.dropFirst()), screen: LinuxWindows.pixels, windows: windows) { windows.attach($0) } } catch {
        fputs("\(error.localizedDescription)\n", stderr)
        exit(1)
    }
}
app.run()
