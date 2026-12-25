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

    static let size = 13.5, line = 34.0, widest = 440.0
    static func font(_ k: Kind) -> NSFont { .systemFont(ofSize: k == .gist || k == .request ? 12.5 : size, weight: k == .gist || k == .request ? .regular : .medium) }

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
            let wide = (text as NSString).size(withAttributes: [.font: font(kind)]).width, room = kind == .failure ? 60.0 : 40.0
            // Two pods sit a little to each side, as if the web had caught them there.
            let shift = shown.count == 1 ? 0 : out.isEmpty ? -14.0 : 16
            if kind == .answer || kind == .failure, wide > widest - room || text.contains(where: \.isNewline) {
                let r = (text as NSString).boundingRect(with: CGSize(width: widest - 56, height: 5000), options: [.usesLineFragmentOrigin], attributes: [.font: font(kind)])
                out.append(Pod(kind: kind, text: text, rect: CGRect(x: -widest / 2, y: y, width: widest, height: min(210, r.height.rounded(.up) + 30)), long: true))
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
    func pane(_ r: CGRect) -> some View { frame(width: r.width, height: r.height).glass(in: .rect(cornerRadius: Scene.radius(r), style: .circular)) }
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
    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            if place < stage.panes.count {
                let p = stage.panes[place]
                ZStack { content }
                    .opacity(p.shows)
                    .pane(p.rect).clipShape(.rect(cornerRadius: Scene.radius(p.rect), style: .circular))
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
private struct PodText: View {
    let pod: Pod, close: () -> Void
    var body: some View {
        let font = Font(Pod.font(pod.kind))
        if pod.long {
            HStack(alignment: .top, spacing: 8) {
                ScrollView { Text(pod.text).font(font).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 14) }
                Button(action: close) { Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).frame(width: 20, height: 20).contentShape(.rect) }
                    .buttonStyle(.plain).foregroundStyle(.secondary).padding(.top, 11).accessibilityLabel("Close")
            }.padding(.leading, 18).padding(.trailing, 10)
        } else {
            HStack(spacing: 6) {
                if pod.kind == .failure { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red) }
                Text(pod.text).font(font).lineLimit(1).truncationMode(.tail).foregroundStyle(pod.kind == .gist || pod.kind == .request ? .secondary : .primary)
            }.padding(.horizontal, 16)
        }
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
