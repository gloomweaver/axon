import AppKit
import AxonEngine
import SwiftUI

struct GazeMenu: View {
    @ObservedObject var gaze: GazeTracker
    var body: some View {
        Toggle("Eye tracking (uses the camera)", isOn: Binding(get: { gaze.on }, set: { gaze.setOn($0) }))
        if gaze.on { Button("Calibrate eye tracking") { gaze.calibrate() } }
        if !gaze.note.isEmpty { Text(gaze.note) }
    }
}

/// Marks where the person is looking. The ring grows with the typical miss, so it does not promise more than a webcam can tell.
struct GazeCircle: View {
    let radius: CGFloat
    var body: some View {
        ZStack {
            Circle().fill(.cyan.opacity(0.10))
            Circle().stroke(.black.opacity(0.35), lineWidth: 4)
            Circle().stroke(.cyan, lineWidth: 2)
            Circle().fill(.cyan).stroke(.black.opacity(0.35), lineWidth: 1).frame(width: 8, height: 8)
        }.frame(width: radius * 2, height: radius * 2).padding(3)
    }
}

struct GazeTargetView: View {
    @ObservedObject var gaze: GazeTracker
    var body: some View {
        ZStack {
            Color.black.opacity(0.88)
            if let t = gaze.target {
                let at = CGPoint(x: t.point.x - t.display.frame.minX, y: t.display.frame.maxY - t.point.y)
                ZStack {
                    Circle().stroke(.white.opacity(0.25), lineWidth: 4)
                    Circle().trim(from: 0, to: gaze.progress).stroke(.cyan, style: StrokeStyle(lineWidth: 4, lineCap: .round)).rotationEffect(.degrees(-90))
                    Circle().fill(.white).frame(width: 10, height: 10)
                }.frame(width: 44, height: 44).position(at)
                // Text next to a dot draws the eyes away from it, so it only shows when it is needed.
                if !t.hint.isEmpty || !gaze.note.isEmpty {
                    Text(gaze.note.isEmpty ? t.hint : gaze.note)
                        .font(.title3).foregroundStyle(.white).position(x: t.display.frame.width / 2, y: at.y + (t.point.y - t.display.frame.minY < 120 ? -60 : 60))
                }
            }
        }
    }
}

/// Covers one screen during calibration. It takes the keyboard without making Axon the active app, which macOS may refuse.
private final class TargetPanel: NSPanel {
    var onCancel: () -> Void = {}
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_: Any?) { onCancel() }
    override func mouseDown(with _: NSEvent) { onCancel() }
}

@MainActor
final class GazePanels {
    private let gaze: GazeTracker
    private let circle = Panels.panel(.statusBar, clickThrough: true)
    private var targets: TargetPanel?, radius: CGFloat = 0, watch: [Any] = []

    init(_ gaze: GazeTracker) {
        self.gaze = gaze
        gaze.setDisplays(Self.displays())
        watch.append(gaze.$gaze.sink { [weak self] in self?.show($0) })
        watch.append(gaze.$target.sink { [weak self] in self?.show($0) })
        watch.append(
            NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.gaze.setDisplays(Self.displays()) }
            })
    }
    private static func displays() -> [GazeDisplay] {
        NSScreen.screens.compactMap { s in (s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber).map { GazeDisplay(id: $0.uint32Value, frame: s.frame) } }
    }

    private func show(_ g: Gaze?) {
        guard let g else { return circle.orderOut(nil) }
        let r = min(max(g.radius, 24), 120)
        if r != radius {
            radius = r
            circle.contentView = NSHostingView(rootView: GazeCircle(radius: r))
            circle.setContentSize(circle.contentView!.fittingSize)
        }
        let size = circle.frame.size, frame = NSRect(origin: NSPoint(x: g.point.x - size.width / 2, y: g.point.y - size.height / 2), size: size)
        guard circle.isVisible, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            circle.setFrame(frame, display: true)
            return circle.orderFrontRegardless()
        }
        NSAnimationContext.runAnimationGroup {
            $0.duration = 0.07; circle.animator().setFrame(frame, display: true)
        }
    }
    private func show(_ t: GazeTracker.Target?) {
        guard let t else { targets?.orderOut(nil); targets = nil; return }
        if targets?.frame == t.display.frame { return }
        targets?.orderOut(nil)
        let p = TargetPanel(contentRect: t.display.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.level = .screenSaver
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hidesOnDeactivate = false
        p.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        p.contentView = NSHostingView(rootView: GazeTargetView(gaze: gaze))
        p.setFrame(t.display.frame, display: true)
        p.onCancel = { [weak self] in self?.gaze.cancelCalibration() }
        targets = p
        p.makeKeyAndOrderFront(nil)
    }
}
