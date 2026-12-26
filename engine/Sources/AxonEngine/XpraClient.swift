import CoreGraphics
import Foundation
import ImageIO

/// What the Linux desktop asks of whoever shows its windows. Coordinates are pixels of the Linux screen.
@MainActor
public protocol XpraWindows: AnyObject {
    /// Return where the window goes, or nil to leave it.
    func open(_ id: Int, _ frame: CGRect, _ info: [String: Any], popup: Bool) -> CGRect?
    func update(_ id: Int, _ info: [String: Any])
    func draw(_ id: Int, _ picture: CGImage, _ at: CGRect)
    func move(_ id: Int, _ frame: CGRect)
    func resize(_ id: Int, _ size: CGSize)
    func raise(_ id: Int)
    /// A drag that began inside the window: 8 moves it, 0 to 7 resize it clockwise from the top left corner.
    func drag(_ id: Int, _ direction: Int)
    func close(_ id: Int)
    func copied(_ text: String)
    func ended(_ why: String)
}

/// Speaks the Xpra protocol over the pipes of a helper program. Without windows to show it still keeps
/// every Linux window mapped, because hidden windows have no picture for the agent to look at.
public final class XpraClient: @unchecked Sendable {
    private let queue = DispatchQueue(label: "axon.xpra")
    private let process = Process(), input = Pipe(), output = Pipe()
    private weak var windows: XpraWindows?
    private var buffer = Data(), chunks: [Int: Data] = [:]
    private var ready: CheckedContinuation<Void, Error>?
    private var ended = false, sequence = 0, clip = "", mapped: Set<Int> = []
    public var hasWindows: Bool { queue.sync { !mapped.isEmpty } }
    private static let textTypes = ["UTF8_STRING", "text/plain;charset=utf-8", "text/plain", "STRING", "TEXT"]

    /// screen is the size of the Linux desktop in pixels.
    public init(program: String, args: [String], screen: CGSize, windows: XpraWindows?, connected: @escaping @MainActor (XpraClient) -> Void = { _ in }) async throws {
        self.windows = windows
        await connected(self) // before the first window arrives
        process.executableURL = URL(fileURLWithPath: try Programs.path(program))
        process.arguments = args
        process.standardInput = input; process.standardOutput = output; process.standardError = FileHandle.nullDevice
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        output.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil }
            self?.queue.async { d.isEmpty ? self?.end("The Linux desktop closed the connection.") : self?.received(d) }
        }
        try process.run()
        try await withCheckedThrowingContinuation { c in
            queue.async {
                self.ready = c
                self.send("hello", Self.hello(screen))
                self.queue.asyncAfter(deadline: .now() + 15) { if self.ready != nil { self.end("The Linux desktop did not answer.") } }
            }
        }
    }
    deinit { process.terminate() }
    public func stop() {
        queue.async {
            self.windows = nil; self.end("Closed.")
        }
    }

    private static func hello(_ screen: CGSize) -> [String: Any] {
        let size = [Int(screen.width), Int(screen.height)]
        return [
            "version": "7.0", "protocol-version": [7, 0], "uuid": UUID().uuidString, "client_type": "axon", "ui_client": true, "steal": true, "share": false,
            "rencodeplus": true, "encoders": ["rencodeplus"], "window": ["enabled": true, "raise": true, "resize-counter": true] as [String: Any],
            "encoding": [
                "options": ["rgb32", "rgb24", "png", "jpeg", "webp"], "core": ["rgb32", "rgb24", "png", "jpeg", "webp"], "rgb_formats": ["BGRA", "BGRX", "RGBA", "RGBX", "RGB"],
                "setting": "auto", "transparency": true, "min-quality": 80, "min-speed": 60,
            ] as [String: Any],
            "metadata.supported": [
                "title", "has-alpha", "override-redirect", "decorations", "size-constraints", "class-instance", "transient-for", "window-type", "modal", "maximized", "fullscreen", "iconic", "pid",
            ],
            "keyboard": ["enabled": true] as [String: Any], "keymap": ["layout": "us"] as [String: Any],
            "pointer": ["enabled": true] as [String: Any],
            "clipboard": ["enabled": true, "selections": ["CLIPBOARD"], "greedy": true, "want_targets": true, "preferred-targets": textTypes] as [String: Any],
            "desktop_size": size, "display": ["desktop_size": size, "screen_sizes": [size], "resize-events": true] as [String: Any],
        ]
    }

    // Input. All of it may be called from any thread.
    public func focus(_ id: Int) { post("window-focus", id, [Any]()) }
    public func requestClose(_ id: Int) { post("window-close", id) }
    /// The state holds what changed: whether the window is maximized, fullscreen or iconified.
    public func configure(_ id: Int, _ f: CGRect, _ state: [String: Bool] = [:]) { post("window-configure", id, ["geometry": Self.ints(f), "state": state] as [String: Any]) }
    public func pointer(_ id: Int, at p: CGPoint, in local: CGPoint) { post("pointer-motion", -1, 0, id, [Int(p.x), Int(p.y)], place(local)) }
    public func button(_ id: Int, _ n: Int, down: Bool, at p: CGPoint, in local: CGPoint, modifiers: [String]) {
        post("pointer-button", -1, 0, id, n, down, [Int(p.x), Int(p.y)], place(local).merging(["modifiers": modifiers]) { $1 })
    }
    /// Distance is in wheel clicks. Buttons 4 to 7 are up, down, left and right.
    public func wheel(_ id: Int, _ button: Int, _ distance: Double, at p: CGPoint, in local: CGPoint, modifiers: [String]) {
        post("pointer-wheel", id, button, Int(distance * 1000), [Int(p.x), Int(p.y)], modifiers, [Any](), place(local))
    }
    /// The name is an X11 keysym such as Return, a or U0444.
    public func key(_ id: Int, _ name: String, code: Int, down: Bool, modifiers: [String], text: String) {
        post("keyboard-event", id, name, down, ["modifiers": modifiers, "keyval": 0, "string": text, "keycode": code, "group": 0] as [String: Any])
    }
    /// Offers this text to Linux apps.
    public func copy(_ text: String) {
        queue.async {
            guard text != self.clip else { return }
            self.clip = text
            let item: [Any] = ["UTF8_STRING", 8, "bytes", Data(text.utf8)]
            self.send(
                "clipboard-data", "CLIPBOARD",
                [
                    "claim": true, "greedy": true, "origin": UUID().uuidString, "targets": Self.textTypes,
                    "data": ["UTF8_STRING": item, "text/plain;charset=utf-8": item] as [String: Any],
                ] as [String: Any])
        }
    }
    private func place(_ p: CGPoint) -> [String: Any] { ["window-position": [Int(p.x), Int(p.y)]] }
    private static func ints(_ f: CGRect) -> [Int] { [Int(f.minX), Int(f.minY), Int(f.width), Int(f.height)] }
    private func post(_ packet: Any...) { queue.async { self.write(packet) } }
    private func send(_ packet: Any...) { write(packet) }

    /// The header is "P", flags, compression level, chunk index, and the size as 32 bits.
    private func write(_ packet: [Any]) {
        guard !ended, let body = try? Rencode.encode(packet) else { return }
        var d = Data([0x50, 0x10, 0, 0]); withUnsafeBytes(of: UInt32(body.count).bigEndian) { d.append(contentsOf: $0) }
        do { try input.fileHandleForWriting.write(contentsOf: d + body) } catch { end("The Linux desktop closed the connection.") }
    }
    private func end(_ why: String) {
        guard !ended else { return }
        ended = true; mapped = []
        output.fileHandleForReading.readabilityHandler = nil
        try? input.fileHandleForWriting.close()
        process.terminate()
        ready?.resume(throwing: AxonError(why)); ready = nil
        ui { $0.ended(why) }
    }
    private func ui(_ f: @escaping @MainActor (XpraWindows) -> Void) {
        guard let w = windows else { return }
        DispatchQueue.main.async { MainActor.assumeIsolated { f(w) } }
    }

    private func received(_ d: Data) {
        buffer.append(d)
        var at = buffer.startIndex
        while !ended, buffer.endIndex - at >= 8 {
            let h = [UInt8](buffer[at..<at + 8]), size = h[4...].reduce(0) { $0 << 8 | Int($1) }
            guard h[0] == 0x50, size <= 256 << 20 else { return end("The Linux desktop sent something that is not a packet.") }
            guard buffer.endIndex - at >= 8 + size else { break }
            let body = Data(buffer[at + 8..<at + 8 + size])
            at += 8 + size
            guard h[2] == 0 else { return end("The Linux desktop sent a compressed packet.") }
            if h[3] > 0 { chunks[Int(h[3])] = body; continue } // a large item of the packet that follows
            guard h[1] & 0x10 != 0, var p = try? Rencode.decode(body) as? [Any] else { return end("The Linux desktop sent a packet Axon cannot read.") }
            for (i, c) in chunks where i < p.count { p[i] = c }
            chunks = [:]
            handle(p)
        }
        buffer = at == buffer.endIndex ? Data() : Data(buffer[at...])
    }

    private func handle(_ p: [Any]) {
        func int(_ i: Int) -> Int { i < p.count ? p[i] as? Int ?? Int(p[i] as? Double ?? 0) : 0 }
        func text(_ i: Int) -> String { i < p.count ? p[i] as? String ?? "" : "" }
        func dict(_ i: Int) -> [String: Any] { i < p.count ? p[i] as? [String: Any] ?? [:] : [:] }
        func rect(_ i: Int) -> CGRect { CGRect(x: int(i), y: int(i + 1), width: int(i + 2), height: int(i + 3)) }
        let id = int(1)
        switch text(0) {
        case "hello": ready?.resume(); ready = nil
        case "ping": send("ping-echo", id, 0, 0, 0, -1, text(3))
        case "connection-close", "disconnect": end("The Linux desktop closed the connection: \(text(1))")
        case "window-create", "new-window", "new-override-redirect":
            let info = dict(6), frame = rect(2), popup = info["override-redirect"] as? Bool ?? (text(0) == "new-override-redirect")
            if !popup { mapped.insert(id) }
            let map = { (f: CGRect) in if !popup { self.post("window-map", id, Int(f.minX), Int(f.minY), Int(f.width), Int(f.height), [String: Any](), [String: Any]()) } }
            if windows == nil { map(frame) } else { ui { map($0.open(id, frame, info, popup: popup) ?? frame) } }
        case "window-metadata": let m = dict(2); ui { $0.update(id, m) }
        case "window-move-resize", "configure-override-redirect": let f = rect(2); ui { $0.move(id, f) }
        case "window-resized": let s = CGSize(width: int(2), height: int(3)); ui { $0.resize(id, s) }
        case "window-raise", "raise-window": ui { $0.raise(id) }
        case "window-initiate-moveresize", "initiate-moveresize": let d = int(4); ui { $0.drag(id, d) }
        case "window-destroy", "lost-window": mapped.remove(id); ui { $0.close(id) }
        case "window-draw", "draw":
            let start = DispatchTime.now().uptimeNanoseconds, f = rect(2), o = dict(10)
            let picture = windows == nil || p.count < 10 ? nil : Self.picture(text(6), p[7] as? Data ?? Data(), Int(f.width), Int(f.height), int(9), o)
            if let picture { ui { $0.draw(id, picture, f) } }
            let took = picture == nil && windows != nil ? -1 : Int(DispatchTime.now().uptimeNanoseconds - start) / 1000
            send("window-draw-ack", int(8), id, int(4), int(5), max(took, -1), "")
        case "clipboard-data": clipboard(dict(2))
        case "clipboard-request":
            if Self.textTypes.contains(text(3)), !clip.isEmpty {
                send("clipboard-contents", id, text(2), text(3), 8, "bytes", Data(clip.utf8), 0)
            } else {
                send("clipboard-contents-none", id, text(2))
            }
        case "clipboard-contents":
            // The answer to the request below.
            if let d = p.count > 6 ? p[6] as? Data : nil { copied(String(decoding: d, as: UTF8.self)) }
        default: break
        }
    }
    private func clipboard(_ o: [String: Any]) {
        let data = o["data"] as? [String: Any] ?? [:]
        for t in Self.textTypes { if let item = data[t] as? [Any], item.count > 3, let d = item[3] as? Data { return copied(String(decoding: d, as: UTF8.self)) } }
        let offered = (o["targets"] as? [Any])?.compactMap { $0 as? String } ?? []
        if let t = Self.textTypes.first(where: offered.contains) {
            sequence += 1
            send("clipboard-request", sequence, "CLIPBOARD", t)
        }
    }
    private func copied(_ text: String) {
        guard !text.isEmpty, text != clip else { return }
        clip = text
        ui { $0.copied(text) }
    }

    /// Turns one update into a picture: raw pixels, or a PNG, JPEG or WebP file.
    static func picture(_ coding: String, _ data: Data, _ w: Int, _ h: Int, _ stride: Int, _ o: [String: Any]) -> CGImage? {
        guard coding.hasPrefix("rgb") else {
            return CGImageSourceCreateWithData(data as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
        }
        let format = o["rgb_format"] as? String ?? (coding == "rgb24" ? "RGB" : "BGRX")
        let layouts: [String: (Int, CGBitmapInfo)] = [
            "RGB": (3, []), "BGRX": (4, [.byteOrder32Little, CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue)]),
            "BGRA": (4, [.byteOrder32Little, CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue)]),
            "RGBX": (4, CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue)), "RGBA": (4, CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)),
        ]
        guard let (size, info) = layouts[format], w > 0, h > 0, stride >= w * size, data.count >= stride * (h - 1) + w * size, let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(
            width: w, height: h, bitsPerComponent: 8, bitsPerPixel: size * 8, bytesPerRow: stride, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info,
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}
