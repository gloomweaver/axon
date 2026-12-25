import AppKit
import SwiftUI

/// The text field. It takes the keyboard but leaves the app in front active, so "this" still means what is selected there.
@MainActor
final class Field: NSPanel, NSTextFieldDelegate {
    static let rect = CGRect(x: -165, y: Scene.top, width: 330, height: 42)
    /// The window reaches up to the edge, because the capsule grows down from there.
    static let room = CGRect(x: -165, y: 0, width: 330, height: Scene.top + 48)
    /// Returns false when nothing could be done with the text, which then stays.
    var submit: (String) -> Bool = { _ in false }, closed: () -> Void = {}
    let input = NSTextField()

    init(stage: Stage) {
        super.init(contentRect: CGRect(origin: .zero, size: Self.room.size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        Panels.float(self)
        input.isBordered = false; input.drawsBackground = false; input.focusRingType = .none
        input.font = .systemFont(ofSize: 16); input.cell?.isScrollable = true; input.cell?.wraps = false; input.usesSingleLineMode = true
        input.delegate = self
        input.setAccessibilityLabel("Ask Axon")
        // The input lies on top of the glass and is always there. Inside the animated pane it would not exist yet when the
        // window opens, and could not take the keyboard.
        let all = NSView(frame: CGRect(origin: .zero, size: Self.room.size)), glass = Panels.hosting(StagePane(stage: stage, place: 0, origin: Self.room.origin) { FieldIcon() })
        glass.frame = all.bounds
        input.frame = CGRect(x: 47, y: Self.room.maxY - Self.rect.midY - 11, width: Self.rect.width - 67, height: 22)
        all.addSubview(glass); all.addSubview(input)
        contentView = all
    }
    override var canBecomeKey: Bool { true }

    func open(busy: Bool) {
        input.stringValue = ""
        hint(busy ? "Type “stop” to end the task" : "Ask Axon…")
        makeKeyAndOrderFront(nil)
        makeFirstResponder(input)
    }
    /// The text appears together with the glass. What is typed before that is not lost.
    func follow(_ p: Form.Pane?) { input.alphaValue = p?.shows ?? 0 }
    private func hint(_ s: String) {
        let ink = Ink(dark: effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua)
        input.textColor = ink.nsColor(1)
        input.placeholderAttributedString = NSAttributedString(string: s, attributes: [.font: input.font!, .foregroundColor: ink.nsColor(0.75)])
    }
    override func close() {
        guard isVisible else { return }
        input.alphaValue = 0
        orderOut(nil) // the app in front gets its keyboard focus back
        closed()
    }
    /// A click elsewhere closes an empty field. A half-written request stays.
    override func resignKey() {
        super.resignKey()
        if input.stringValue.isEmpty { close() }
    }
    override func cancelOperation(_: Any?) { close() }
    func control(_: NSControl, textView _: NSTextView, doCommandBy s: Selector) -> Bool {
        if s == #selector(NSResponder.cancelOperation(_:)) { close(); return true }
        guard s == #selector(NSResponder.insertNewline(_:)) else { return false }
        let text = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { close() } else if submit(text) { close() } else { refuse() }
        return true
    }
    /// Shakes the field and says why.
    private func refuse() {
        hint("Type “stop” to end the task")
        NSAccessibility.post(
            element: input, notification: .announcementRequested, userInfo: [.announcement: "Axon is still working. Type stop to end the task.", .priority: NSAccessibilityPriorityLevel.high.rawValue])
        contentView?.wantsLayer = true
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, let l = contentView?.layer else { return input.selectText(nil) }
        let a = CAKeyframeAnimation(keyPath: "transform.translation.x")
        a.values = [0, -7, 6, -4, 2, 0]; a.duration = 0.35
        l.add(a, forKey: "no")
        input.selectText(nil)
    }
}

private struct FieldIcon: View {
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        Canvas { c, _ in c.withCGContext { Icons.draw(.listening, light: scheme == .light, in: $0) } }.frame(width: 22, height: 18).accessibilityHidden(true)
            .padding(.leading, 15).frame(width: Field.rect.width, height: Field.rect.height, alignment: .leading)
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
