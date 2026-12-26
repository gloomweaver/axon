import AVKit
import AxonEngine
import SwiftUI
import UniformTypeIdentifiers

/// A picture that Axon took, or the film of what a program watched. Both are shown from memory, so no copy is left on the disk.
struct MediaView: View {
    let media: Media, whole: Bool
    let toggle: () -> Void
    var body: some View {
        switch media.kind {
        case .picture:
            if let i = NSImage(data: media.data) {
                Button(action: toggle) { Image(nsImage: i).resizable().scaledToFit().frame(maxHeight: whole ? nil : 180).clipShape(RoundedRectangle(cornerRadius: 6)) }
                    .buttonStyle(.plain).accessibilityLabel("The picture that Axon took").help(whole ? "Show it smaller" : "Show it larger")
            }
        case .film: FilmView(data: media.data).frame(height: 260).clipShape(RoundedRectangle(cornerRadius: 6))
        case .sound: EmptyView()
        }
    }
}

struct FilmView: NSViewRepresentable {
    let data: Data
    func makeCoordinator() -> FilmSource { FilmSource(data) }
    func makeNSView(context: Context) -> AVPlayerView {
        let v = AVPlayerView()
        v.controlsStyle = .inline
        v.player = AVPlayer(playerItem: AVPlayerItem(asset: context.coordinator.asset))
        return v
    }
    func updateNSView(_: AVPlayerView, context _: Context) {}
    static func dismantleNSView(_ v: AVPlayerView, coordinator _: FilmSource) { v.player?.pause() }
}

/// Hands a film from memory to the player.
final class FilmSource: NSObject, AVAssetResourceLoaderDelegate {
    private let data: Data
    let asset = AVURLAsset(url: URL(string: "axon-film://film.mp4")!)
    init(_ data: Data) {
        self.data = data
        super.init()
        asset.resourceLoader.setDelegate(self, queue: DispatchQueue(label: "axon.film"))
    }
    func resourceLoader(_: AVAssetResourceLoader, shouldWaitForLoadingOfRequestedResource r: AVAssetResourceLoadingRequest) -> Bool {
        if let i = r.contentInformationRequest { i.contentType = UTType.mpeg4Movie.identifier; i.contentLength = Int64(data.count); i.isByteRangeAccessSupported = true }
        if let d = r.dataRequest {
            let from = min(Int(d.currentOffset), data.count), to = d.requestsAllDataToEndOfResource ? data.count : min(Int(d.requestedOffset) + d.requestedLength, data.count)
            if from < to { d.respond(with: data[from..<to]) }
        }
        r.finishLoading()
        return true
    }
}
