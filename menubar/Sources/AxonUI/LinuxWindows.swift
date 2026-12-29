import AppKit
import AxonEngine

/// Shows every window of the Linux sandbox as a window of this Mac.
/// The Linux screen covers all of the Mac's screens at twice the points, with the origin at the top left.
@MainActor
public final class LinuxWindows: XpraWindows {
    static let scale: CGFloat = 2
    private var client: XpraClient?
    private var open: [Int: LinuxWindow] = [:]
    private var clipboard = -1, cascade: CGFloat = 0
    private var watch: Any?

    public init() {
        watch = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.offerClipboard() }
        }
    }
    static var desktop: CGRect { NSScreen.screens.reduce(CGRect.null) { $0.union($1.frame) } }
    public static var pixels: CGSize { CGSize(width: desktop.width * scale, height: desktop.height * scale) }
    static func toMac(_ f: CGRect) -> CGRect {
        CGRect(x: desktop.minX + f.minX / scale, y: desktop.maxY - f.maxY / scale, width: f.width / scale, height: f.height / scale)
    }
    static func toLinux(_ f: CGRect) -> CGRect {
        CGRect(x: (f.minX - desktop.minX) * scale, y: (desktop.maxY - f.maxY) * scale, width: f.width * scale, height: f.height * scale).integral
    }

    public func attach(_ c: XpraClient) { client = c }
    public var count: Int { open.count }

    public func open(_ id: Int, _ frame: CGRect, _ info: [String: Any], popup: Bool) -> CGRect? {
        let w = LinuxWindow(id: id, owner: self, popup: popup, framed: !popup && info["decorations"] as? Int != 0)
        open[id]?.close()
        open[id] = w
        update(id, info)
        var content = Self.toMac(frame)
        if !popup, let s = NSScreen.main?.visibleFrame {
            // Linux keeps no size to return to for an app that starts maximized.
            if info["maximized"] as? Bool == true { content.size = CGSize(width: s.width * 0.7, height: s.height * 0.7) }
            content.size = CGSize(width: min(content.width, s.width), height: min(content.height, s.height - 28))
            content.origin = CGPoint(x: s.midX - content.width / 2 + cascade, y: max(s.minY, s.midY - content.height / 2 - cascade))
            cascade = cascade >= 120 ? 0 : cascade + 24
        }
        w.setFrame(w.frameRect(forContentRect: content), display: false)
        // Open as a normal window without yanking it on top of other active Mac apps.
        if popup { w.orderFrontRegardless() } else { w.orderFront(nil) }
        w.settled = true
        w.follow(info)
        return popup ? nil : w.linuxFrame
    }
    public func update(_ id: Int, _ info: [String: Any]) {
        guard let w = open[id] else { return }
        if let t = info["title"] as? String { w.title = t }
        if let c = info["size-constraints"] as? [String: Any] {
            func size(_ k: String) -> NSSize? {
                (c[k] as? [Any]).flatMap { a in a.count == 2 ? NSSize(width: CGFloat(a[0] as? Int ?? 0) / Self.scale, height: CGFloat(a[1] as? Int ?? 0) / Self.scale) : nil }
            }
            if let m = size("minimum-size") { w.contentMinSize = m }
            if let m = size("maximum-size"), m.width > 0, m.height > 0 { w.contentMaxSize = m }
        }
        if let p = info["transient-for"] as? Int, let parent = open[p], parent !== w, w.parent == nil {
            parent.addChildWindow(w, ordered: .above)
            w.collectionBehavior = .fullScreenAuxiliary // a dialog stays with its window
        }
        if w.settled { w.follow(info) }
    }
    public func draw(_ id: Int, _ picture: CGImage, _ at: CGRect) { open[id]?.surface.draw(picture, at) }
    public func move(_ id: Int, _ frame: CGRect) {
        guard let w = open[id], !w.isLate({ $0 == frame }) else { return }
        w.quietly { w.setFrame(w.frameRect(forContentRect: Self.toMac(frame)), display: true) }
    }
    /// The Linux app chose another size, so the top left corner stays.
    public func resize(_ id: Int, _ size: CGSize) {
        guard let w = open[id], !w.isLate({ $0.size == size }) else { return }
        w.quietly {
            var c = w.contentRect(forFrameRect: w.frame)
            let top = c.maxY
            c.size = CGSize(width: size.width / Self.scale, height: size.height / Self.scale); c.origin.y = top - c.height
            w.setFrame(w.frameRect(forContentRect: c), display: true)
        }
    }
    public func raise(_ id: Int) { open[id]?.orderFront(nil) }
    public func drag(_ id: Int, _ direction: Int) { open[id]?.surface.drag(direction) }
    public func close(_ id: Int) {
        guard let w = open.removeValue(forKey: id) else { return }
        w.parent?.removeChildWindow(w)
        w.close()
    }
    /// Text copied in Linux reaches the Mac only while the person is in a Linux window, so the agent cannot replace their clipboard.
    public func copied(_ text: String) {
        guard NSApp.isActive, NSApp.keyWindow is LinuxWindow else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        clipboard = NSPasteboard.general.changeCount
    }
    public func ended(_ why: String) {
        for w in open.values { w.close() }
        open = [:]; client = nil; clipboard = -1
    }

    /// The Mac's clipboard goes into the sandbox only when the person turns to a Linux window. Passwords stay out.
    fileprivate func offerClipboard() {
        let p = NSPasteboard.general
        guard NSApp.keyWindow is LinuxWindow, p.changeCount != clipboard else { return }
        clipboard = p.changeCount
        let secret = ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType"].map { NSPasteboard.PasteboardType($0) }
        guard p.availableType(from: secret) == nil, let t = p.string(forType: .string) else { return }
        client?.copy(t)
    }
    fileprivate func send(_ f: (XpraClient) -> Void) { client.map(f) }
}

final class LinuxWindow: NSWindow, NSWindowDelegate {
    let id: Int
    let surface: LinuxSurface
    fileprivate weak var owner: LinuxWindows?
    private let popup: Bool
    private var ownTitleBar = false
    /// Off while Linux itself changes the frame, so the change is not sent back.
    var settled = false
    /// What the Mac shows, and what Linux believes. They must match, or a Linux window that thinks it is maximized cannot be resized.
    private var maximized = false, fullscreen = false
    private var linux = ["maximized": false, "fullscreen": false]
    /// Linux repeats every change it is told. A late repeat must not undo a newer change.
    private var echoes: [(key: String, on: Bool, at: TimeInterval)] = []
    /// The frames Linux was told lately. It repeats those too, and an old one must not pull back a window that is being dragged.
    private var sent: [(frame: CGRect, at: TimeInterval)] = []
    /// The frame to return to, and the one that fills the screen.
    private var filling: (from: NSRect, to: NSRect)?
    private var wantsFull = false, changing = false

    init(id: Int, owner: LinuxWindows, popup: Bool, framed: Bool) {
        self.id = id; self.owner = owner; self.popup = popup
        surface = LinuxSurface(frame: .zero)
        // GTK apps draw their own title bar, over the Mac's invisible one. The Mac's edges still resize the window.
        let style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable]
        super.init(contentRect: .zero, styleMask: popup ? .borderless : framed ? style : style.union(.fullSizeContentView), backing: .buffered, defer: false)
        ownTitleBar = !popup && !framed
        if ownTitleBar { showTitleBar(false) }
        collectionBehavior = popup ? .fullScreenAuxiliary : .fullScreenPrimary // said out loud, because Axon has no Dock icon
        isReleasedWhenClosed = false
        isOpaque = framed; backgroundColor = framed ? .windowBackgroundColor : .clear
        hasShadow = true
        level = popup ? .popUpMenu : .normal
        contentView = surface
        acceptsMouseMovedEvents = true
        ignoresMouseEvents = false // said out loud, or clicks fall through the empty tips of the rounded corners, where people resize
        delegate = self
    }
    override var canBecomeKey: Bool { !popup }
    override var canBecomeMain: Bool { !popup }
    var linuxFrame: CGRect { LinuxWindows.toLinux(contentRect(forFrameRect: frame)) }
    func quietly(_ change: () -> Void) { settled = false; change(); settled = true }
    private func report(minimized: Bool = false) {
        guard settled, !popup else { return }
        // The person moved or resized a window that filled the screen.
        if let z = filling, frame != z.to, !isFull, !changing { filling = nil; maximized = false; fullscreen = false }
        let f = linuxFrame, news = ["maximized": maximized, "fullscreen": fullscreen].filter { linux[$0.key] != $0.value }
        for (k, on) in news { linux[k] = on; echoes.append((k, on, ProcessInfo.processInfo.systemUptime)) }
        let state = minimized ? news.merging(["iconified": false]) { $1 } : news
        let now = ProcessInfo.processInfo.systemUptime
        sent.removeAll { now - $0.at > 2 }
        sent.append((f, now))
        owner?.send { $0.configure(id, f, state) }
    }
    /// Whether this only repeats a frame that a newer one has replaced.
    func isLate(_ same: (CGRect) -> Bool) -> Bool {
        guard let last = sent.last, !same(last.frame) else { return false }
        return sent.contains { same($0.frame) && ProcessInfo.processInfo.systemUptime - $0.at < 2 }
    }
    func windowDidMove(_: Notification) { report() }
    func windowDidResize(_: Notification) { report() }

    // Full screen, zoom and minimize
    private var isFull: Bool { styleMask.contains(.fullScreen) }
    private func showTitleBar(_ on: Bool) {
        titlebarAppearsTransparent = !on
        titleVisibility = on ? .visible : .hidden
        for b in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] { standardWindowButton(b)?.isHidden = !on }
    }
    /// Linux wants the window maximized, full screen or minimized, or no longer so.
    func follow(_ info: [String: Any]) {
        guard !popup else { return }
        if info["iconic"] as? Bool == true { miniaturize(nil); report(minimized: true) } // still open in Linux, or the agent could not see it
        func asked(_ key: String) -> Bool? {
            guard let on = info[key] as? Bool else { return nil }
            echoes.removeAll { ProcessInfo.processInfo.systemUptime - $0.at > 10 }
            if let i = echoes.firstIndex(where: { $0.key == key && $0.on == on }) { echoes.remove(at: i); return nil }
            linux[key] = on
            return on
        }
        if let on = asked("fullscreen"), on != fullscreen {
            fullscreen = on
            // What the agent does must not take over the person's screen, so its window only grows.
            if on ? isKeyWindow : wantsFull { full(on || maximized && filling == nil) } else if on || !maximized { zoom(on) }
        }
        if let on = asked("maximized"), on != maximized {
            maximized = on
            if !on { if wantsFull { full(false) } else { zoom(false) } } else if surface.clickedOnce { full(true) } else { zoom(true) }
        }
    }
    private func full(_ on: Bool) {
        wantsFull = on
        if on != isFull, !changing { toggleFullScreen(nil) } else { report() }
    }
    /// Not animated: Linux may send its own size meanwhile, and the window would end up in the wrong place.
    private func zoom(_ on: Bool) {
        let old = linuxFrame.origin
        if on, let s = (screen ?? .main)?.visibleFrame {
            let small = CGSize(width: min(s.width, contentMaxSize.width), height: min(s.height, contentMaxSize.height))
            let to = NSRect(x: s.midX - small.width / 2, y: s.maxY - small.height, width: small.width, height: small.height)
            filling = (filling?.from ?? frame, to)
            quietly { setFrame(to, display: true) }
        } else if let z = filling {
            filling = nil
            quietly { setFrame(z.from, display: true) }
        }
        // Until Linux hears of the new place, it sends the new size with the old one.
        sent.append((CGRect(origin: old, size: linuxFrame.size), ProcessInfo.processInfo.systemUptime))
        report()
    }
    func windowWillEnterFullScreen(_: Notification) {
        changing = true; wantsFull = true
        if ownTitleBar { showTitleBar(true) } // it appears with the menu bar, at the top edge
    }
    func windowWillExitFullScreen(_: Notification) { changing = true; wantsFull = false }
    /// The Mac may have started this, so tell Linux too.
    func windowDidEnterFullScreen(_: Notification) { if !fullscreen { maximized = true }; settle() }
    func windowDidExitFullScreen(_: Notification) {
        if ownTitleBar { showTitleBar(false) }
        fullscreen = false; maximized = filling != nil
        if let f = filling?.to { quietly { setFrame(f, display: true) } }
        settle()
    }
    func windowDidFailToEnterFullScreen(_: NSWindow) { wantsFull = false; windowDidExitFullScreen(Notification(name: NSWindow.didExitFullScreenNotification)) }
    private func settle() {
        changing = false
        report()
        if wantsFull != isFull { full(wantsFull) } // asked for while the change was under way
    }
    func windowDidBecomeKey(_: Notification) { owner?.send { $0.focus(id) }; owner?.offerClipboard() }
    /// Linux decides: the app may ask to save first.
    func windowShouldClose(_: NSWindow) -> Bool { owner?.send { $0.requestClose(id) }; return false }
}

/// Draws one Linux window and passes the mouse and the keyboard to it.
final class LinuxSurface: NSView {
    private var canvas: CGContext?
    private var shadowFor: CGSize?
    private var dirty = false, held: Set<UInt16> = []
    /// The last press of the mouse button. Linux may ask for a move or resize only after the button is up again.
    private var pressed: (event: NSEvent, mouse: NSPoint, frame: NSRect, up: (mouse: NSPoint, at: TimeInterval)?)?
    private var resizing: (direction: Int, mouse: NSPoint, frame: NSRect)?
    private var linux: LinuxWindow? { window as? LinuxWindow }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.contentsGravity = .topLeft
        layer?.contentsScale = LinuxWindows.scale
        layer?.cornerCurve = .continuous
    }
    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false } // Linux says what moves the window
    /// Tells a click on the maximize button, which means full screen, from a double-click on the title bar.
    var clickedOnce: Bool { pressed.map { $0.event.clickCount == 1 && ProcessInfo.processInfo.systemUptime - $0.event.timestamp < 2 } ?? false }

    func draw(_ picture: CGImage, _ at: CGRect) {
        let need = CGSize(width: bounds.width * LinuxWindows.scale, height: bounds.height * LinuxWindows.scale)
        let w = max(Int(need.width), Int(at.maxX)), h = max(Int(need.height), Int(at.maxY))
        guard w <= 16384, h <= 16384 else { return }
        if canvas.map({ $0.width != w || $0.height != h }) ?? true {
            let old = canvas
            canvas = CGContext(
                data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
            canvas?.setBlendMode(.copy)
            if let old, let i = old.makeImage() { canvas?.draw(i, in: CGRect(x: 0, y: h - old.height, width: old.width, height: old.height)) }
        }
        canvas?.draw(picture, in: CGRect(x: at.minX, y: CGFloat(h) - at.maxY, width: at.width, height: at.height))
        guard !dirty else { return }
        dirty = true
        DispatchQueue.main.async { [self] in
            dirty = false
            CATransaction.begin(); CATransaction.setDisableActions(true)
            layer?.contents = canvas?.makeImage()
            CATransaction.commit()
            guard window?.isOpaque == false, shadowFor != canvas.map({ CGSize(width: $0.width, height: $0.height) }) else { return }
            // The shadow follows the rounded corners once the picture is on the screen.
            shadowFor = canvas.map { CGSize(width: $0.width, height: $0.height) }
            for wait in [0.05, 0.5] { DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in self?.window?.invalidateShadow() } }
        }
    }

    // Mouse
    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    private func at(_ e: NSEvent) -> (screen: CGPoint, local: CGPoint) {
        let p = convert(e.locationInWindow, from: nil), local = CGPoint(x: p.x * LinuxWindows.scale, y: p.y * LinuxWindows.scale), o = linux?.linuxFrame.origin ?? .zero
        return (CGPoint(x: o.x + local.x, y: o.y + local.y), local)
    }
    private func move(_ e: NSEvent) { guard let w = linux else { return }; let p = at(e); w.owner?.send { $0.pointer(w.id, at: p.screen, in: p.local) } }
    private func button(_ e: NSEvent, _ n: Int, _ down: Bool) {
        guard let w = linux else { return }
        let p = at(e), m = Self.modifiers(e.modifierFlags)
        w.owner?.send { $0.button(w.id, n, down: down, at: p.screen, in: p.local, modifiers: m) }
    }
    override func mouseMoved(with e: NSEvent) { move(e) }
    override func mouseEntered(with e: NSEvent) { move(e) }
    override func mouseDown(with e: NSEvent) {
        NSApp.activate()
        if window?.canBecomeKey == true { window?.makeKeyAndOrderFront(nil); window?.makeFirstResponder(self) }
        pressed = window.map { (e, $0.convertPoint(toScreen: e.locationInWindow), $0.frame, nil) }
        button(e, 1, true)
    }
    override func mouseDragged(with e: NSEvent) { if resizing != nil { resize() } else { move(e) } }
    override func mouseUp(with e: NSEvent) {
        if resizing != nil { pressed = nil } else { pressed?.up = (window?.convertPoint(toScreen: e.locationInWindow) ?? .zero, e.timestamp) }
        resizing = nil
        button(e, 1, false)
    }
    override func rightMouseDown(with e: NSEvent) { button(e, 3, true) }
    override func rightMouseDragged(with e: NSEvent) { move(e) }
    override func rightMouseUp(with e: NSEvent) { button(e, 3, false) }
    override func otherMouseDown(with e: NSEvent) { button(e, 2, true) }
    override func otherMouseUp(with e: NSEvent) { button(e, 2, false) }
    override func scrollWheel(with e: NSEvent) {
        guard let w = linux else { return }
        let p = at(e), m = Self.modifiers(e.modifierFlags), unit: CGFloat = e.hasPreciseScrollingDeltas ? 30 : 1
        for (d, buttons) in [(e.scrollingDeltaY / unit, (4, 5)), (e.scrollingDeltaX / unit, (6, 7))] where d != 0 {
            w.owner?.send { $0.wheel(w.id, d > 0 ? buttons.0 : buttons.1, abs(d), at: p.screen, in: p.local, modifiers: m) }
        }
    }
    /// The app asks to be moved or resized when its own title bar or edge is dragged.
    func drag(_ direction: Int) {
        guard let p = pressed, let w = window else { return }
        if let up = p.up {
            pressed = nil
            // A click on the title bar drags nothing, and a double-click may have changed the frame since.
            guard ProcessInfo.processInfo.systemUptime - up.at < 2, hypot(up.mouse.x - p.mouse.x, up.mouse.y - p.mouse.y) > 2, w.frame.size == p.frame.size else { return }
            if direction == 8 {
                w.setFrameOrigin(NSPoint(x: p.frame.minX + up.mouse.x - p.mouse.x, y: p.frame.minY + up.mouse.y - p.mouse.y))
            } else if (0...7).contains(direction) {
                resize(direction, p.frame, from: p.mouse, to: up.mouse)
            }
        } else if direction == 8 {
            pressed = nil
            w.performDrag(with: p.event)
            button(p.event, 1, false) // the Mac keeps the mouse-up of a window drag
        } else if (0...7).contains(direction) {
            resizing = (direction, p.mouse, p.frame)
            resize()
        }
    }
    private func resize() {
        if let r = resizing { resize(r.direction, r.frame, from: r.mouse, to: NSEvent.mouseLocation) }
    }
    private func resize(_ direction: Int, _ frame: NSRect, from a: NSPoint, to b: NSPoint) {
        guard let w = window else { return }
        let dx = b.x - a.x, dy = b.y - a.y, small = w.contentMinSize
        var f = frame
        if [0, 6, 7].contains(direction) { let d = min(dx, f.width - max(small.width, 80)); f.origin.x += d; f.size.width -= d }
        if [2, 3, 4].contains(direction) { f.size.width = max(f.width + dx, small.width, 80) }
        if [0, 1, 2].contains(direction) { f.size.height = max(f.height + dy, small.height, 60) }
        if [4, 5, 6].contains(direction) { let d = min(dy, f.height - max(small.height, 60)); f.origin.y += d; f.size.height -= d }
        w.setFrame(f, display: true)
    }

    // Keyboard. Command works as Control, so Command-C copies in Linux too.
    static func modifiers(_ f: NSEvent.ModifierFlags) -> [String] {
        (f.contains(.shift) ? ["shift"] : []) + (f.contains(.control) || f.contains(.command) ? ["control"] : []) + (f.contains(.capsLock) ? ["lock"] : [])
    }
    static let special: [UInt16: String] = [
        36: "Return", 48: "Tab", 51: "BackSpace", 53: "Escape", 76: "KP_Enter", 117: "Delete", 123: "Left", 124: "Right", 125: "Down", 126: "Up", 115: "Home", 119: "End", 116: "Prior", 121: "Next",
        122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8", 101: "F9", 109: "F10", 103: "F11", 111: "F12",
    ]
    static let punctuation: [Character: String] = [
        " ": "space", "!": "exclam", "\"": "quotedbl", "#": "numbersign", "$": "dollar", "%": "percent", "&": "ampersand", "'": "apostrophe", "(": "parenleft", ")": "parenright", "*": "asterisk",
        "+": "plus",
        ",": "comma", "-": "minus", ".": "period", "/": "slash", ":": "colon", ";": "semicolon", "<": "less", "=": "equal", ">": "greater", "?": "question", "@": "at", "[": "bracketleft",
        "\\": "backslash",
        "]": "bracketright", "^": "asciicircum", "_": "underscore", "`": "grave", "{": "braceleft", "|": "bar", "}": "braceright", "~": "asciitilde",
    ]
    /// The X11 name of a key: the key itself, or the character it types.
    static func name(_ code: UInt16, _ chars: String?) -> String? {
        if let s = special[code] { return s }
        guard let c = chars?.first, let u = c.unicodeScalars.first, u.value >= 32, !(0xF700...0xF8FF).contains(u.value) else { return nil }
        if let p = punctuation[c] { return p }
        return u.isASCII ? String(c) : "U" + String(format: "%04X", u.value)
    }
    private func key(_ e: NSEvent, _ down: Bool) {
        guard let w = linux else { return }
        // A shortcut goes by the key's Latin letter, so Command-C works in any layout.
        let shortcut = !e.modifierFlags.isDisjoint(with: [.command, .control])
        let chars = shortcut ? e.characters(byApplyingModifiers: .command) : e.characters
        guard let n = Self.name(e.keyCode, chars) else { return }
        if down { held.insert(e.keyCode) } else { held.remove(e.keyCode) }
        let m = Self.modifiers(e.modifierFlags)
        w.owner?.send { $0.key(w.id, n, code: Int(e.keyCode) + 1, down: down, modifiers: m, text: chars ?? "") }
    }
    override func keyDown(with e: NSEvent) { key(e, true) }
    override func keyUp(with e: NSEvent) { if held.contains(e.keyCode) { key(e, false) } }
    override func performKeyEquivalent(with e: NSEvent) -> Bool {
        guard window?.firstResponder === self, window?.isKeyWindow == true, e.type == .keyDown, e.modifierFlags.contains(.command) else { return false }
        if e.modifierFlags.contains(.control), e.characters(byApplyingModifiers: .command) == "f" { window?.toggleFullScreen(nil); return true }
        // Command-Q quits the Linux app, and the Mac keeps Command-Tab and the like for itself.
        key(e, true); key(e, false)
        return true
    }
}
