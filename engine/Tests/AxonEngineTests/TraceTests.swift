import AVFoundation
import AppKit
import AxonDaemonCore
import Foundation
import Testing

@testable import AxonEngine

@MainActor
struct TraceTests {
    final class Switch: @unchecked Sendable { var on = true }
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("axon-traces-\(UUID().uuidString)"), power = Switch()
    var store: TraceStore { TraceStore(folder, isOn: { [power] in power.on }) }

    /// Has a password field with the id 3.
    final class Form: ToolClient {
        var app: JSON = ["name": "Notes", "bundle_id": "com.apple.Notes"], during: () -> Void = {}
        func listTools() async throws -> [Tool] { ["get_ui_tree", "click", "type"].map { Tool(name: $0, description: "", schema: [:]) } }
        func call(_ name: String, _ args: JSON) async throws -> ToolOutput {
            if name != "get_ui_tree" { during() }
            return name == "frontmost_app"
                ? ToolOutput("", structured: app)
                : ToolOutput(
                    name == "get_ui_tree" ? "the screen" : "ok",
                    structured: ["app": app, "elements": [["id": 2, "role": "Button", "label": "Bold"], ["id": 3, "role": "SecureTextField", "label": "Password"]] as [JSON]])
        }
        func close() async {}
    }
    @discardableResult
    func run(_ text: String, _ steps: [Step], _ form: Form = Form()) async throws -> [Trace.Step] {
        let e = Engine(sandbox: FakeSandbox(), linux: FakeSandbox(), brain: Script(steps)) { _, _ in form }
        e.ask = { _ in true }
        e.traces = store
        _ = try await e.run(text)
        await e.traces?.flush()
        return try store.list().first.flatMap { try store.load($0.id) }?.steps ?? []
    }
    func clean() { try? FileManager.default.removeItem(at: folder) }

    @Test func aRequestIsRecordedFromStartToEnd() async throws {
        defer { clean() }
        let s = try await run("make it bold", [.call("get_ui_tree", [:]), .call("click", ["id": 2]), .say("It is bold.")])
        #expect(s.map(\.kind) == [.request, .route, .action, .screen, .action, .screen, .result, .end] || s.map(\.kind) == [.request, .route, .action, .screen, .action, .result, .screen, .end])
        #expect(s.first?.text == "make it bold" && s.last?.title == "Done" && s.last?.text == "It is bold.")
        #expect(s.contains { $0.title == "click Button \"Bold\" in Notes" })
        #expect(try store.list().first?.end?.title == "Done")
        let mode = { (p: String) in try FileManager.default.attributesOfItem(atPath: p)[.posixPermissions] as? Int }
        #expect(try mode(folder.path) == 0o700)
        for f in try FileManager.default.contentsOfDirectory(atPath: folder.path) { #expect(try mode(folder.path + "/" + f) == 0o600) }
    }
    @Test func nothingIsRecordedWhileItIsOff() async throws {
        defer { clean() }
        power.on = false
        try await run("a secret plan", [.call("click", ["id": 2])])
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        // Not even the text of a step is put together.
        power.on = true
        let r = Recorder(store)
        var built = 0
        func text() -> String { built += 1; return "x" }
        Trace.$current.withValue(r) {
            Trace.note(.code, text()); #expect(built == 1)
            power.on = false
            Trace.note(.code, text(), text()); #expect(built == 1)
        }
        Trace.note(.code, text()); #expect(built == 1) // no request
    }
    @Test func switchingItOffDuringARequestThrowsItsRecordAway() async throws {
        defer { clean() }
        let form = Form()
        form.during = { [power] in power.on = false }
        try await run("go", [.call("click", ["id": 2]), .say("later")], form)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        let same = store, r = Recorder(same)
        power.on = true
        r.add(.request, "x", "x", nil)
        power.on = false; _ = r.on; power.on = true // off and on again
        r.finish()
        await same.flush()
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }
    @Test func nothingIsOnTheDiskBeforeTheEnd() async throws {
        defer { clean() }
        let form = Form(), folder = folder
        var early = false
        form.during = { early = early || FileManager.default.fileExists(atPath: folder.path) }
        #expect(try await run("sign in with hunter22", [.call("get_ui_tree", [:]), .call("type", ["id": 3, "text": "hunter22"])], form).count > 4)
        #expect(!early)
    }
    @Test func aTypedPasswordIsTakenOutEverywhere() async throws {
        defer { clean() }
        let word = "h\"unter/2"
        try await run("sign in with \(word)", [.call("get_ui_tree", [:]), .call("type", ["id": 3, "text": word]), .say("Typed \(word).")])
        try await run("the password is swordfish9 and the key sk-abcdefghijklmnop", [.say("ok")])
        for t in try store.list() {
            let all = try #require(try store.load(t.id)).plain
            #expect(all.contains("•••") && !all.contains("unter/2") && !all.contains("unter\\/2") && !all.contains("swordfish9") && !all.contains("sk-abc"))
        }
        for w in ["unter/2", "swordfish9", "sk-abc"] { #expect(try !onDisk(w)) }
    }
    /// Whether any file in the folder contains the text.
    func onDisk(_ text: String) throws -> Bool {
        try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).contains { try Data(contentsOf: $0).range(of: Data(text.utf8)) != nil }
    }
    @Test func aPasswordManagerCoversTheRest() async throws {
        defer { clean() }
        let form = Form()
        form.app = ["name": "1Password", "bundle_id": "com.1password.1password"]
        let s = try await run("go", [.call("get_ui_tree", [:]), .say("It is swordfish.")], form)
        #expect(s.count > 3 && !s.contains { $0.text.contains("the screen") || $0.text.contains("swordfish") })
    }
    func step(_ text: String) -> Trace.Step { .init(kind: .screen, title: "", text: text, at: 0, took: nil) }
    @Test func oldAndLargeOnesGo() throws {
        defer { clean() }
        let s = TraceStore(folder, days: 1, bytes: 250, isOn: { true }), text = String(repeating: "A", count: 100)
        for age in [90_000.0, 3, 2, 1] { try s.save([step(text + "\(Int(age))")], Date(timeIntervalSinceNow: -age)) }
        #expect(try s.list().map(\.steps[0].text) == [text + "1", text + "2"])
        // Without a new request, the old ones go too.
        try TraceStore(folder, days: 1.5 / 86400, isOn: { true }).prune()
        #expect(try s.list().map(\.steps[0].text) == [text + "1"])
        try s.deleteAll()
        #expect(try s.list().isEmpty)
    }
    @Test func whatIsDeletedIsGoneFromTheDisk() throws {
        defer { clean() }
        let s = store
        // Small and large steps, so that pages are shared, split and joined.
        for i in 0..<60 { try s.save((0..<8).map { step("mark-\(i)-\($0)." + String(repeating: "x\($0)", count: [3, 40, 700, 9000][$0 % 4])) }, Date(timeIntervalSinceNow: Double(i))) }
        let ids = try s.list().map(\.id)
        #expect(ids.count == 60)
        #expect(try onDisk("mark-7-3."))
        let size = try Data(contentsOf: s.file).count
        for (n, id) in ids.enumerated() where n % 3 != 0 { try s.delete(id) }
        // The list is newest first.
        for (n, _) in ids.enumerated() { for k in 0..<8 { #expect(try onDisk("mark-\(59 - n)-\(k).") == (n % 3 == 0)) } }
        #expect(try Data(contentsOf: s.file).count < size / 2)
        #expect(try s.load(ids[0])?.steps.count == 8)
        try s.deleteAll()
        #expect(try !onDisk("mark-"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["requests.sqlite"])
    }
    @Test func aDamagedDatabaseCanBeDeleted() throws {
        defer { clean() }
        try store.save([step("x")], Date())
        try Data(repeating: 65, count: 5000).write(to: store.file)
        #expect(throws: Database.Failure.self) { try store.list() }
        try store.deleteAll()
        #expect(try store.list().isEmpty)
        try store.save([step("x")], Date())
        #expect(try store.list().count == 1)
    }
    @Test func severalCanWriteAtOnce() async throws {
        defer { clean() }
        // Each has its own store, like the app and the command line tool.
        try await withThrowingTaskGroup(of: Void.self) { g in
            for i in 0..<20 { g.addTask { [folder] in try TraceStore(folder, isOn: { true }).save([.init(kind: .request, title: "", text: "\(i)", at: 0, took: nil)], Date()) } }
            try await g.waitForAll()
        }
        #expect(try store.list().count == 20)
    }
    /// Two seconds of a tone that slides up.
    let tone: PCM = (0..<32_000).map { Int16(9000 * sin(Double($0) * (0.05 + Double($0) / 400_000))) }

    @Test func aVoiceSurvivesPacking() throws {
        let d = try #require(AAC.encode(tone))
        #expect(d.count < tone.count * 2 / 6)
        let f = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).aac")
        defer { try? FileManager.default.removeItem(at: f) }
        try d.write(to: f)
        let file = try AVAudioFile(forReading: f), b = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 40_000))
        try file.read(into: b)
        let out = (0..<Int(b.frameLength)).map { Double(b.floatChannelData![0][$0]) }, x = tone.map { Double($0) / 32768 }
        func fit(_ late: Int) -> Double {
            var xy = 0.0, xx = 0.0, yy = 0.0
            for i in stride(from: 4000, to: min(x.count, out.count - late) - 4000, by: 7) { xy += x[i] * out[i + late]; xx += x[i] * x[i]; yy += out[i + late] * out[i + late] }
            return xy / (xx * yy).squareRoot()
        }
        #expect(abs(out.count - x.count) < 5000)
        #expect((0..<4000).map(fit).max()! > 0.95) // the codec starts a little late
    }
    @Test func theVoiceIsKeptUnlessAPasswordWasInvolved() async throws {
        defer { clean() }
        func voice(_ text: String, _ steps: [Step]) async throws -> Data? {
            let e = Engine(sandbox: FakeSandbox(), linux: FakeSandbox(), brain: Script(steps)) { _, _ in Form() }
            e.ask = { _ in true }
            e.traces = store
            _ = try await e.run(text, spoken: true, sound: tone)
            await e.traces?.flush()
            return try store.list().first.flatMap { try store.load($0.id) }?.voice
        }
        let kept = try #require(try await voice("make it bold", [.say("ok")])), size = { try Data(contentsOf: store.file).range(of: kept.dropFirst(100).prefix(200)) != nil }
        #expect(abs((AAC.encode(tone)?.count ?? 0) - kept.count) < 50)
        #expect(try size())
        #expect(try await voice("my password is swordfish9", [.say("ok")]) == nil)
        #expect(try await voice("sign in", [.call("get_ui_tree", [:]), .call("type", ["id": 3, "text": "hunter22"]), .say("ok")]) == nil)
        #expect(try store.list().count == 3)
        try store.delete(try #require(try store.list().last?.id))
        #expect(try !size())
        power.on = false
        try await run("quiet", [.say("ok")])
        #expect(try store.list().count == 2)
    }
    /// The real wake word and voice detection on a synthetic voice, with a stand-in for whisper.
    @Test(.enabled(if: ["melspectrogram", "embedding_model", "silero_vad"].allSatisfy { FileManager.default.fileExists(atPath: Config.modelFile("\($0).onnx").path) }))
    func onlyTheRequestItselfIsHeard() async throws {
        defer { clean() }
        let e = Engine(sandbox: FakeSandbox(), linux: FakeSandbox(), brain: Script([.say("ok"), .say("ok"), .say("ok")])) { _, _ in Form() }
        e.traces = store
        let request = try await speak("Axon, open Notes and make a list"), other = try await speak("Lovely weather")
        func listen(_ pcm: PCM) async throws -> Int {
            let before = try store.list().count
            try await e.listen(
                to: AsyncStream { k in
                    for c in chunks(pcm) { k.yield(c) }; k.finish()
                }, chime: false
            ) { $0.count > request.count * 8 / 10 ? "Axon, open Notes" : "Lovely weather" }
            for _ in 0..<20 where try store.list().count == before { try await Task.sleep(for: .milliseconds(25)) }
            return try store.list().count - before
        }
        #expect(try await listen(gap + other + gap + request + gap) == 1)
        let kept = try #require(try store.load(store.list()[0].id)?.voice), seconds = try AVAudioPlayer(data: kept, fileTypeHint: "public.aac-audio").duration
        // With the pause that ends it and a little before the name, but not the sentence before.
        #expect(abs(seconds - Double(request.count) / 16_000) < 1.5)
        print("TRACE voice \(kept.count) bytes for \(seconds) s, the request alone \(Double(request.count) / 16_000) s")
        e.deaf = true
        #expect(try await listen(request + gap) == 0)
        e.deaf = false; power.on = false
        #expect(try await listen(request + gap) == 0)
    }
    @Test func steeringMessagesAreRecordedInOrder() async throws {
        defer { clean() }
        let form = Form()
        let e = Engine(sandbox: FakeSandbox(), linux: FakeSandbox(), brain: Script([.call("get_ui_tree", [:]), .call("click", ["id": 2]), .say("Done.")])) { _, _ in form }
        e.ask = { _ in true }
        e.traces = store
        var steered = false
        form.during = {
            guard !steered else { return }
            steered = true
            Task { @MainActor in e.steer("focus on the corners first") }
        }
        _ = try await e.run("solve the puzzle")
        await e.traces?.flush()
        let steps = try store.list().first.flatMap { try store.load($0.id) }?.steps ?? []
        #expect(steps.first?.kind == .request && steps.first?.text == "solve the puzzle")
        let followUps = steps.filter { $0.kind == .request && $0.title == "Follow-up" }
        #expect(followUps.map(\.text) == ["focus on the corners first"])
    }
    @Test func recordingCostsNextToNothing() async throws {
        defer { clean() }
        let same = store, r = Recorder(same), tree = String(repeating: "[1] Button \"Save\"\n", count: 1000),
            t = ContinuousClock().measure { Trace.$current.withValue(r) { for _ in 0..<50 { Trace.note(.screen, "Notes", tree) } } }
        try await Task.sleep(for: .seconds(1)) // a real request takes seconds between two screens
        let w = await ContinuousClock().measure {
            r.finish()
            await same.flush()
        }
        print("TRACE \(t / 50) for each step, \(w) at the end")
        #expect(t / 50 < .milliseconds(5))
    }
}

/// Pictures and films of a request.
@MainActor
struct PictureTests {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("axon-pictures-\(UUID().uuidString)")
    func clean() { try? FileManager.default.removeItem(at: folder) }

    /// One request, with what `body` records in it.
    func record(_ body: (AxonEngine.Recorder) async throws -> Void) async throws -> Trace {
        let s = TraceStore(folder, isOn: { true }), r = AxonEngine.Recorder(s)
        r.add(.request, "Typed", "look", nil)
        try await Trace.$current.withValue(r) { try await body(r) }
        r.finish()
        await s.flush()
        let id = try #require(try s.list().first?.id)
        return try #require(try s.load(id))
    }
    /// A plain picture as RGBA.
    func plain(_ w: Int, _ h: Int, _ c: [UInt8]) -> Data { Data((0..<w * h).flatMap { _ in c }) }
    func png(_ w: Int, _ h: Int, _ c: [UInt8]) throws -> String {
        let p = try #require(CGDataProvider(data: plain(w, h, c) as CFData))
        let i = CGImage(
            width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: .init(rawValue: CGImageAlphaInfo.last.rawValue),
            provider: p,
            decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        let image = try #require(i), data = try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        return data.base64EncodedString()
    }
    /// The same packing as the daemon's.
    func runs(_ parts: [(count: Int, color: [UInt8])]) -> String {
        var d = Data()
        for p in parts { withUnsafeBytes(of: UInt32(p.count)) { d += $0 }; d += p.color }
        return d.base64EncodedString()
    }
    let red: [UInt8] = [255, 0, 0, 255], blue: [UInt8] = [0, 0, 255, 255]

    @Test func aPictureStaysWithItsStep() async throws {
        defer { clean() }
        let p = try png(200, 100, red)
        let t = try await record { r in
            Trace.note(.model, "looking", "a red window", picture: p)
            Trace.screen(hasPassword: true)
            Trace.note(.model, "looking", "a password field", picture: p)
            Trace.note(.model, "thinking", "no picture here")
            Trace.screen(hasPassword: false)
            Trace.note(.model, "looking", "red again", picture: p)
            r.cover()
            Trace.note(.model, "looking", "a vault", picture: p)
        }
        #expect(t.media.keys.sorted() == [1, 4] && t.media[1]?.kind == .picture)
        #expect(NSBitmapImageRep(data: try #require(t.media[1]?.data))?.pixelsWide == 200)
        #expect(t.steps.map { $0.text.contains("The picture is not kept") } == [false, false, true, false, false, true])
    }
    @Test func aTypedPasswordTakesAllPicturesAway() async throws {
        defer { clean() }
        let p = try png(200, 100, red)
        let t = try await record { _ in
            Trace.note(.model, "looking", "one", picture: p)
            Trace.frame(plain(200, 100, red).base64EncodedString(), .rgba, box: CGRect(x: 0, y: 0, width: 200, height: 100), area: CGSize(width: 200, height: 100), time: 1)
            Trace.secret("hunter22")
            Trace.note(.model, "looking", "two", picture: p)
            Trace.frame(plain(200, 100, red).base64EncodedString(), .rgba, box: CGRect(x: 0, y: 0, width: 200, height: 100), area: CGSize(width: 200, height: 100), time: 2)
        }
        #expect(t.media.isEmpty && t.steps.count == 4)
    }
    @Test func aStreamBecomesAFilm() async throws {
        defer { clean() }
        let area = CGSize(width: 201, height: 150), whole = CGRect(origin: .zero, size: area)
        let t = try await record { _ in
            Trace.frame(plain(201, 150, red).base64EncodedString(), .rgba, box: whole, area: area, time: 100)
            // Only a part changes, once packed and once broken.
            Trace.frame(runs([(100 * 50, blue)]), .runs, box: CGRect(x: 20, y: 80, width: 100, height: 50), area: area, time: 100.5)
            Trace.frame(runs([(9, blue)]), .runs, box: CGRect(x: 0, y: 0, width: 100, height: 50), area: area, time: 100.6)
            // What changes after a missing one cannot be drawn, until a whole one comes.
            Trace.frame(runs([(100 * 50, blue)]), .runs, box: CGRect(x: 0, y: 0, width: 100, height: 50), area: area, time: 100.7)
            Trace.frame(runs([(201 * 150, blue)]), .runs, box: whole, area: area, time: 101)
            Trace.screen(hasPassword: true)
            Trace.frame(plain(201, 150, red).base64EncodedString(), .rgba, box: whole, area: area, time: 101.5)
            Trace.frame(plain(201, 150, red).base64EncodedString(), .rgba, box: CGRect(x: 100, y: 100, width: 201, height: 150), area: area, time: 101.6)
        }
        #expect(t.steps.count == 2 && t.steps[1].text.hasPrefix("3 pictures in 1.0 s\n2 were left out") && t.steps[1].text.contains("2 were left out, because of a password"), "\(t.steps[1].text)")
        let m = try #require(t.media[1])
        #expect(m.kind == .film)
        let f = folder.appendingPathComponent("film.mp4")
        try m.data.write(to: f)
        let g = AVAssetImageGenerator(asset: AVURLAsset(url: f))
        g.requestedTimeToleranceBefore = .zero; g.requestedTimeToleranceAfter = .zero
        func color(_ time: Double, _ x: Int, _ y: Int) async throws -> String {
            let i = try await g.image(at: CMTime(seconds: time, preferredTimescale: 600)).image, c = try #require(NSBitmapImageRep(cgImage: i).colorAt(x: x, y: y))
            return c.redComponent > 0.7 && c.blueComponent < 0.3 ? "red" : c.blueComponent > 0.7 && c.redComponent < 0.3 ? "blue" : "\(c)"
        }
        #expect(try await color(0.2, 60, 100) == "red")
        #expect(try await color(0.7, 60, 100) == "blue")
        #expect(try await color(0.7, 60, 40) == "red")
        #expect(try await color(0.7, 150, 100) == "red")
        #expect(try await color(1.05, 60, 40) == "blue")
    }
    @Test func aBrokenFrameIsRefused() {
        #expect(Movie.unpack(Data([1, 0, 0]), 4) == nil)
        #expect(Movie.unpack(Data([255, 255, 255, 255, 1, 1, 1, 1]), 4) == nil)
        #expect(Movie.unpack(Data([0, 0, 0, 0, 1, 1, 1, 1]), 4) == nil)
        #expect(Movie.unpack(Data([4, 0, 0, 0, 1, 2, 3, 4]), 4) == Data([1, 2, 3, 4, 1, 2, 3, 4, 1, 2, 3, 4, 1, 2, 3, 4]))
        #expect(Movie.unpack(Data([1, 0, 0, 128, 1, 2, 3, 4, 1, 0, 0, 0, 9, 9, 9, 9]), 2) == Data([1, 2, 3, 4, 9, 9, 9, 9]))
    }
    /// Window-sized pictures, faster than any program has asked for them so far.
    @Test func aStreamDoesNotSlowTheProgramDown() async throws {
        defer { clean() }
        let w = 1264, h = 789, area = CGSize(width: w, height: h), whole = CGRect(origin: .zero, size: area)
        let pictures = (0..<4).map { k in plain(w, h, [UInt8(k * 60), 90, 200, 255]).base64EncodedString() }
        var slowest = Duration.zero
        let t = try await record { _ in
            for i in 0..<60 {
                slowest = max(slowest, ContinuousClock().measure { Trace.frame(pictures[i % 4], .rgba, box: whole, area: area, time: Double(i) / 25) })
                try await Task.sleep(for: .milliseconds(40))
            }
        }
        print("TRACE slowest frame \(slowest), \(t.steps[1].text), \(t.media[1]?.data.count ?? 0) bytes")
        #expect(slowest < .milliseconds(5))
        // Far too much at once: some are left out, and memory stays bounded.
        let much = try await record { _ in for i in 0..<60 { Trace.frame(pictures[i % 4], .rgba, box: whole, area: area, time: Double(i)) } }
        #expect(much.steps[1].text.contains("came too fast"))
        print("TRACE at once: \(much.steps[1].text)")
    }
}
