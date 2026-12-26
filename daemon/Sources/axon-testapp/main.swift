import AppKit

/// Appends one line per real event, so tests can check effects without trusting the accessibility tree.
let logPath = "/tmp/axon-testapp.log"
func record(_ s: String) {
    guard let h = FileHandle(forWritingAtPath: logPath) else { return }
    h.seekToEndOfFile(); h.write(Data((s + "\n").utf8)); h.closeFile()
}

/// Draws a button that accessibility cannot see.
final class Canvas: NSView {
    override func draw(_ r: NSRect) {
        NSColor.systemBlue.setFill(); bounds.fill()
        ("CANVAS 42" as NSString).draw(at: NSPoint(x: 40, y: 60), withAttributes: [.font: NSFont.boldSystemFont(ofSize: 48), .foregroundColor: NSColor.white])
    }
    override func isAccessibilityElement() -> Bool { false }
    private func note(_ what: String, _ e: NSEvent) { let p = e.locationInWindow; record("\(what) \(Int(p.x.rounded())) \(Int((window!.frame.height - p.y).rounded()))") }
    override func mouseDown(with e: NSEvent) { note("down", e) }
    override func mouseUp(with e: NSEvent) { note("up", e) }
}
/// Turns green after a random time, and records how many ms later it was clicked.
final class Flash: NSView {
    var green: Date?
    override func draw(_ r: NSRect) {
        (green == nil ? NSColor.systemRed : .systemGreen).setFill(); bounds.fill()
    }
    override func viewDidMoveToWindow() { again() }
    func again() { DispatchQueue.main.asyncAfter(deadline: .now() + .random(in: 0.4...0.9)) { [self] in green = Date(); needsDisplay = true } }
    override func mouseDown(with e: NSEvent) {
        guard let g = green else { return record("too soon") }
        record("flash \(Int(-g.timeIntervalSinceNow * 1000))"); green = nil; needsDisplay = true; again()
    }
}
/// Handles real mouse events only, and offers no press action.
final class MouseOnly: NSTextField {
    override func mouseDown(with e: NSEvent) { record("mouseonly") }
}

final class Delegate: NSObject, NSApplicationDelegate, NSTextFieldDelegate {
    var window: NSWindow!
    let name = NSTextField(), secret = NSSecureTextField(), count = NSTextField(labelWithString: "Count: 0")
    var n = 0
    func applicationDidFinishLaunching(_: Notification) {
        FileManager.default.createFile(atPath: logPath, contents: nil)
        let menu = NSMenu(), appItem = NSMenuItem(), sub = NSMenu(title: "Axon Test")
        sub.addItem(withTitle: "Ping", action: #selector(ping), keyEquivalent: "p")
        sub.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = sub; menu.addItem(appItem)
        let editItem = NSMenuItem(), edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit; menu.addItem(editItem)
        NSApp.mainMenu = menu

        let canvasOnly = CommandLine.arguments.contains("--canvas")
        window = NSWindow(contentRect: NSRect(x: 200, y: 300, width: 460, height: 360), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = canvasOnly ? "Axon Canvas" : "Axon Test"
        if canvasOnly { window.contentView = Canvas(frame: window.contentLayoutRect) } else { window.contentView = form() }
        if CommandLine.arguments.contains("--flash") { window.contentView = Flash(frame: window.contentLayoutRect) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        record("ready")
    }
    func form() -> NSView {
        func button(_ t: String, _ s: Selector) -> NSButton { NSButton(title: t, target: self, action: s) }
        let off = button("Unavailable", #selector(never)); off.isEnabled = false
        name.placeholderString = "Name"; name.setAccessibilityLabel("Name"); name.delegate = self
        secret.setAccessibilityLabel("Secret"); secret.delegate = self
        let mouse = MouseOnly(labelWithString: "Mouse target")
        mouse.setAccessibilityRole(.button); mouse.setAccessibilityLabel("Mouse target")
        let box = NSButton(checkboxWithTitle: "Agree", target: self, action: #selector(agree(_:)))
        let v = NSStackView(views: [button("Increment", #selector(inc)), count, name, secret, box, off, mouse, button("Ask", #selector(modal))])
        v.orientation = .vertical; v.alignment = .leading; v.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        name.widthAnchor.constraint(equalToConstant: 300).isActive = true
        secret.widthAnchor.constraint(equalToConstant: 300).isActive = true
        return v
    }
    @objc func inc() { n += 1; count.stringValue = "Count: \(n)"; record("count \(n)") }
    @objc func ping() { record("ping") }
    @objc func never() { record("disabled was clicked") }
    @objc func agree(_ b: NSButton) { record("agree \(b.state == .on)") }
    @objc func modal() {
        let a = NSAlert(); a.messageText = "Proceed?"; a.addButton(withTitle: "Yes"); a.addButton(withTitle: "No")
        record("answer \(a.runModal() == .alertFirstButtonReturn ? "yes" : "no")")
    }
    func controlTextDidChange(_ n: Notification) {
        guard let f = n.object as? NSTextField else { return }
        record((f === secret ? "secret " : "name ") + f.stringValue)
    }
    func applicationShouldTerminateAfterLastWindowClosed(_: NSApplication) -> Bool { true }
}
if CommandLine.arguments.contains("--stub-model") { StubModel.run() }
let app = NSApplication.shared
let delegate = Delegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
