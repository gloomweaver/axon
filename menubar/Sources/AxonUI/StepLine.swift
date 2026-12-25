import SwiftUI

/// The line under the logo: what Axon is doing, and the gist of why.
struct StepLine: View {
    let step: String, gist: String
    var body: some View {
        HStack(spacing: 7) {
            Text(step).fontWeight(.semibold).lineLimit(1).layoutPriority(1)
            if !gist.isEmpty { Text(gist).opacity(0.78).lineLimit(1).truncationMode(.tail) }
        }
        .font(.system(size: 12.5, design: .rounded))
        .padding(.horizontal, 12).padding(.vertical, 5)
        .glass(in: .capsule)
        .frame(maxWidth: 440)
        .fixedSize(horizontal: false, vertical: true)
    }
}

extension View {
    /// The system's Liquid Glass, or its older blurred material before macOS 26.
    @ViewBuilder func glass(in shape: some Shape) -> some View {
        if #available(macOS 26, *) { glassEffect(.regular, in: shape) } else { background(.regularMaterial, in: shape) }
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
