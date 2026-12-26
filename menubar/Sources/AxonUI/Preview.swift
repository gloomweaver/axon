import AppKit
import AxonEngine
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

/// Renders the real views to files, so the design can be checked without running the app.
@MainActor
public enum Preview {
    /// The upper middle of a desktop, with the logo where the app puts it.
    struct Desktop: View {
        let wallpaper: NSImage?, dark: Bool, mood: Mood, t: Double, title: String
        var body: some View {
            VStack(spacing: 0) {
                HStack(spacing: 14) {
                    Image(systemName: "apple.logo"); Text("Finder").bold(); Text("File"); Text("Edit"); Spacer(); Text(title).bold(); Spacer(); Image(systemName: "wifi"); Text("9:41")
                }
                .font(.system(size: 11)).foregroundStyle(dark ? .white : .black).padding(.horizontal, 12).frame(height: 24)
                .background((dark ? Color.black : .white).opacity(0.25))
                Badge(NeuronView(mood: mood, time: t))
                Spacer(minLength: 0)
            }
            .frame(width: 400, height: 116)
            .background { if let wallpaper { Image(nsImage: wallpaper).resizable().scaledToFill() } else { dark ? Color(white: 0.08) : Color(white: 0.97) } }
            .clipped()
        }
    }
    struct Sheet: View {
        let papers: [(NSImage?, Bool)], t: Double
        var body: some View {
            Grid(horizontalSpacing: 6, verticalSpacing: 6) {
                ForEach(Array(Mood.allCases.enumerated()), id: \.offset) { _, m in
                    GridRow { ForEach(0..<papers.count, id: \.self) { i in Desktop(wallpaper: papers[i].0, dark: papers[i].1, mood: m, t: t, title: m.rawValue) } }
                }
            }.background(.black)
        }
    }
    static func image(_ v: some View, scale: CGFloat) -> CGImage? { let r = ImageRenderer(content: v); r.scale = scale; return r.cgImage }

    /// Also draws buttons, which ImageRenderer leaves out.
    static func drawn(_ v: some View) -> CGImage? {
        let h = NSHostingView(rootView: v), w = NSWindow(contentRect: NSRect(origin: .zero, size: h.fittingSize), styleMask: .borderless, backing: .buffered, defer: false)
        w.contentView = h
        h.layoutSubtreeIfNeeded()
        guard let b = h.bitmapImageRepForCachingDisplay(in: h.bounds) else { return nil }
        h.cacheDisplay(in: h.bounds, to: b)
        return b.cgImage
    }

    /// The settings window with its frame, on every page.
    static func settings(dark: Bool) -> [(name: String, image: CGImage)] {
        let model = Model(), place = SettingsWindow.Place(), w = SettingsWindow.make(model, place)
        model.memories.sample = [
            Memory(own: true, text: "When I say calendar, I mean the work calendar"), Memory(own: true, place: .init(app: "Notes"), text: "Put new notes into the folder Ideas"),
            Memory(own: false, place: .init(site: "example.com"), text: "In example.com: type into SearchField \"Search\", then press return."),
        ]
        w.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        return (SettingsPage.allCases.map(\.rawValue) + ["Memory", "Request"]).compactMap { name in
            if let p = SettingsPage(rawValue: name) {
                place.page = p
            } else if name == "Memory" {
                place.page = .memories; model.memories.edit(model.memories.list[1])
            } else {
                place.page = .debug; model.memories.draft = nil
                model.traces.show(model.traces.list.first?.id)
            }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 1.5)) // the page looks for models and programs
            guard let v = w.contentView?.superview, let b = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return nil }
            v.cacheDisplay(in: v.bounds, to: b)
            return b.cgImage.map { (name, $0) }
        }
    }

    /// `papers` are wallpaper files, light first and then dark.
    public static func write(to dir: URL, papers: [String]) {
        let p: [(NSImage?, Bool)] = [false, true].enumerated().map { i, dark in (i < papers.count ? NSImage(contentsOfFile: papers[i]) : nil, dark) }
        func save(_ frames: [CGImage], _ name: String, _ type: UTType) {
            guard let d = CGImageDestinationCreateWithURL(dir.appendingPathComponent(name) as CFURL, type.identifier as CFString, frames.count, nil) else { return }
            CGImageDestinationSetProperties(d, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
            for f in frames { CGImageDestinationAddImage(d, f, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFUnclampedDelayTime: 0.04]] as CFDictionary) }
            CGImageDestinationFinalize(d)
        }
        save([1.42].compactMap { image(Sheet(papers: p, t: $0), scale: 2) }, "states.png", .png)
        let store = ModelStore(ModelSpec.list, missing: true)
        save([drawn(ModelsCard(store: store) { _ in }.padding(20))].compactMap { $0 }, "models.png", .png)
        for dark in [false, true] { for (name, i) in settings(dark: dark) { save([i], "settings-\(name.lowercased())\(dark ? "-dark" : "").png", .png) } }
        save((0..<112).compactMap { image(Sheet(papers: p, t: 0.5 + Double($0) * 0.04), scale: 1) }, "states.gif", .gif)
    }
}
