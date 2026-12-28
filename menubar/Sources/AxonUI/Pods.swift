import AppKit
import AxonEngine
import SwiftUI

public typealias Mood = AxonEngine.Status

/// One piece of glass with text in it, in points below the middle of the edge.
struct Pod: Equatable, Identifiable {
    enum Kind: Equatable { case step, gist, request, answer, failure }
    var kind: Kind, text: String, rect: CGRect
    /// Too long for one line: it can be scrolled, selected and closed.
    var long = false
    var id: Int { kind == .step || kind == .request ? 0 : 1 }

    static let line = 42.0, widest = 440.0, tallest = 220.0
    /// The room above and below the text.
    static let pad = 18.0
    /// One size for everything. What happens right now is a little stronger, and what it is about a little softer.
    static func font(_ k: Kind) -> NSFont { .systemFont(ofSize: 13.5, weight: k == .step ? .medium : .regular) }
    var quiet: Bool { kind == .gist || kind == .request }
    /// The room for an icon, the text and the close button.
    static let side = 18.0, icon = 22.0, close = 28.0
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

    /// The pods for a moment. `top` is where the first one may start.
    static func plan(_ s: Snapshot, mood: Mood, top: Double) -> [Pod] {
        if s.question != nil || s.step == Engine.listening { return [] }
        if s.step.isEmpty {
            // Trouble outside a task, such as a missing microphone.
            return mood == .error ? stack([(.failure, s.last)], top) : []
        }
        if !s.done { return stack([(.step, s.step), (.gist, s.gist)], top) }
        return stack([(.request, s.request), (s.failed ? .failure : .answer, s.step)], top)
    }
    private static func stack(_ all: [(Kind, String)], _ top: Double) -> [Pod] {
        var out: [Pod] = [], y = top
        let shown = all.filter { !$0.1.isEmpty }
        for (kind, text) in shown {
            let wide = (text as NSString).size(withAttributes: [.font: font(kind)]).width, room = 2 * side + (kind == .failure ? icon : 0)
            // Two pods sit a little to each side, as if the web had caught them there.
            let shift = shown.count == 1 ? 0 : out.isEmpty ? -14.0 : 16
            if kind == .answer || kind == .failure, wide > widest - room || text.contains(where: \.isNewline) {
                let extra = side + close + 6 + (kind == .failure ? icon : 0), inner = balanced(text, kind, widest - extra), w = inner + extra + 2
                out.append(Pod(kind: kind, text: text, rect: CGRect(x: -w / 2, y: y, width: w, height: min(tallest, height(text, kind, inner) + 2 * pad)), long: true))
            } else {
                // Widths come in steps, so the web does not twitch with every word. Reasoning changes all the time and keeps one width.
                let w = kind == .gist ? 360 : min(widest, max(150, ((wide + room) / 30).rounded(.up) * 30))
                out.append(Pod(kind: kind, text: text, rect: CGRect(x: shift - w / 2, y: y, width: w, height: line)))
            }
            y += out.last!.rect.height + 13
        }
        return out
    }
}

extension View {
    /// The system's Liquid Glass, or its older blurred material before macOS 26.
    @ViewBuilder func glass(in shape: some Shape) -> some View {
        if #available(macOS 26, *) { glassEffect(.regular, in: shape) } else { background(.regularMaterial, in: shape) }
    }
    /// A pane that the web holds. It has exactly the shape whose rim the web draws.
    func pane(_ r: CGRect, dark: Bool) -> some View {
        frame(width: r.width, height: r.height).background { Shade(size: r.size, dark: dark) }.environment(\.ink, Ink(dark: dark))
            .glass(in: .rect(cornerRadius: Scene.radius(r), style: .circular))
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
    var close: () -> Void = {}, hover: (Bool) -> Void = { _ in }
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
                    .pane(p.rect, dark: scheme == .dark).clipShape(.rect(cornerRadius: Scene.radius(p.rect), style: .circular))
                    // When everything goes, the whole window fades instead: that always works with real glass.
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
                        PodText(pod: pod, close: stage.close).frame(width: pod.rect.width, height: pod.rect.height)
                            .id(pod.text).transition(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? .opacity : AnyTransition(.blurReplace))
                    }
                }
                .animation(.easeOut(duration: 0.22), value: stage.pods[i])
            }
        }
        .onHover { stage.hover($0) }
        .accessibilityElement(children: .contain)
    }
}
struct PodText: View {
    let pod: Pod, close: () -> Void
    @Environment(\.ink) private var ink
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            if pod.kind == .failure {
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 12.5)).foregroundStyle(
                    ink.dark ? Color(red: 1, green: 0.62, blue: 0.55) : Color(red: 0.72, green: 0.1, blue: 0.08)
                )
                .frame(width: Pod.icon, alignment: .leading).accessibilityLabel("Error")
            }
            if pod.long {
                let text = words.lineLimit(nil).textSelection(.enabled).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                if pod.rect.height < Pod.tallest { text } else { ScrollView { text.padding(.vertical, Pod.pad) } }
                Button(action: close) { Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)).frame(width: 20, height: 20).contentShape(.rect) }
                    .buttonStyle(.plain).foregroundStyle(ink.quiet).frame(width: Pod.close, alignment: .trailing).accessibilityLabel("Close")
            } else {
                words.lineLimit(1).truncationMode(.tail)
            }
        }
        .padding(.leading, Pod.side).padding(.trailing, pod.long ? 8 : Pod.side)
    }
    private var words: Text { Text(pod.text).font(Font(Pod.font(pod.kind))).foregroundStyle(pod.quiet ? ink.quiet : ink.color) }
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
