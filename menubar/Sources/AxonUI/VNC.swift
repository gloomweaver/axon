import AppKit
import CommonCrypto
import Network

/// A small VNC viewer for the sandbox's local, password-protected server.
public final class VNCClient {
    public internal(set) var size = CGSize.zero
    public var onFrame: ((CGImage) -> Void)?
    public var onEnd: ((String) -> Void)?
    private let connection: NWConnection
    private let password: String
    private let queue = DispatchQueue(label: "axon.vnc")
    private var pixels = Data()
    private var width = 0, height = 0
    private var ended = false

    /// Accepts vnc://:password@127.0.0.1:port and refuses any other host.
    public init?(url: String) {
        guard let u = URLComponents(string: url), u.scheme == "vnc", u.host == "127.0.0.1", let p = u.port, let port = NWEndpoint.Port(rawValue: UInt16(p)) else { return nil }
        password = u.password ?? ""
        connection = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
    }

    public func start() {
        connection.stateUpdateHandler = { [weak self] s in
            switch s {
            case .ready: self?.handshake()
            case .failed(let e), .waiting(let e): self?.end(e.localizedDescription)
            default: break
            }
        }
        connection.start(queue: queue)
    }
    public func stop() {
        queue.async {
            self.ended = true; self.connection.cancel()
        }
    }

    private func end(_ why: String) {
        guard !ended else { return }
        ended = true
        connection.cancel()
        DispatchQueue.main.async { self.onEnd?(why) }
    }
    private func read(_ n: Int, _ then: @escaping (Data) -> Void) {
        if n == 0 { return then(Data()) }
        connection.receive(minimumIncompleteLength: n, maximumLength: n) { [weak self] d, _, _, e in
            guard let self, !self.ended else { return }
            guard let d, d.count == n else { return self.end(e?.localizedDescription ?? "The sandbox closed the view.") }
            then(Data(d))
        }
    }
    private func write(_ b: [UInt8]) { connection.send(content: Data(b), completion: .contentProcessed { _ in }) }
    private static func u16(_ d: Data, _ i: Int) -> Int { Int(d[i]) << 8 | Int(d[i + 1]) }
    private static func u32(_ d: Data, _ i: Int) -> Int { u16(d, i) << 16 | u16(d, i + 2) }
    private static func be(_ v: Int) -> [UInt8] { [UInt8(v >> 8 & 255), UInt8(v & 255)] }

    private func handshake() {
        read(12) { _ in
            self.write(Array("RFB 003.008\n".utf8))
            self.read(1) { n in
                guard n[0] > 0 else { return self.end("The sandbox refused the view.") }
                self.read(Int(n[0])) { types in
                    if types.contains(2) {
                        self.write([2])
                        self.read(16) { c in
                            self.write(Self.respond(to: c, password: self.password)); self.result()
                        }
                    } else if types.contains(1) {
                        self.write([1]); self.result()
                    } else {
                        self.end("The sandbox uses an unknown sign-in.")
                    }
                }
            }
        }
    }
    private func result() {
        read(4) { r in
            guard Self.u32(r, 0) == 0 else { return self.end("The sandbox refused the view's password.") }
            self.write([1])
            self.read(24) { i in
                self.resize(Self.u16(i, 0), Self.u16(i, 2))
                self.read(Self.u32(i, 20)) { _ in
                    // 32-bit BGRX, then raw pixels plus resize messages.
                    self.write([0, 0, 0, 0, 32, 24, 0, 1, 0, 255, 0, 255, 0, 255, 16, 8, 0, 0, 0, 0])
                    self.write([2, 0, 0, 2, 0, 0, 0, 0, 0xFF, 0xFF, 0xFF, 0x21])
                    self.ask(incremental: false)
                    self.message()
                }
            }
        }
    }
    /// VNC sign-in: DES with every key byte's bits reversed.
    static func respond(to challenge: Data, password: String) -> [UInt8] {
        var key = Array(password.utf8.prefix(8)); key += Array(repeating: 0, count: 8 - key.count)
        key = key.map { b in (0..<8).reduce(UInt8(0)) { $0 | ((b >> $1) & 1) << (7 - $1) } }
        var out = [UInt8](repeating: 0, count: 16), moved = 0
        CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmDES), CCOptions(kCCOptionECBMode), key, 8, nil, Array(challenge), 16, &out, 16, &moved)
        return out
    }
    private func resize(_ w: Int, _ h: Int) {
        guard w > 0, h > 0, w <= 8192, h <= 8192 else { return end("The sandbox reported a bad screen size.") }
        width = w; height = h
        size = CGSize(width: w, height: h)
        pixels = Data(count: w * h * 4)
    }
    private func ask(incremental: Bool) { write([3, incremental ? 1 : 0, 0, 0, 0, 0] + Self.be(width) + Self.be(height)) }

    private func message() {
        read(1) { t in
            switch t[0] {
            case 0: self.read(3) { h in self.rects(Self.u16(h, 1)) }
            case 1: self.read(5) { h in self.read(Self.u16(h, 3) * 6) { _ in self.message() } }
            case 2: self.message()
            case 3: self.read(7) { h in self.read(min(Self.u32(h, 3), 1 << 20)) { _ in self.message() } }
            default: self.end("The sandbox sent an unknown message.")
            }
        }
    }
    private func rects(_ left: Int) {
        guard left > 0 else {
            publish()
            // About 20 frames a second is plenty for watching.
            queue.asyncAfter(deadline: .now() + 0.05) { if !self.ended { self.ask(incremental: true) } }
            return message()
        }
        read(12) { r in
            let x = Self.u16(r, 0), y = Self.u16(r, 2), w = Self.u16(r, 4), h = Self.u16(r, 6)
            let kind = Int32(bitPattern: UInt32(Self.u32(r, 8)))
            if kind == -223 { self.resize(w, h); self.ask(incremental: false); return self.rects(left - 1) }
            guard kind == 0, x + w <= self.width, y + h <= self.height else { return self.end("The sandbox sent a bad picture.") }
            self.read(w * h * 4) { d in
                for row in 0..<h {
                    let to = ((y + row) * self.width + x) * 4
                    self.pixels.replaceSubrange(to..<to + w * 4, with: d[row * w * 4..<(row + 1) * w * 4])
                }
                self.rects(left - 1)
            }
        }
    }
    private func publish() {
        guard let p = CGDataProvider(data: pixels as CFData),
            let i = CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                provider: p, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { return }
        DispatchQueue.main.async { self.onFrame?(i) }
    }

    public func pointer(_ p: CGPoint, buttons: UInt8) {
        queue.async {
            let x = max(0, min(self.width - 1, Int(p.x))), y = max(0, min(self.height - 1, Int(p.y)))
            self.write([5, buttons] + Self.be(x) + Self.be(y))
        }
    }
    public func key(_ sym: UInt32, down: Bool) {
        queue.async { self.write([4, down ? 1 : 0, 0, 0, UInt8(sym >> 24 & 255), UInt8(sym >> 16 & 255), UInt8(sym >> 8 & 255), UInt8(sym & 255)]) }
    }
}

/// Shows the sandbox and passes clicks and keys into it.
public final class PeekView: NSView {
    private let client: VNCClient
    private var held: NSEvent.ModifierFlags = []
    /// The part of the screen to show, from the top left. The whole screen is 0, 0, 1, 1.
    public var part = CGRect(x: 0, y: 0, width: 1, height: 1) {
        didSet {
            // Core Animation counts from the bottom. Without this it would also slide to the new place.
            CATransaction.begin(); CATransaction.setDisableActions(true)
            layer?.contentsRect = CGRect(x: part.minX, y: 1 - part.maxY, width: part.width, height: part.height)
            CATransaction.commit()
        }
    }
    public init(client: VNCClient) {
        self.client = client
        super.init(frame: .zero)
        wantsLayer = true
        layer?.contentsGravity = .resizeAspect
        layer?.backgroundColor = NSColor.black.cgColor
        client.onFrame = { [weak self] in self?.layer?.contents = $0 }
    }
    required init?(coder: NSCoder) { nil }
    public override var acceptsFirstResponder: Bool { true }
    public override func acceptsFirstMouse(for: NSEvent?) -> Bool { true }

    private func send(_ e: NSEvent, _ buttons: UInt8) {
        guard client.size.width > 0 else { return }
        client.pointer(place(convert(e.locationInWindow, from: nil)), buttons: buttons)
    }
    /// The point of the sandbox's screen under a point of this view.
    func place(_ p: CGPoint) -> CGPoint {
        let all = client.size, s = CGSize(width: all.width * part.width, height: all.height * part.height), k = min(bounds.width / s.width, bounds.height / s.height)
        return CGPoint(
            x: all.width * part.minX + (p.x - (bounds.width - s.width * k) / 2) / k, y: all.height * part.minY + (bounds.height - p.y - (bounds.height - s.height * k) / 2) / k)
    }
    public override func mouseDown(with e: NSEvent) { window?.makeFirstResponder(self); send(e, 1) }
    public override func mouseDragged(with e: NSEvent) { send(e, 1) }
    public override func mouseUp(with e: NSEvent) { send(e, 0) }
    public override func rightMouseDown(with e: NSEvent) { send(e, 4) }
    public override func rightMouseUp(with e: NSEvent) { send(e, 0) }
    public override func scrollWheel(with e: NSEvent) {
        guard abs(e.scrollingDeltaY) > 0.5 else { return }
        send(e, e.scrollingDeltaY > 0 ? 8 : 16); send(e, 0)
    }
    static let special: [UInt16: UInt32] = [
        36: 0xFF0D, 48: 0xFF09, 51: 0xFF08, 53: 0xFF1B, 117: 0xFFFF, 123: 0xFF51, 124: 0xFF53, 125: 0xFF54, 126: 0xFF52, 115: 0xFF50, 119: 0xFF57, 116: 0xFF55, 121: 0xFF56,
    ]
    static func symbol(_ code: UInt16, _ chars: String?) -> UInt32? {
        if let s = special[code] { return s }
        guard let u = chars?.unicodeScalars.first else { return nil }
        return u.value < 256 ? u.value : 0x0100_0000 | u.value
    }
    public override func keyDown(with e: NSEvent) { if let s = Self.symbol(e.keyCode, e.characters) { client.key(s, down: true) } }
    public override func keyUp(with e: NSEvent) { if let s = Self.symbol(e.keyCode, e.characters) { client.key(s, down: false) } }
    public override func performKeyEquivalent(with e: NSEvent) -> Bool {
        guard window?.firstResponder === self, e.type == .keyDown, let s = Self.symbol(e.keyCode, e.charactersIgnoringModifiers) else { return false }
        client.key(s, down: true); client.key(s, down: false)
        return true
    }
    public override func flagsChanged(with e: NSEvent) {
        for (flag, sym) in [(NSEvent.ModifierFlags.shift, UInt32(0xFFE1)), (.control, 0xFFE3), (.option, 0xFFE7), (.command, 0xFFE9)] where held.contains(flag) != e.modifierFlags.contains(flag) {
            client.key(sym, down: e.modifierFlags.contains(flag))
        }
        held = e.modifierFlags
    }
}
