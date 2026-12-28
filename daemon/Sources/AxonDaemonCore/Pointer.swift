import AppKit
import SwiftUI

/// One move of Axon's pointer to the element it is about to use. Points have a top-left origin.
public struct Flight: Equatable {
    public var from: CGPoint, target: CGRect
    public init(from: CGPoint?, target: CGRect) {
        self.target = target
        // The first time, it slides in from close by.
        self.from = from ?? CGPoint(x: target.midX + 46, y: target.midY + 58)
    }
    /// The action waits this long, so the pointer is seen to arrive first.
    public static let duration = 0.22
    /// How long the ring and the outline take to fade after that.
    static let echo = 0.5
    public var tip: CGPoint { CGPoint(x: target.midX, y: target.midY) }

    /// Where the tip is, on a slightly curved path.
    func position(_ t: Double) -> CGPoint {
        let x = min(1, max(0, t / Self.duration)), k = x * x * (3 - 2 * x), bend = 0.12 * sin(.pi * k)
        let dx = tip.x - from.x, dy = tip.y - from.y
        return CGPoint(x: from.x + dx * k + dy * bend, y: from.y + dy * k - dx * bend)
    }
    /// Everything the drawing can touch.
    var area: CGRect {
        let base = target.union(CGRect(origin: from, size: .zero))
        return [0.35, 0.5, 0.65]
            .reduce(base) { $0.union(CGRect(origin: position(Self.duration * $1), size: .zero)) }
            .insetBy(dx: -60, dy: -60)
    }
}

/// Axon's own pointer, drawn in the colours of the logo. The person's cursor is never moved for it.
public struct PointerView: View {
    let flight: Flight, since: Date, still: Bool
    /// Fixed time for previews.
    let time: Double?
    public init(_ flight: Flight, since: Date = .now, still: Bool = false, time: Double? = nil) { self.flight = flight; self.since = since; self.still = still; self.time = time }

    static let cyan = Color(.sRGB, red: 0.02, green: 0.93, blue: 1), blue = Color(.sRGB, red: 0.1, green: 0.44, blue: 1), indigo = Color(.sRGB, red: 0.3, green: 0.3, blue: 1)
    static let ink = Color(.sRGB, red: 0.01, green: 0.05, blue: 0.2)

    public var body: some View {
        TimelineView(.animation(paused: time != nil || still)) { tl in
            Canvas { ctx, _ in Self.draw(flight, time ?? (still ? 10 : tl.date.timeIntervalSince(since)), ctx) }
        }
        .accessibilityHidden(true)
    }

    /// An arrow with its tip at the origin and soft corners.
    static let arrow: Path = {
        let p: [CGPoint] = [CGPoint(x: 0, y: 0), CGPoint(x: 7.4, y: 23), CGPoint(x: 11.6, y: 13.2), CGPoint(x: 21.6, y: 9.4)]
        var path = Path()
        path.move(to: CGPoint(x: 3.7, y: 11.5))
        for i in 1...4 { path.addArc(tangent1End: p[i % 4], tangent2End: p[(i + 1) % 4], radius: i == 4 ? 1.4 : 2.4) }
        path.closeSubpath()
        return path
    }()

    static func draw(_ f: Flight, _ t: Double, _ ctx: GraphicsContext) {
        let at = f.position(t), landed = (t - Flight.duration) / Flight.echo
        let shade = GraphicsContext.Shading.linearGradient(Gradient(colors: [cyan, blue, indigo]), startPoint: .zero, endPoint: CGPoint(x: 14, y: 22))

        // The outline says what is about to be used.
        let show = min(1, t / 0.12) * (1 - min(1, max(0, landed)))
        if show > 0.01 {
            let r = f.target.insetBy(dx: -4, dy: -4), box = Path(roundedRect: r, cornerRadius: min(9, r.height / 2), style: .continuous)
            let colors = GraphicsContext.Shading.linearGradient(Gradient(colors: [cyan, blue, indigo]), startPoint: r.origin, endPoint: CGPoint(x: r.maxX, y: r.maxY))
            ctx.drawLayer { c in
                c.opacity = show
                c.addFilter(.shadow(color: blue.opacity(0.7), radius: 6))
                c.stroke(box, with: colors, lineWidth: 2.5)
            }
        }
        // While it moves, it pulls three capsules behind it, like the ones in the logo.
        if t > 0, t < Flight.duration + 0.12 {
            for i in 1...3 {
                let a = f.position(t - 0.028 * Double(i)), b = f.position(t - 0.028 * Double(i) - 0.016)
                guard hypot(at.x - a.x, at.y - a.y) > 6 else { continue }
                let line = Path {
                    $0.move(to: b); $0.addLine(to: a)
                }
                ctx.stroke(line, with: .color([cyan, blue, indigo][i - 1].opacity(0.75 - 0.18 * Double(i))), style: StrokeStyle(lineWidth: 7 - Double(i), lineCap: .round))
            }
        }
        if landed > 0, landed < 1 {
            let r = 5 + 24 * (1 - pow(1 - landed, 2))
            ctx.stroke(Path(ellipseIn: CGRect(x: at.x - r, y: at.y - r, width: 2 * r, height: 2 * r)), with: .color(cyan.opacity(pow(1 - landed, 1.5))), lineWidth: 3 - 2 * landed)
        }

        var c = ctx
        c.translateBy(x: at.x, y: at.y)
        // It dips a little as it presses.
        let dip = landed > 0 && landed < 0.4 ? 1 - 0.14 * sin(.pi * landed / 0.4) : 1
        c.scaleBy(x: dip, y: dip)
        c.opacity = min(1, 0.3 + t / 0.1)
        c.drawLayer { g in
            g.addFilter(.blur(radius: 7)); g.fill(arrow, with: .color(blue.opacity(0.8)))
        }
        c.drawLayer { g in
            g.addFilter(.shadow(color: ink.opacity(0.55), radius: 2.5, y: 1.5))
            g.stroke(arrow, with: .color(.white), style: StrokeStyle(lineWidth: 3.4, lineJoin: .round))
        }
        c.fill(arrow, with: shade)
    }
}

/// Shows the pointer above all windows. It lets every click through and never takes focus.
public enum Pointer {
    @MainActor private static var window: NSPanel?
    @MainActor private static var last: CGPoint?
    @MainActor private static var fade: DispatchWorkItem?

    /// Moves to an element and returns once the pointer is there. Never call it on the main thread.
    public static func move(to frame: CGRect) {
        DispatchQueue.main.async { MainActor.assumeIsolated { fly(frame) } }
        usleep(useconds_t(Flight.duration * 1e6))
    }
    /// Fades out, for when the task is over.
    @MainActor public static func hide() {
        fade?.cancel()
        last = nil
        guard let w = window, w.isVisible else { return }
        NSAnimationContext.runAnimationGroup(
            {
                $0.duration = 0.3
                w.animator().alphaValue = 0
            }, completionHandler: { MainActor.assumeIsolated { if last == nil { w.orderOut(nil) } } })
    }

    @MainActor private static func fly(_ frame: CGRect) {
        guard let main = NSScreen.screens.first else { return }
        // Accessibility counts from the top left of the main screen, AppKit from its bottom left.
        func flip(_ r: CGRect) -> CGRect { CGRect(x: r.minX, y: main.frame.height - r.maxY, width: r.width, height: r.height) }
        func screen(_ p: CGPoint) -> NSScreen? { NSScreen.screens.first { flip($0.frame).contains(p) } }
        // A window shows on one display only, so a flight never spans two.
        let tip = CGPoint(x: frame.midX, y: frame.midY)
        var f = Flight(from: last.flatMap { screen($0) == screen(tip) ? $0 : nil }, target: frame)
        let area = f.area
        f.from.x -= area.minX; f.from.y -= area.minY; f.target = frame.offsetBy(dx: -area.minX, dy: -area.minY)
        last = tip

        let w = window ?? panel()
        window = w
        w.contentView = NSHostingView(rootView: PointerView(f, still: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion))
        w.setFrame(flip(area), display: true)
        NSAnimationContext.runAnimationGroup {
            $0.duration = 0
            w.animator().alphaValue = 1
        }
        w.orderFrontRegardless()

        // It rests where it last acted while the model thinks, without redrawing.
        fade?.cancel()
        let rest = DispatchWorkItem { MainActor.assumeIsolated { settle(f, w) } }
        fade = rest
        DispatchQueue.main.asyncAfter(deadline: .now() + Flight.duration + Flight.echo, execute: rest)
    }
    @MainActor private static func settle(_ f: Flight, _ w: NSPanel) {
        (w.contentView as? NSHostingView<PointerView>)?.rootView = PointerView(f, time: 10)
        let end = DispatchWorkItem { MainActor.assumeIsolated { hide() } }
        fade = end
        DispatchQueue.main.asyncAfter(deadline: .now() + 60, execute: end) // in case nobody calls hide()
    }
    @MainActor private static func panel() -> NSPanel {
        let p = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.level = .screenSaver
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.hidesOnDeactivate = false
        p.ignoresMouseEvents = true
        p.isReleasedWhenClosed = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        return p
    }
}
