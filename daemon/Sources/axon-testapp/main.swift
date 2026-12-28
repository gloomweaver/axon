import AppKit
import Carbon.HIToolbox

/// Appends one line per real event, so tests can check effects without trusting the accessibility tree.
let logPath = "/tmp/axon-testapp.log"
func record(_ s: String) {
    guard let h = FileHandle(forWritingAtPath: logPath) else { return }
    h.seekToEndOfFile(); h.write(Data((s + "\n").utf8)); h.closeFile()
    onRecord(s)
}
nonisolated(unsafe) var onRecord: (String) -> Void = { _ in }

/// Draws buttons that accessibility cannot see.
final class Canvas: NSView {
    private let red = NSRect(x: 330, y: 270, width: 60, height: 40), green = NSRect(x: 60, y: 270, width: 60, height: 40)
    override func mouseDown(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        record(red.contains(p) ? "red box" : green.contains(p) ? "green box" : "canvas")
    }
    override func draw(_ r: NSRect) {
        NSColor.systemBlue.setFill(); bounds.fill()
        ("CANVAS 42" as NSString).draw(at: NSPoint(x: 40, y: 60), withAttributes: [.font: NSFont.boldSystemFont(ofSize: 48), .foregroundColor: NSColor.white])
        NSColor.systemRed.setFill(); red.fill()
        NSColor.systemGreen.setFill(); green.fill()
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
        window = NSWindow(contentRect: NSRect(x: 200, y: 300, width: 460, height: 480), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = canvasOnly ? "Axon Canvas" : "Axon Test"
        if canvasOnly { window.contentView = Canvas(frame: window.contentLayoutRect) } else { window.contentView = form() }
        if CommandLine.arguments.contains("--flash") { window.contentView = Flash(frame: window.contentLayoutRect) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        record("ready")
        surprise()
    }
    /// "--popup count" brings up an alert that nobody asked for, right after the first event that starts with "count".
    func surprise() {
        let all = CommandLine.arguments
        guard let i = all.firstIndex(of: "--popup"), let event = all.dropFirst(i + 1).first else { return }
        onRecord = { s in
            guard s.hasPrefix(event) else { return }
            onRecord = { _ in }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                let a = NSAlert(); a.messageText = "A new version is ready."; a.addButton(withTitle: "Install"); a.addButton(withTitle: "Later")
                record("popup \(a.runModal() == .alertFirstButtonReturn ? "install" : "later")")
            }
        }
    }
    func form() -> NSView {
        func button(_ t: String, _ s: Selector) -> NSButton { NSButton(title: t, target: self, action: s) }
        let off = button("Unavailable", #selector(never)); off.isEnabled = false
        name.placeholderString = "Name"; name.setAccessibilityLabel("Name"); name.delegate = self
        secret.setAccessibilityLabel("Secret"); secret.delegate = self
        let mouse = MouseOnly(labelWithString: "Mouse target")
        mouse.setAccessibilityRole(.button); mouse.setAccessibilityLabel("Mouse target")
        let box = NSButton(checkboxWithTitle: "Agree", target: self, action: #selector(agree(_:)))
        let size = NSPopUpButton(frame: .zero, pullsDown: false)
        size.addItems(withTitles: ["Small", "Medium", "Large"]); size.setAccessibilityLabel("Size"); size.target = self; size.action = #selector(choose(_:))
        // Two buttons that only their surroundings tell apart.
        let row = NSStackView(
            views: ["Alpha", "Beta"].map { n in
                let b = button("Send", #selector(sendRow(_:))), g = NSStackView(views: [NSTextField(labelWithString: n), b])
                b.toolTip = n
                g.setAccessibilityElement(true); g.setAccessibilityRole(.group); g.setAccessibilityLabel(n)
                return g
            })
        let day = DateFormatter()
        day.locale = Locale(identifier: "en_US"); day.dateFormat = "d MMM"
        let today = button("Report – \(day.string(from: Date()))", #selector(report))
        let menu = NSMenu()
        menu.addItem(withTitle: "Mark", action: #selector(mark), keyEquivalent: "").target = self
        today.menu = menu
        // Acts at once and shows it late, like an app on a slow connection.
        let slow = CommandLine.arguments.contains("--slow") ? [button("Send", #selector(send))] : []
        let v = NSStackView(views: slow + [button("Increment", #selector(inc)), count, name, secret, box, off, mouse, button("Ask", #selector(modal)), size, row, today])
        v.orientation = .vertical; v.alignment = .leading; v.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        name.widthAnchor.constraint(equalToConstant: 300).isActive = true
        secret.widthAnchor.constraint(equalToConstant: 300).isActive = true
        return v
    }
    @objc func inc() { n += 1; count.stringValue = "Count: \(n)"; record("count \(n)") }
    @objc func choose(_ b: NSPopUpButton) { record("size \(b.titleOfSelectedItem ?? "")") }
    @objc func sendRow(_ b: NSButton) { record("send \(b.toolTip ?? "")") }
    @objc func report() { record("report") }
    @objc func mark() { record("mark") }
    @objc func send() {
        record("sent")
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { self.count.stringValue = "Message sent" }
    }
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
/// Opens a floating panel on Option+Space, as launchers do.
@MainActor enum Launcher {
    static let panel = NSPanel(contentRect: NSRect(x: 420, y: 420, width: 600, height: 60), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    static func run() -> Never {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        panel.level = .floating; panel.backgroundColor = .systemOrange; panel.hidesOnDeactivate = false
        var kind = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)), key: EventHotKeyRef?
        InstallEventHandler(
            GetApplicationEventTarget(),
            { _, _, _ in
                MainActor.assumeIsolated { Launcher.panel.isVisible ? Launcher.panel.orderOut(nil) : Launcher.panel.orderFrontRegardless() }
                return noErr
            }, 1, &kind, nil, nil)
        RegisterEventHotKey(UInt32(kVK_Space), UInt32(optionKey), EventHotKeyID(signature: 1, id: 1), GetApplicationEventTarget(), 0, &key)
        app.run()
        exit(0)
    }
}
if CommandLine.arguments.contains("--launcher") { MainActor.assumeIsolated { Launcher.run() } }
let app = NSApplication.shared
let delegate = Delegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
