import CoreGraphics
import Darwin
import Foundation

/// Finds things in the picture of a window. A small model that was made for this answers in a fraction of the time the main model needs.
/// It runs in llama-server, a program that comes with Ollama, because Ollama itself enlarges small pictures and so gains nothing from them.
/// Without the program or the model files the main model is asked instead.
actor Finder {
    /// What the small model says about one picture: the place in thousandths of its width and height, or that the thing is not there.
    enum Answer: Equatable {
        case at(CGPoint)
        case absent
    }
    typealias Ask = @Sendable (_ what: String, _ png: Data) async throws -> Answer?

    private let quick: Ask, slow: Ask, honest: @Sendable () async -> Bool
    /// The last picture of each window, and what was found in it.
    private var last: [String: (picture: Picture, found: [String: CGPoint])] = [:]

    /// Both may answer nil, which means that they cannot say. The quick one is honest when it says so if a thing is not there. Other models point somewhere anyway.
    init(quick: @escaping Ask, slow: @escaping Ask, honest: @escaping @Sendable () async -> Bool = { true }) { self.quick = quick; self.slow = slow; self.honest = honest }
    init(_ brain: Brain) { self.init(quick: { try await FinderModel.shared.ask($0, $1) }, slow: Self.ask(brain), honest: { await FinderModel.shared.honest() }) }

    /// The place of a thing in thousandths of the window, or nil when it is not there.
    func find(_ what: String, in png: Data, window: String) async throws -> CGPoint? {
        guard let now = Picture(png) else { throw AxonError("The picture of the window could not be read.") }
        let before = last[window], change = before.flatMap { now.changes(since: $0.picture) }
        var found: [String: CGPoint] = [:]
        if let before {
            // Known things keep their place, or move with their pixels when the window scrolls.
            for (k, p) in before.found where k == what || change == nil {
                if change == nil || before.picture.same(as: now, around: p) { found[k] = p } else if let q = now.follow(p, from: before.picture) { found[k] = q }
            }
        }
        last[window] = (now, found)
        var place = found[what]
        // What was just asked for is most often in what just changed.
        if place == nil, before != nil, let part = change.map({ Self.grown($0, in: now) }), part.width * part.height < 0.35 * now.bounds.width * now.bounds.height, await honest() {
            if case .at(let p)? = try await look(quick, what, now, part) { place = p }
        }
        if place == nil {
            // The small model misses things now and then, so the main model has the last word before Axon says that something is not there.
            for ask in [quick, slow] { if case .at(let p)? = try await look(ask, what, now, now.bounds) { place = p; break } }
        }
        last[window]?.found[what] = place
        return place.map { CGPoint(x: $0.x / now.bounds.width * 1000, y: $0.y / now.bounds.height * 1000) }
    }
    private func look(_ ask: Ask, _ what: String, _ p: Picture, _ part: CGRect) async throws -> Answer? {
        guard let png = p.png(part) else { return nil }
        let a: Answer?
        do { a = try await ask(what, png) } catch { try Task.checkCancellation(); return nil }
        guard case .at(let q)? = a else { return a }
        return .at(CGPoint(x: part.minX + q.x / 1000 * part.width, y: part.minY + q.y / 1000 * part.height))
    }
    /// A changed area with a margin, and never so small that nothing around it can be seen.
    static func grown(_ r: CGRect, in p: Picture) -> CGRect {
        r.insetBy(dx: -max(12, (200 - r.width) / 2), dy: -max(12, (120 - r.height) / 2)).integral.intersection(p.bounds)
    }

    /// Reads "[412, 88]". Without two numbers there is no answer, and negative ones mean that the thing is not there.
    static func parse(_ text: String) -> Answer? {
        guard let m = text.match(#"(-?\d+)\s*,\s*(-?\d+)"#), let x = m[1].flatMap(Double.init), let y = m[2].flatMap(Double.init) else { return nil }
        return x < 0 || y < 0 ? .absent : x > 1000 || y > 1000 ? nil : .at(CGPoint(x: x, y: y))
    }
    /// Asks the main model for a box, which it is better at than at points.
    static func ask(_ brain: Brain) -> Ask {
        { what, png in
            let text = try await brain.look(
                png.base64EncodedString(),
                "Find this in the picture: \(what)\nReply only with its box as [left, top, right, bottom] in thousandths of the width and height of the picture, from 0 to 1000. Reply NONE when it is not in the picture."
            )
            guard let m = text.match(#"(\d+)\D+(\d+)\D+(\d+)\D+(\d+)"#) else { return text.has("(?i)none") ? .absent : nil }
            let n = m.dropFirst().compactMap { $0.flatMap(Double.init) }
            guard n.count == 4, n.allSatisfy({ $0 <= 1000 }) else { return nil }
            return .at(CGPoint(x: (n[0] + n[2]) / 2, y: (n[1] + n[3]) / 2))
        }
    }
}

/// The small model, in a process of its own that ends with Axon. It starts when it is first needed and stops after a while without questions.
actor FinderModel {
    static let shared = FinderModel()
    private var helper: Helper?, port = 0, key = "", stop: Task<Void, Never>?, failed = false, saysNo: Bool?
    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 20; c.connectionProxyDictionary = [:]
        return URLSession(configuration: c)
    }()
    private static var program: String? {
        ([Config.finderServer] + ["/Applications/Ollama.app/Contents/Resources/llama-server", "/opt/homebrew/bin/llama-server", "/usr/local/bin/llama-server"]).first { access($0, X_OK) == 0 }
    }
    private static var files: (text: String, eyes: String)? {
        let t = Config.finder.appendingPathComponent("text.gguf").path, e = Config.finder.appendingPathComponent("eyes.gguf").path
        return access(t, R_OK) == 0 && access(e, R_OK) == 0 ? (t, e) : nil
    }

    /// Nil when the model is not installed or does not answer.
    func ask(_ what: String, _ png: Data) async throws -> Finder.Answer? {
        guard try await ready() else { return nil }
        defer { idle() }
        let prompt =
            "<|im_start|>user\n<|vision_start|>\(Self.marker)<|vision_end|>Output the center point of the position corresponding to the instruction: \(what). The output should just be the coordinates of a point, in the format [x,y]. If the described thing is not in the picture, output [-1,-1].<|im_end|>\n<|im_start|>assistant\n["
        let r = try await post(
            "completion", ["prompt": ["prompt_string": prompt, "multimodal_data": [png.base64EncodedString()]] as JSON, "temperature": 0, "n_predict": 14, "stop": ["]"], "cache_prompt": true])
        return (r["content"] as? String).flatMap(Finder.parse)
    }
    /// Whether it says that there is no button in an empty picture.
    func honest() async -> Bool {
        if let saysNo { return saysNo }
        guard
            let c = CGContext(
                data: nil, width: 640, height: 400, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return false }
        c.setFillColor(CGColor(gray: 0.95, alpha: 1)); c.fill(CGRect(x: 0, y: 0, width: 640, height: 400))
        guard let p = c.makeImage().flatMap(Picture.init), let png = p.png(p.bounds), let a = try? await ask("the Save button", png) else { return false }
        saysNo = a == .absent
        return a == .absent
    }
    private static let marker = "<__media__>"

    private func ready() async throws -> Bool {
        if helper != nil { return true }
        guard !failed, let program = Self.program, let files = Self.files else { return false }
        port = Self.freePort(); key = UUID().uuidString
        // The key keeps other programs on this Mac from using it.
        let h = try Helper(
            "/usr/bin/env",
            [
                "LLAMA_MEDIA_MARKER=\(Self.marker)", "LLAMA_API_KEY=\(key)", program, "-m", files.text, "--mmproj", files.eyes, "--host", "127.0.0.1", "--port", "\(port)", "-c", "4096", "-np", "1",
                "-ngl", "99", "--image-min-tokens", "64", "--no-webui",
            ])
        for _ in 0..<200 {
            if let (_, r) = try? await Self.session.data(from: URL(string: "http://127.0.0.1:\(port)/health")!), (r as? HTTPURLResponse)?.statusCode == 200 { helper = h; return true }
            do { try await Task.sleep(for: .milliseconds(100)) } catch { h.stop(); throw error }
        }
        // Trying again for every question would make each one slow.
        h.stop(); failed = true
        return false
    }
    private func post(_ path: String, _ body: JSON) async throws -> JSON {
        var r = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/\(path)")!)
        r.httpMethod = "POST"; r.httpBody = try JSONSerialization.data(withJSONObject: body)
        r.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        r.setValue("application/json", forHTTPHeaderField: "Content-Type") // the server takes large pictures only with this
        do {
            let (d, reply) = try await Self.session.data(for: r)
            guard (reply as? HTTPURLResponse)?.statusCode == 200 else { throw AxonError("The finder did not answer.") }
            return try JSONSerialization.jsonObject(with: d) as? JSON ?? [:]
        } catch let e as URLError {
            if e.code == .cancelled { throw CancellationError() }
            // It crashed or hangs. The next question starts it again.
            helper?.stop(); helper = nil
            throw e
        }
    }
    private func idle() {
        stop?.cancel()
        stop = Task {
            try? await Task.sleep(for: .seconds(15 * 60)); if !Task.isCancelled { self.end() }
        }
    }
    private func end() { helper?.stop(); helper = nil }

    private static func freePort() -> Int {
        let s = socket(AF_INET, SOCK_STREAM, 0); defer { Darwin.close(s) }
        var a = sockaddr_in(); a.sin_family = sa_family_t(AF_INET); a.sin_addr.s_addr = inet_addr("127.0.0.1")
        var n = socklen_t(MemoryLayout<sockaddr_in>.size)
        return withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s, $0, n) == 0 && getsockname(s, $0, &n) == 0 } }
            ? Int(UInt16(bigEndian: a.sin_port)) : 18_391
    }
}
