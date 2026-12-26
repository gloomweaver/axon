import AppKit
import SwiftUI

/// The text in the field, and the size of the glass that fits it. First it gets wider, then higher, and then the text scrolls.
@MainActor
final class Typed {
    static let font = NSFont.systemFont(ofSize: 16), line = 42.0, widest = Pod.widest, rows = 5.0
    /// The room for the icon, and behind the text for the next letters, so that the glass is there before they are.
    static let left = 47.0, right = 27.0
    let storage = NSTextStorage(), manager = NSLayoutManager(), container = NSTextContainer(size: CGSize(width: widest - left - right, height: 1e7))
    let row: Double
    /// Above and below the text.
    var pad: Double { (Self.line - row) / 2 }

    init(_ text: String = "") {
        container.lineFragmentPadding = 0
        manager.addTextContainer(container); storage.addLayoutManager(manager)
        row = manager.defaultLineHeight(for: Self.font)
        storage.setAttributedString(NSAttributedString(string: text, attributes: [.font: Self.font]))
    }
    /// The whole height of the text, and how much of it shows.
    var height: Double { manager.ensureLayout(for: container); return max(row, manager.usedRect(for: container).height.rounded(.up)) }
    var visible: Double { min(height, row * Self.rows) }
    /// An empty field is as wide as its hint.
    func size(hint: String) -> CGSize {
        let height = height, text = storage.string
        var wide = (hint as NSString).size(withAttributes: [.font: Self.font]).width
        if !text.isEmpty {
            // Once a line wraps, the field keeps its full width. Otherwise it would twitch with every word that moves down.
            var rows = 0
            if height <= row * Self.rows { manager.enumerateLineFragments(forGlyphRange: manager.glyphRange(for: container)) { _, _, _, _, _ in rows += 1 } }
            let wraps = rows == 0 || rows > text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).count
            wide = max(wide, wraps ? container.size.width : manager.usedRect(for: container).width)
        }
        return CGSize(width: min(Self.widest, (Self.left + wide + Self.right).rounded(.up)), height: visible + 2 * pad)
    }
    static func rect(_ s: CGSize) -> CGRect { CGRect(x: -s.width / 2, y: Scene.top, width: s.width, height: s.height) }
}

/// The text itself, with a hint while it is empty.
final class FieldText: NSTextView {
    var hint = NSAttributedString() { didSet { needsDisplay = true } }
    var changed: () -> Void = {}
    override func draw(_ r: NSRect) {
        super.draw(r)
        if string.isEmpty { hint.draw(at: .zero) }
    }
    override func didChangeText() { super.didChangeText(); changed() }
    /// Letters that are still being put together, as in Japanese, need their room too.
    override func setMarkedText(_ s: Any, selectedRange a: NSRange, replacementRange b: NSRange) { super.setMarkedText(s, selectedRange: a, replacementRange: b); changed() }
}
private final class Flipped: NSView { override var isFlipped: Bool { true } }

/// The text field. It takes the keyboard but leaves the app in front active, so "this" still means what is selected there.
@MainActor
final class Field: NSPanel, NSTextViewDelegate {
    /// The window has room for the largest field, and reaches up to the edge, because the capsule grows down from there.
    /// It lets clicks through wherever there is no glass.
    static let room = CGRect(x: -Typed.widest / 2 - 6, y: 0, width: Typed.widest + 12, height: Scene.top + Typed.line + 20 * Typed.rows)
    /// Returns false when nothing could be done with the text, which then stays.
    var submit: (String) -> Bool = { _ in false }, closed: () -> Void = {}, resized: () -> Void = {}
    /// Where the glass will be once it has followed the text.
    private(set) var rect = CGRect.zero
    let input: FieldText
    private let typed = Typed(), scroll = NSScrollView(), clip = Flipped(), glass: NSView
    private var glassRect = CGRect.null, mouse: [Any] = []

    init(stage: Stage) {
        input = FieldText(frame: CGRect(x: 0, y: 0, width: typed.container.size.width, height: typed.row), textContainer: typed.container)
        glass = Panels.hosting(StagePane(stage: stage, place: 0, origin: Self.room.origin) { FieldIcon() })
        super.init(contentRect: CGRect(origin: .zero, size: Self.room.size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        Panels.float(self)
        input.isRichText = false; input.importsGraphics = false; input.allowsUndo = true; input.drawsBackground = false; input.focusRingType = .none
        input.font = Typed.font; input.textContainerInset = .zero; input.isVerticallyResizable = false; input.isHorizontallyResizable = false
        input.isAutomaticQuoteSubstitutionEnabled = false; input.isAutomaticDashSubstitutionEnabled = false; input.isContinuousSpellCheckingEnabled = false
        input.delegate = self
        input.setAccessibilityLabel("Ask Axon")
        input.changed = { [weak self] in self?.fit() }
        scroll.documentView = input; scroll.drawsBackground = false; scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true; scroll.scrollerStyle = .overlay; scroll.autohidesScrollers = true; scroll.verticalScrollElasticity = .none
        // The input lies on top of the glass and is always there. Inside the animated pane it would not exist yet when the
        // window opens, and could not take the keyboard. The text is laid out for its final place at once, and the glass
        // that flows after it uncovers it.
        let all = Flipped(frame: CGRect(origin: .zero, size: Self.room.size))
        glass.frame = all.bounds
        clip.wantsLayer = true; clip.layer!.masksToBounds = true; clip.layer!.cornerCurve = .circular; clip.alphaValue = 0
        clip.addSubview(scroll)
        all.addSubview(glass); all.addSubview(clip)
        contentView = all
        acceptsMouseMovedEvents = true
        fit()
    }
    override var canBecomeKey: Bool { true }

    /// Empties the field before its glass appears.
    func prepare(busy: Bool) {
        input.string = ""; input.undoManager?.removeAllActions()
        hint(busy ? "Type “stop” to end the task" : "Ask Axon…")
        fit()
    }
    func open() {
        makeKeyAndOrderFront(nil)
        makeFirstResponder(input)
        // The mouse only counts on the glass. Around it, the app below gets the clicks.
        let kinds: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged]
        mouse = [
            NSEvent.addGlobalMonitorForEvents(matching: kinds) { [weak self] _ in MainActor.assumeIsolated { self?.point() } },
            NSEvent.addLocalMonitorForEvents(matching: kinds) { [weak self] e in MainActor.assumeIsolated { self?.point() }; return e },
        ].compactMap { $0 }
        point()
    }
    private func point() {
        let m = convertPoint(fromScreen: NSEvent.mouseLocation), out = !covers(CGPoint(x: m.x, y: Self.room.height - m.y))
        if ignoresMouseEvents != out { ignoresMouseEvents = out }
    }
    func covers(_ p: CGPoint) -> Bool { glassRect.contains(p) }

    /// Lays the text out and tells how large the glass has to become.
    private func fit() {
        let r = Typed.rect(typed.size(hint: input.hint.string)), wide = typed.container.size.width, all = typed.height, fits = all <= typed.visible
        if input.frame.height != all { input.setFrameSize(CGSize(width: wide, height: all)) }
        let place = CGRect(x: Typed.left, y: typed.pad, width: wide, height: typed.visible)
        if scroll.frame != place { scroll.frame = place }
        // The text view may have scrolled already, before there was room for the new line.
        if fits, scroll.contentView.bounds.minY != 0 { scroll.contentView.scroll(to: .zero) }
        guard r != rect else { return }
        rect = r
        if isVisible { resized() }
    }
    /// Moves the text along with the glass, in the same frame. It appears together with it. What is typed before that is
    /// not lost.
    func follow(_ p: Form.Pane?) {
        clip.alphaValue = p?.shows ?? 0
        guard let r = p?.rect else { glassRect = .null; return }
        glassRect = r.offsetBy(dx: -Self.room.minX, dy: -Self.room.minY)
        clip.frame = glassRect; clip.layer!.cornerRadius = Scene.radius(r)
        if isVisible { point() }
    }
    private func hint(_ s: String) {
        let ink = Ink(dark: effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua)
        input.textColor = ink.nsColor(1); input.insertionPointColor = ink.nsColor(1)
        input.typingAttributes = [.font: Typed.font, .foregroundColor: ink.nsColor(1)]
        input.hint = NSAttributedString(string: s, attributes: [.font: Typed.font, .foregroundColor: ink.nsColor(0.75)])
        input.setAccessibilityPlaceholderValue(s)
    }
    override func close() {
        guard isVisible else { return }
        clip.alphaValue = 0
        mouse.forEach(NSEvent.removeMonitor); mouse = []
        orderOut(nil) // the app in front gets its keyboard focus back
        closed()
    }
    /// When it lost the keyboard without a click, and until when it takes it back.
    private var lost = -1e9, holds = -1e9
    /// A click elsewhere closes an empty field. A half-written request stays.
    override func resignKey() {
        super.resignKey()
        guard isVisible else { return }
        if CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .leftMouseDown) < 0.5 {
            if input.string.isEmpty { close() }
            return
        }
        lost = CACurrentMediaTime()
        if lost < holds { return DispatchQueue.main.async { [weak self] in self?.take() } }
        // It may be a switch to another desktop, which is only announced a moment later.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            if let self, isVisible, !isKeyWindow, input.string.isEmpty { close() }
        }
    }
    private func take() { if isVisible, !isKeyWindow { makeKeyAndOrderFront(nil) } }
    /// Comes along to the desktop that is now in view. macOS gives the keyboard to an app there, so the field takes it back,
    /// unless the person had left the field before.
    func spaceChanged() {
        guard isVisible else { return }
        orderFrontRegardless()
        let now = CACurrentMediaTime()
        guard isKeyWindow || now - lost < 1.5 else { return }
        holds = now + 0.7
        take()
    }
    override func cancelOperation(_: Any?) { close() }
    func textView(_: NSTextView, doCommandBy s: Selector) -> Bool {
        switch s {
        case #selector(NSResponder.cancelOperation(_:)): close()
        case #selector(NSResponder.insertTab(_:)), #selector(NSResponder.insertBacktab(_:)): break
        case #selector(NSResponder.insertNewline(_:)):
            let text = input.string.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty { close() } else if submit(text) { close() } else { refuse() }
        default: return false // Option-Return starts a new line
        }
        return true
    }
    /// Shakes the field and says why.
    private func refuse() {
        hint("Type “stop” to end the task")
        NSAccessibility.post(
            element: input, notification: .announcementRequested, userInfo: [.announcement: "Axon is still working. Type stop to end the task.", .priority: NSAccessibilityPriorityLevel.high.rawValue])
        contentView?.wantsLayer = true
        input.selectAll(nil)
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, let l = contentView?.layer else { return }
        let a = CAKeyframeAnimation(keyPath: "transform.translation.x")
        a.values = [0, -7, 6, -4, 2, 0]; a.duration = 0.35
        l.add(a, forKey: "no")
    }
}

/// It stays at the first line while the field grows.
private struct FieldIcon: View {
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        Canvas { c, _ in c.withCGContext { Icons.draw(.listening, light: scheme == .light, in: $0) } }.frame(width: 22, height: 18).accessibilityHidden(true)
            .padding(.leading, 15).frame(height: Typed.line).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// The part of the overlay that can be clicked: only the cell itself, never the tendrils.
final class CellButton: NSView {
    var action: () -> Void = {}
    override func acceptsFirstMouse(for _: NSEvent?) -> Bool { true }
    override func mouseUp(with e: NSEvent) { if bounds.contains(convert(e.locationInWindow, from: nil)) { action() } }
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityPerformPress() -> Bool { action(); return true }
}
