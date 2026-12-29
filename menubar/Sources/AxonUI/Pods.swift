import AppKit
import AxonEngine
import SwiftUI

public typealias Mood = AxonEngine.Status

/// One unified liquid-glass island card, in points below the middle of the edge.
struct Pod: Equatable, Identifiable {
    enum Kind: Equatable { case step, gist, request, answer, failure }
    var kind: Kind, text: String, rect: CGRect
    /// Optional secondary line (e.g. request above answer, or reasoning gist below the current step) inside the same unified card.
    var detail = ""
    /// True when `detail` sits above `text` (like a user request above the final answer); false when it sits below (like gist under step).
    var detailAbove = false
    /// Listening waveform bar inside the island.
    var listening = false
    /// Live grayish speech preview while talking.
    var preview = false
    /// Too long for one line: it can be scrolled, selected and closed.
    var long = false
    var id: Int { kind == .step || kind == .request ? 0 : 1 }

    static let line = 44.0, widest = 440.0, tallest = 220.0
    /// The room above and below the text.
    static let pad = 16.0
    /// Height added when a unified card carries a quiet second line + hairline divider.
    static let detailHeight = 32.0
    /// One size for everything. What happens right now is a little stronger, and what it is about a little softer.
    static func font(_ k: Kind) -> NSFont { .systemFont(ofSize: 13, weight: k == .step ? .medium : .regular) }
    static let detailFont = NSFont.systemFont(ofSize: 11.5, weight: .regular)
    var quiet: Bool { kind == .gist || kind == .request }
    /// The room for an icon, the text and the close button.
    static let side = 16.0, icon = 22.0, close = 28.0
    static func height(_ text: String, _ k: Kind, _ width: Double) -> Double {
        (text as NSString).boundingRect(with: CGSize(width: width, height: 9000), options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font(k)]).height.rounded(.up)
    }
    /// The narrowest width that needs no more lines, so that no line is left with a single word.
    static func balanced(_ text: String, _ k: Kind, _ most: Double) -> Double {
        let h = height(text, k, most)
        guard h < 90 else { return most }
        var low = 140.0, high = most
        while high - low > 2 { let m = (low + high) / 2; if height(text, k, m) > h { low = m } else { high = m } }
        return high.rounded(.up)
    }

    /// The unified island card for a moment. `top` is where it starts.
    static func plan(_ s: Snapshot, mood: Mood, top: Double) -> [Pod] {
        if s.question != nil { return [] }
        if s.step == Engine.listening || mood == .listening || mood == .dictating {
            let live = s.live.trimmingCharacters(in: .whitespacesAndNewlines)
            let label = live.isEmpty ? (mood == .dictating ? "Dictating…" : "Listening…") : live
            let w = live.isEmpty ? 270.0 : min(widest, max(270.0, (label as NSString).size(withAttributes: [.font: font(.step)]).width + 92))
            return [Pod(kind: .step, text: label, rect: CGRect(x: -w / 2, y: top, width: w, height: line), listening: true, preview: !live.isEmpty)]
        }
        if s.step.isEmpty {
            // Trouble outside a task, such as a missing microphone.
            return mood == .error && !s.last.isEmpty ? [card(.failure, s.last, top: top)] : []
        }
        if !s.done {
            let topQuote = !s.request.isEmpty ? s.request : s.gist
            let above = !s.request.isEmpty
            return [card(.step, s.step, detail: topQuote, detailAbove: above, fixedWidth: !topQuote.isEmpty ? 360 : nil, top: top)]
        }
        return [card(s.failed ? .failure : .answer, s.step, detail: s.request, detailAbove: true, top: top)]
    }
    private static func card(_ kind: Kind, _ text: String, detail: String = "", detailAbove: Bool = false, fixedWidth: Double? = nil, top: Double) -> Pod {
        let wide = (text as NSString).size(withAttributes: [.font: font(kind)]).width
        let detailWide = detail.isEmpty ? 0 : (detail as NSString).size(withAttributes: [.font: detailFont]).width
        let room = 2 * side + (kind == .failure ? icon : 24) + (kind == .step ? 54 : 0)
        let extraH = detail.isEmpty ? 0 : detailHeight
        if kind == .answer || kind == .failure, wide > widest - room || text.contains(where: \.isNewline) {
            let extra = side + close + 6 + (kind == .failure ? icon : 0), inner = balanced(text, kind, widest - extra), w = max(inner + extra + 2, min(widest, detailWide + 2 * side))
            let h = min(tallest, height(text, kind, inner) + 2 * pad + extraH)
            return Pod(kind: kind, text: text, rect: CGRect(x: -w / 2, y: top, width: w, height: h), detail: detail, detailAbove: detailAbove, long: true)
        }
        let needed = max(wide + room, detailWide + 2 * side + 44)
        let w = fixedWidth ?? min(widest, max(220, (needed / 30).rounded(.up) * 30))
        return Pod(kind: kind, text: text, rect: CGRect(x: -w / 2, y: top, width: w, height: line + extraH), detail: detail, detailAbove: detailAbove)
    }
}

extension View {
    /// The system's Liquid Glass, or its older blurred material before macOS 26.
    @ViewBuilder func glass(in shape: some Shape) -> some View {
        if #available(macOS 26, *) { glassEffect(.regular, in: shape) } else { background(.regularMaterial, in: shape) }
    }
    /// A dark smoked liquid-glass island card matching the prototype.
    func pane(_ r: CGRect, dark _: Bool, mood: Mood = .idle) -> some View {
        let radius = Scene.radius(r)
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let hue = Icons.hue(mood == .idle ? .thinking : mood)
        let active = mood != .idle && mood != .stopped
        let glowColor = Color(red: hue.r, green: hue.g, blue: hue.b)
        return frame(width: r.width, height: r.height)
            .background {
                ZStack {
                    shape.fill(
                        LinearGradient(
                            colors: [Color(red: 0.086, green: 0.102, blue: 0.141).opacity(0.92), Color(red: 0.040, green: 0.047, blue: 0.072).opacity(0.96)],
                            startPoint: .top, endPoint: .bottom))
                    shape.fill(
                        RadialGradient(
                            colors: [Color.white.opacity(0.11), .clear],
                            center: .top, startRadius: 0, endRadius: max(r.width * 0.55, 110)))
                }
            }
            .overlay(shape.strokeBorder(Color.white.opacity(0.15), lineWidth: 1))
            .overlay(
                shape.inset(by: 0.5)
                    .strokeBorder(
                        LinearGradient(colors: [Color.white.opacity(0.24), Color.white.opacity(0.03)], startPoint: .top, endPoint: .bottom),
                        lineWidth: 0.75))
            .shadow(color: active ? glowColor.opacity(0.30) : .clear, radius: 18, x: 0, y: 2)
            .shadow(color: Color.black.opacity(0.55), radius: 16, x: 0, y: 8)
            .environment(\.ink, Ink(dark: true))
    }
}

/// The color of text on glass. The system's own secondary color takes on the wallpaper and can disappear in it, so this one
/// is solid.
struct Ink: Equatable {
    var dark = true
    /// How much the shade takes away from the wallpaper where the text is.
    static let shade = 0.58
    var color: Color { Color(nsColor: nsColor(1)) }
    var quiet: Color { Color(nsColor: nsColor(0.88)) }
    func nsColor(_ a: Double) -> NSColor { NSColor(white: dark ? 1 : 0.06, alpha: a) }
}
private struct InkKey: EnvironmentKey { static let defaultValue = Ink() }
extension EnvironmentValues {
    var ink: Ink {
        get { self[InkKey.self] }
        set { self[InkKey.self] = newValue }
    }
}
/// A soft shade behind the text keeps it readable on any wallpaper. It fades out before the rim, where the glass stays clear.
struct Shade: View {
    let size: CGSize, dark: Bool
    var body: some View {
        RoundedRectangle(cornerRadius: min(size.height / 2, 18)).fill((dark ? Color.black : .white).opacity(Ink.shade)).padding(.horizontal, 5).padding(.vertical, 2).blur(radius: 4)
    }
}

/// Where the glass is in this frame, and what is in it. The pods, the text field and the question all follow it.
@MainActor
final class Stage: ObservableObject {
    /// By place in the web, from top to bottom.
    @Published var pods: [Int: Pod] = [:]
    @Published var panes: [Form.Pane] = []
    /// Places that another window fills.
    @Published var taken: Set<Int> = []
    @Published var origin = CGPoint(x: -Scene.size.width / 2, y: 0)
    @Published var mood: Mood = .idle
    @Published var busy = false
    @Published var started: Date?
    @Published var level: Float = 0
    var close: () -> Void = {}, hover: (Bool) -> Void = { _ in }, stop: () -> Void = {}
}

/// One pane at its place in this frame. What is in it appears once there is room.
struct StagePane<Content: View>: View {
    @ObservedObject var stage: Stage
    let place: Int, origin: CGPoint
    @ViewBuilder let content: Content
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            if place < stage.panes.count {
                let p = stage.panes[place]
                ZStack { content }
                    .opacity(p.shows)
                    .pane(p.rect, dark: scheme == .dark, mood: stage.mood)
                    // When everything goes, the whole window fades instead: that always works cleanly.
                    .opacity(stage.panes.contains { $0.alpha >= 1 } ? p.alpha : 1)
                    .offset(x: p.rect.minX - origin.x, y: p.rect.minY - origin.y)
            }
        }
    }
}

struct PodsView: View {
    @ObservedObject var stage: Stage
    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(stage.panes.indices.filter { !stage.taken.contains($0) }, id: \.self) { i in
                StagePane(stage: stage, place: i, origin: stage.origin) {
                    if let pod = stage.pods[i] {
                        PodText(pod: pod, mood: stage.mood, busy: stage.busy, started: stage.started, level: stage.level, close: stage.close, stop: stage.stop)
                            .frame(width: pod.rect.width, height: pod.rect.height)
                            .id(pod.listening ? "listening" : pod.text)
                            .transition(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? .opacity : AnyTransition(.blurReplace))
                    }
                }
                .animation(.easeOut(duration: 0.20), value: stage.pods[i])
            }
        }
        .onHover { stage.hover($0) }
        .accessibilityElement(children: .contain)
    }
}
struct PodText: View {
    let pod: Pod
    var mood: Mood = .idle
    var busy = false
    var started: Date?
    var level: Float = 0
    let close: () -> Void
    var stop: () -> Void = {}
    @Environment(\.ink) private var ink
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !pod.detail.isEmpty, pod.detailAbove {
                detailLine
                divider
            }
            mainRow
            if !pod.detail.isEmpty, !pod.detailAbove {
                divider
                detailLine
            }
        }
        .padding(.leading, Pod.side).padding(.trailing, pod.long ? 10 : Pod.side)
        .padding(.vertical, pod.detail.isEmpty ? 0 : 10)
    }
    private var detailLine: some View {
        HStack(spacing: 8) {
            Text(pod.detail)
                .font(Font(Pod.detailFont))
                .foregroundStyle(Color.white.opacity(0.55))
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
            if busy, pod.detailAbove, let started {
                TimelineView(.periodic(from: started, by: 0.2)) { ctx in
                    Text(String(format: "%04.1fs", max(0, ctx.date.timeIntervalSince(started))))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Color.white.opacity(0.38))
                        .monospacedDigit()
                }
            }
        }
    }
    private var divider: some View {
        Rectangle().fill(Color.white.opacity(0.10)).frame(height: 0.75)
    }
    private var mainRow: some View {
        HStack(alignment: .center, spacing: 8) {
            if pod.listening {
                let amp = max(0.25, Double(level))
                HStack(spacing: 2.5) {
                    ForEach([0.45, 0.9, 0.65, 1.0], id: \.self) { h in
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(Color(red: 0.22, green: 0.74, blue: 0.97))
                            .frame(width: 2.5, height: max(3.5, 15 * h * amp))
                    }
                }
                .frame(width: 18, height: 15)
                .animation(.easeOut(duration: 0.12), value: level)
            } else if pod.kind == .failure {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 12.5))
                    .foregroundStyle(Color(red: 0.97, green: 0.44, blue: 0.44))
                    .accessibilityLabel("Error")
            } else if pod.kind == .step {
                MoodOrb(mood: mood, size: 8)
            }

            if pod.long {
                let text = words.lineLimit(nil).textSelection(.enabled).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                if pod.rect.height < Pod.tallest { text } else { ScrollView { text.padding(.vertical, 6) } }
                Button(action: close) { Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)).frame(width: 20, height: 20).contentShape(.rect) }
                    .buttonStyle(.plain).foregroundStyle(Color.white.opacity(0.5)).frame(width: Pod.close, alignment: .trailing).accessibilityLabel("Close")
            } else {
                words.lineLimit(1).truncationMode(.tail).frame(maxWidth: .infinity, alignment: .leading)
                if pod.listening {
                    Text("Esc")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(Color.white.opacity(0.4))
                } else if busy, pod.kind == .step {
                    Button(action: stop) {
                        Text("Stop")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Color.white.opacity(0.82))
                            .padding(.horizontal, 9).padding(.vertical, 3.5)
                            .background(Color.white.opacity(0.11), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }
    private var words: Text {
        let color: Color =
            pod.kind == .failure ? Color(red: 1.0, green: 0.86, blue: 0.86)
            : pod.preview ? Color.white.opacity(0.58)
            : Color.white.opacity(pod.quiet ? 0.85 : 0.96)
        return Text(pod.text)
            .font(Font(Pod.font(pod.kind)))
            .foregroundStyle(color)
    }
}

/// Every step of the current or latest task, with the full reasoning. Opens from the menu.
struct TrailView: View {
    @ObservedObject var model: Model
    var body: some View {
        ScrollViewReader { scroll in
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if model.trail.isEmpty { Text("Nothing yet. Ask Axon for something.").foregroundStyle(.secondary) }
                    ForEach(Array(model.trail.enumerated()), id: \.offset) { _, a in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(a.text).fontWeight(.semibold)
                            if !a.thought.isEmpty { Text(a.thought.trimmingCharacters(in: .whitespacesAndNewlines)).font(.callout).foregroundStyle(.secondary) }
                        }
                    }
                    Color.clear.frame(height: 1).id("end")
                }
                .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(14)
            }
            .onChange(of: model.trail) { scroll.scrollTo("end", anchor: .bottom) }
        }
    }
}
