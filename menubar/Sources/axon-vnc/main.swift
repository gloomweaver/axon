// axon-vnc URL STEP...   where STEP is: wait MS | shot FILE | click X Y | rightclick X Y | doubleclick X Y | move X Y | drag X Y X Y | keys TEXT | chord cmd+shift+escape | peekclick X Y | peekkeys TEXT
// peekpart X Y W H shows only that part of the screen (0 to 1) and peekshot FILE saves what the view shows.
// record FILE starts a 15 frames per second video that ends with the last step. It needs ffmpeg.
// The peek steps go through the Peek window's own view, in a window that is never shown.
import AppKit
import AxonUI
import ImageIO
import UniformTypeIdentifiers

var steps = Array(CommandLine.arguments.dropFirst(2))
guard CommandLine.arguments.count > 2, let client = VNCClient(url: CommandLine.arguments[1]) else { fputs("usage: axon-vnc URL STEP...\n", stderr); exit(2) }
var frame: CGImage?
client.onFrame = { frame = $0 }
client.onEnd = {
    fputs("\($0)\n", stderr); exit(1)
}
client.start()
func pause(_ s: Double) { RunLoop.main.run(until: Date(timeIntervalSinceNow: s)) }
let end = Date(timeIntervalSinceNow: 15)
while frame == nil, Date() < end { pause(0.02) }
guard frame != nil else { fputs("no picture\n", stderr); exit(1) }

let peek: (NSWindow, PeekView) = {
    let v = PeekView(client: client), w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 350), styleMask: [.borderless], backing: .buffered, defer: false)
    w.contentView = v
    // The view took over the frames. Keep them for the pictures too.
    let show = client.onFrame
    client.onFrame = {
        frame = $0; show?($0)
    }
    return (w, v)
}()
// The VM reads Alt as Command and Meta as Option.
let names: [String: UInt32] = ["cmd": 0xFFE9, "option": 0xFFE7, "shift": 0xFFE1, "ctrl": 0xFFE3, "escape": 0xFF1B, "return": 0xFF0D, "space": 0x20, "delete": 0xFF08, "left": 0xFF51, "up": 0xFF52, "right": 0xFF53, "down": 0xFF54]
var recorder: (process: Process, pipe: Pipe, timer: Timer)?
func record(_ path: String) throws {
    let w = 1440, h = 900, p = Process(), pipe = Pipe()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    p.arguments = "ffmpeg -y -loglevel error -f rawvideo -pix_fmt bgra -s \(w)x\(h) -r 15 -i - -c:v libx264 -crf 16 -pix_fmt yuv420p".components(separatedBy: " ") + [path]
    p.standardInput = pipe
    try p.run()
    let c = CGContext(
        data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)!
    c.interpolationQuality = .high
    let timer = Timer(timeInterval: 1 / 15, repeats: true) { _ in
        c.draw(frame!, in: CGRect(x: 0, y: 0, width: w, height: h))
        pipe.fileHandleForWriting.write(Data(bytes: c.data!, count: w * h * 4))
    }
    RunLoop.main.add(timer, forMode: .common)
    recorder = (p, pipe, timer)
}
func next() -> String { guard !steps.isEmpty else { fputs("missing argument\n", stderr); exit(2) }; return steps.removeFirst() }
while !steps.isEmpty {
    switch next() {
    case "wait": pause(Double(next())! / 1000)
    case "move": client.pointer(CGPoint(x: Double(next())!, y: Double(next())!), buttons: 0); pause(0.1)
    case "click":
        let p = CGPoint(x: Double(next())!, y: Double(next())!)
        for b: UInt8 in [0, 1, 0] { client.pointer(p, buttons: b); pause(0.08) }
    case "rightclick":
        let p = CGPoint(x: Double(next())!, y: Double(next())!)
        for b: UInt8 in [0, 4, 0] { client.pointer(p, buttons: b); pause(0.08) }
    case "doubleclick":
        let p = CGPoint(x: Double(next())!, y: Double(next())!)
        client.pointer(p, buttons: 0); pause(0.1)
        for b: UInt8 in [1, 0, 1, 0] { client.pointer(p, buttons: b); pause(0.05) }
    case "drag":
        let a = CGPoint(x: Double(next())!, y: Double(next())!), b = CGPoint(x: Double(next())!, y: Double(next())!)
        client.pointer(a, buttons: 0); pause(0.1)
        client.pointer(a, buttons: 1); pause(0.1)
        for i in 1...20 { let t = Double(i) / 20; client.pointer(CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t), buttons: 1); pause(0.03) }
        client.pointer(b, buttons: 0); pause(0.1)
    case "peekclick":
        let (w, v) = peek, s = client.size, x = Double(next())!, y = Double(next())!
        let at = NSPoint(x: x / s.width * v.bounds.width, y: (1 - y / s.height) * v.bounds.height)
        for t: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
            let e = NSEvent.mouseEvent(with: t, location: at, modifierFlags: [], timestamp: 0, windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            t == .leftMouseDown ? v.mouseDown(with: e) : v.mouseUp(with: e); pause(0.08)
        }
    case "peekkeys":
        for c in next() {
            for t: NSEvent.EventType in [.keyDown, .keyUp] {
                let e = NSEvent.keyEvent(
                    with: t, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: peek.0.windowNumber, context: nil, characters: String(c), charactersIgnoringModifiers: String(c),
                    isARepeat: false, keyCode: 200)!
                t == .keyDown ? peek.1.keyDown(with: e) : peek.1.keyUp(with: e); pause(0.03)
            }
        }
    case "peekpart": (peek.1).part = CGRect(x: Double(next())!, y: Double(next())!, width: Double(next())!, height: Double(next())!)
    case "peekshot":
        let v = peek.1,
            r = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 1120, pixelsHigh: 700, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0,
                bitsPerPixel: 0)!
        pause(0.3)
        let g = NSGraphicsContext(bitmapImageRep: r)!.cgContext
        g.scaleBy(x: 2, y: 2); v.layer!.render(in: g)
        try r.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: next()))
    case "keys": for c in next().unicodeScalars { client.key(c.value, down: true); client.key(c.value, down: false); pause(0.03) }
    case "chord":
        let ks = next().split(separator: "+").map { names[String($0)] ?? $0.unicodeScalars.first!.value }
        for k in ks { client.key(k, down: true); pause(0.04) }
        for k in ks.reversed() { client.key(k, down: false); pause(0.04) }
    case "shot":
        pause(0.15)
        let d = CGImageDestinationCreateWithURL(URL(fileURLWithPath: next()) as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(d, frame!, nil); CGImageDestinationFinalize(d)
    case "record": try record(next())
    case let s: fputs("unknown step \(s)\n", stderr); exit(2)
    }
}
pause(0.1)
if let r = recorder {
    r.timer.invalidate()
    try? r.pipe.fileHandleForWriting.close()
    r.process.waitUntilExit()
}
