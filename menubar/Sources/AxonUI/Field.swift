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
    private let input = NSTextField()

    init(stage: Stage) {
        super.init(contentRect: CGRect(origin: .zero, size: Self.room.size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        Panels.float(self)
        input.isBordered = false; input.drawsBackground = false; input.focusRingType = .none
        input.font = .systemFont(ofSize: 16); input.cell?.isScrollable = true; input.cell?.wraps = false; input.usesSingleLineMode = true
        input.delegate = self
        input.setAccessibilityLabel("Ask Axon")
        contentView = NSHostingView(rootView: StagePane(stage: stage, place: 0, origin: Self.room.origin) { FieldView(input: input) })
    }
    override var canBecomeKey: Bool { true }

    func open(busy: Bool) {
        input.stringValue = ""
        input.placeholderString = busy ? "Type “stop” to end the task" : "Ask Axon…"
        makeKeyAndOrderFront(nil)
        makeFirstResponder(input)
    }
    override func close() {
        guard isVisible else { return }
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
        input.placeholderString = "Type “stop” to end the task"
        NSAccessibility.post(
            element: input, notification: .announcementRequested, userInfo: [.announcement: "Axon is still working. Type stop to end the task.", .priority: NSAccessibilityPriorityLevel.high.rawValue])
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, let l = contentView?.layer else { return input.selectText(nil) }
        let a = CAKeyframeAnimation(keyPath: "transform.translation.x")
        a.values = [0, -7, 6, -4, 2, 0]; a.duration = 0.35
        l.add(a, forKey: "no")
        input.selectText(nil)
    }
}

private struct FieldView: View {
    struct Input: NSViewRepresentable {
        let view: NSTextField
        func makeNSView(context _: Context) -> NSTextField { view }
        func updateNSView(_: NSTextField, context _: Context) {}
    }
    let input: NSTextField
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        HStack(spacing: 10) {
            Canvas { c, _ in c.withCGContext { Icons.draw(.listening, light: scheme == .light, in: $0) } }.frame(width: 22, height: 18).accessibilityHidden(true)
            Input(view: input).frame(height: 22)
        }
        .padding(.leading, 15).padding(.trailing, 20).frame(width: Field.rect.width, height: Field.rect.height)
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
