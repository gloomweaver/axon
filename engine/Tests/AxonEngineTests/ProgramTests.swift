import CoreGraphics
import Foundation
import ImageIO
import Testing

@testable import AxonEngine

@MainActor
struct ProgramTests {
    func run(_ code: String, _ limits: ProgramRun.Limits = .init(), answer: @escaping ProgramRun.Answer = { _, _ in [:] }) async throws -> ProgramRun.Result { try await ProgramRun.run(code, goal: "g", limits: limits, answer: answer) }

    @Test func aProgramComputesLogsAndReturns() async throws {
        let r = try await run("log('hi', [1, 2]); console.log(goal); return { sum: 3 }")
        #expect(r.log == "hi [1,2]\ng\n" && r.value == #"{"sum":3}"# && r.error == nil)
        #expect(try await run("let a = 1\nnothing()").error?.contains("line 2") == true)
        #expect(try await run("let a = 1\n\nclick(a, null)").error == "Error: click(1, null): a position is missing or not a number")
        #expect(try await run("const goalText = 1, log2 = 2; const find = find('x'); log(find.x); let screen; screen = 3; log(screen)") { n, _ in n == "find" ? ["box": ["x": 7]] : [:] }.log == "7\n3\n")
        #expect(try await run("return { width: 2, data: new Uint8Array(9e6) }").value == #"{"width":2,"data":"9000000 numbers"}"#)
        // Models often forget to await their own function.
        #expect(try await run("async function f() { for (let i = 0; i < 3; i++) { await sleep(5); log(i); } } f();").log == "0\n1\n2\n")
        #expect(try await run("async function f() { await sleep(5); boom(); } f();").error?.contains("boom") == true)
        #expect(try await run("await new Promise(r => setTimeout(r, 20)); return 'later'").value == "later")
        #expect(try await run("log(1); const log = async () => 2;").error?.contains("Give the variable another name") == true)
        #expect(try await run("let = ").error?.contains("SyntaxError") == true)
    }
    @Test func aProgramReachesNoFilesNetworkOrPrograms() async throws {
        let secret = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".axon-program-test-\(UUID().uuidString)")
        try Data("secret".utf8).write(to: secret)
        defer { try? FileManager.default.removeItem(at: secret) }
        // The sandbox itself, without the functions that the prelude takes away.
        for (what, code) in [
            ("read", "print(readFile('\(secret.path)'))"), ("list", "load('\(secret.path)')"), ("write", "writeFile('\(secret.path)', 'x'); print('secret')"),
            ("hosts", "print(readFile('/etc/hosts') ? 'secret' : '')"),
        ] {
            let r = try await Programs.run("/usr/bin/sandbox-exec", ["-p", ProgramRun.sandbox, ProgramRun.jsc, "-e", "print('ran'); \(code)"])
            #expect(r.stdout.hasPrefix("ran"), "\(what): \(r.stderr)")
            #expect(!r.stdout.contains("secret"), "\(what)")
        }
        #expect(try String(contentsOf: secret, encoding: .utf8) == "secret")
        for p in [["/bin/ls", "/"], ["/usr/bin/curl", "-m", "2", "http://127.0.0.1:11434"]] {
            let r = try await Programs.run("/usr/bin/sandbox-exec", ["-p", ProgramRun.sandbox] + p)
            #expect(r.code != 0 && r.stdout.isEmpty)
        }
        #expect(try await run("return [typeof readFile, typeof load, typeof print, typeof fetch].join()").value == "undefined,undefined,undefined,undefined")
    }
    @Test func aProgramThatHangsOrEatsMemoryIsStopped() async throws {
        #expect(try await run("for (;;) {}", .init(seconds: 0.5)).error?.contains("seconds") == true)
        #expect(try await run("const a = []; for (;;) a.push(new Uint8Array(1e7).fill(1))", .init(bytes: 200 << 20)).error?.contains("memory") == true)
        #expect(try await run("for (;;) sleep(10)", .init(idle: 0.5)).error?.contains("did not click") == true)
        #expect(try await run("for (let i = 0; i < 8; i++) { sleep(100); click(1, 1); } return 'moved'", .init(idle: 0.5)).value == "moved")
        #expect(try await run("click(1, 1); return 'asked'", .init(idle: 0.3)) { _, _ in try await Task.sleep(for: .milliseconds(900)); return [:] }.value == "asked")
        let t = Task { try await run("for (;;) sleep(10)") }
        try await Task.sleep(for: .milliseconds(200))
        t.cancel()
        await #expect(throws: CancellationError.self) { try await t.value }
    }
    @Test func aProgramSeesWhatChanged() async throws {
        let code = """
            const make = dots => { const s = { width: 100, height: 50, data: new Uint8Array(20000) }; for (const [x, y] of dots) s.data[(y * 100 + x) * 4] = 200; return s; };
            const t = Date.now(), a = { width: 1264, height: 789, data: new Uint8Array(1264 * 789 * 4) }, none = changes(a, a);
            if (Date.now() - t > 200) throw new Error("slow");
            return [none, changes(make([]), make([[3, 3], [9, 9], [97, 49]]))];
            """
        #expect(try await run(code).value == #"[[],[{"x":0,"y":0,"width":16,"height":16},{"x":96,"y":48,"width":4,"height":2}]]"#)
    }
    @Test func aProgramCutsAndCompares() async throws {
        let r = try await run("""
            const data = new Uint8Array(60 * 40 * 4).fill(90), p = { width: 60, height: 40, data };
            const box = (x0, y0, w, h, c) => { for (let y = y0; y < y0 + h; y++) for (let x = x0; x < x0 + w; x++) data.set(c, (y * 60 + x) * 4); };
            box(2, 3, 10, 10, [255, 0, 0, 255]); box(30, 5, 20, 20, [0, 0, 255, 255]);
            const o = objects(p);
            return [o.map(b => [b.x, b.y, b.width, b.height, b.size]), o[0].has(31, 6), o[0].has(3, 4), compare(p, o[0], p, o[0]), compare(p, o[0], p, o[1])];
            """)
        #expect(r.value == "[[[30,5,20,20,400],[2,3,10,10,100]],true,false,0,170]", "\(r)")
        // An empty list would look like a window with nothing in it.
        #expect(try await run("objects(new Uint8Array(400))").error?.contains("needs what screen() returns") == true)
        #expect(try await run("const p = { width: 9, height: 9, data: new Uint8Array(324) }; compare(p, { x: 0 }, p, { x: 0 })").error?.contains("a box is") == true)
    }
    @Test func packedPicturesArriveUnchanged() async throws {
        let few: [UInt32] = (0..<600).map { _ in .random(in: 0...2) }, many: [UInt32] = (0..<300).map { _ in .random(in: 0 ... .max) }
        let raw = (few + many + [UInt32](repeating: 7, count: 99) + many.prefix(1)).withUnsafeBytes { Data($0) }
        let r = try await run("return Array.from(screen().data)") { _, _ in ["width": 100, "height": 10, "data": ProgramRun.packed(raw.base64EncodedString())] }
        #expect(try JSONSerialization.jsonObject(with: Data(r.value.utf8)) as? [UInt8] == Array(raw), "\(r)")
    }
    @Test func aProgramFollowsAStreamOfChanges() async throws {
        var frames: [JSON] = [
            ["x": 0, "y": 0, "width": 4, "height": 2, "data": ProgramRun.packed(Data(repeating: 0, count: 32).base64EncodedString())],
            ["x": 1, "y": 1, "width": 2, "height": 1, "data": ProgramRun.packed(Data(repeating: 255, count: 8).base64EncodedString())],
        ]
        for (form, size, left) in [("whole", "[4,2]", "[0,0,0]"), ("changes", "[2,1]", "[null,null,null]")] {
            var asked: JSON = [:]; let all = frames
            let r = try await run("const w = watch({ fps: 20, area: { x: 10, y: 5, width: 4, height: 2 }, form: '\(form)' }); const f = w.next(50); return [[f.width, f.height], f.at(11, 6), f.at(10, 6), f.changed.x, w.next(50)]") { name, args in
                if name == "watch" { asked = args; return ["area": [10, 5, 4, 2]] }
                return frames.isEmpty ? [:] : frames.removeFirst()
            }
            frames = all
            #expect(asked["fps"] as? Int == 20 && (asked["area"] as? [Int]) == [10, 5, 4, 2])
            #expect(r.value == "[\(size),[255,255,255],\(left),11,null]", "\(r)")
        }
        let r = try await run("watch({ area: [10, 5, 4, 2] }).first.at(1, 1)") { name, _ in name == "watch" ? ["area": [10, 5, 4, 2]] : frames[0] }
        #expect(r.error?.contains("outside the area of the stream") == true)
    }
    @Test func aProgramUsesElementsAndWaits() async throws {
        var calls: [String] = []
        let r = try await run("const b = waitFor(() => ui().elements.find(e => e.label === 'Go'), 5000); fill(b, 'x'); click(b); click(b.x, b.y); click({ x: 10, y: 20, width: 4, height: 2 })") { name, args in
            if name == "ui" { return ["elements": [["id": 1, "label": "Go", "x": 3, "y": 4]]] }
            calls.append("\(name) \(json(args))"); return [:]
        }
        #expect(r.error == nil && calls == [#"fill {"id":1,"text":"x"}"#, #"tap {"id":1}"#, #"mouse {"points":[[3,4]]}"#, #"mouse {"points":[[12,21]]}"#], "\(r) \(calls)")
        #expect(try await run("click(null)").error?.contains("position is missing") == true)
        // What Axon refuses is an error in the program, which it may handle.
        #expect(try await run("try { click(1, 1) } catch (e) { return String(e) }") { _, _ in throw AxonError("Not there.") }.value == "Error: Not there.")
        // Waiting is no hanging, but only for as long as was said.
        #expect(try await run("return waitFor(() => false, 1200)", .init(idle: 0.5)).value == "null")
        #expect(try await run("waitFor(() => 1, 5000); for (;;) sleep(10)", .init(idle: 0.5)).error?.contains("did not click") == true)
        #expect(try await run("waitFor(async () => false)").error?.contains("plain function") == true)
        #expect(try await run("fill({ x: 1 }, 'a')").error?.contains("needs an element") == true)
    }
    @Test func theModelLearnsWhichActionsLeftAnEffect() async throws {
        func picture(_ white: Range<Int>) throws -> WindowPicture {
            let data = Data((0..<100 * 50).flatMap { [UInt8](repeating: white.contains($0 % 100) ? 255 : 0, count: 4) })
            return try #require(WindowPicture(ToolOutput("", structured: ["width": 100, "height": 50], images: [data.base64EncodedString()])))
        }
        let points = [[CGPoint(x: 10, y: 20)], [CGPoint(x: 10, y: 20), CGPoint(x: 80, y: 20)]]
        let text = WindowPicture.effect(points, try picture(0..<0), try picture(70..<90), WindowPicture.lines("[1] Link \"Home\"\nText \"0%\""), WindowPicture.lines("[2] Link \"Home\"\nText \"5%\""))
        #expect(text.contains("Of its 2 clicks and drags, 1 left"))
        #expect(text.contains(#"before: Text "0%". Instead there are now: Text "5%"."#), "\(text)")
        #expect(WindowPicture.effect([], try picture(0..<0), try picture(0..<5), ["a"], ["a"]).contains("No text in the window changed"))
    }
    @Test func aFilmShowsTheWindowBeforeEachAction() async throws {
        let film = Film(), look = ToolOutput("", structured: ["width": 40, "height": 20], images: [Data(repeating: 0, count: 3200).base64EncodedString()])
        #expect(await film.strip() == nil)
        for i in 0..<6 { film.act("click \(i)", [[Double(i), 5]]) { look } }
        let png = try #require(await film.strip().flatMap { Data(base64Encoded: $0) }), s = try #require(CGImageSourceCreateWithData(png as CFData, nil))
        let i = try #require(CGImageSourceCreateImageAtIndex(s, 0, nil))
        #expect(i.width == 40 && i.height == 2 * 28) // the first and the last three, two in a row
    }
    @Test func aProgramLearnsHowFastItWas() {
        var p = Pace()
        #expect(p.report == nil)
        p.watch(["fps": 60, "area": [0.0, 0.0, 50.0, 40.0]])
        for t in [1.0, 2.0, 3.0] { p.frame(["age_ms": 4.0, "skipped": 1, "time": t]); p.act(at: t + t / 100) }
        #expect(p.report == "watch(): 50 x 40 pixels, 60 frames a second asked for, 3 changed pictures received, 3 skipped because the program was busy, each 4 ms old on arrival. From a change on the screen to the program's action: 20 ms in the middle, 30 ms at most.", "\(p.report ?? "")")
    }
}
