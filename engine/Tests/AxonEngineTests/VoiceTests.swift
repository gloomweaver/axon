import AVFoundation
import Foundation
import Testing

@testable import AxonEngine

/// Says nothing. The test decides when each piece ends.
@MainActor final class SilentSpeaker: Speaker {
    var said: [String] = [], voices: [String] = [], rates: [Float] = [], log: [String] = []
    private var done: (@MainActor () -> Void)?
    /// Ends each piece by itself after this long.
    var lasts: Double?
    func say(_ text: String, voice: AVSpeechSynthesisVoice?, rate: Float, done: @escaping @MainActor () -> Void) {
        said.append(text.trimmed); voices.append(voice?.language ?? ""); rates.append(rate); self.done = done
        if let lasts {
            Task {
                try? await Task.sleep(for: .seconds(lasts)); done()
            }
        }
    }
    func finish() { let d = done; done = nil; d?() }
    func pause() { log.append("pause") }
    func resume() { log.append("resume") }
    func stop() { log.append("stop"); done = nil }
}

@MainActor @Suite struct VoiceTests {
    @MainActor final class Rig { let target = FakeTarget(), speaker = SilentSpeaker(), brain: Script; var engine: Engine!; init(_ s: [Step]) { brain = Script(s) } }
    func rig(_ steps: [Step], _ mode: Mode = .vmMacOS) -> Rig {
        let r = Rig(steps), vm = FakeSandbox()
        r.engine = Engine(mode: mode, sandbox: vm, linux: vm, brain: r.brain, settings: .temporary(), speaker: r.speaker) { [unowned r] _, _ in r.target }
        return r
    }
    func until(_ ok: () -> Bool) async throws { for _ in 0..<400 where !ok() { try await Task.sleep(for: .milliseconds(5)) }; #expect(ok()) }

    @Test func answersASpokenRequestAloudAndATypedOneOnlyOnTheScreen() async throws {
        let r = rig([.say("It is **done**."), .say("Again.")])
        try await r.engine.run("go", aloud: true)
        #expect(r.speaker.said == ["It is done."] && r.engine.snapshot.speaking)
        try await r.engine.run("go")
        #expect(r.speaker.said.count == 1 && !r.engine.snapshot.speaking) // the new request cut the first answer off
    }
    @Test func readsAloudWhenAskedAlsoWithAnswersSwitchedOff() async throws {
        let r = rig([.call("speak", ["text": "Tomorrow is sunny."]), .say("I read it to you.")], .hostCurrent)
        try r.engine.settings.set("answers", "off", by: .hand)
        r.engine.ask = {
            Issue.record("asked: \($0)"); return false
        }
        try await r.engine.run("look up the weather and read it aloud", aloud: true)
        #expect(r.speaker.said == ["Tomorrow is sunny."])
        let quiet = rig([.say("Done.")])
        try quiet.engine.settings.set("answers", "off", by: .hand)
        try await quiet.engine.run("go", aloud: true)
        #expect(quiet.speaker.said.isEmpty)
    }
    @Test func doesNotAddItsAnswerToWhatItRead() async throws {
        let r = rig([.call("speak", ["text": "Tomorrow is sunny."]), .say("I read it to you.")])
        try await r.engine.run("read it aloud", aloud: true)
        #expect(r.speaker.said == ["Tomorrow is sunny."])
        r.speaker.finish()
        #expect(!r.engine.snapshot.speaking)
    }
    @Test func aQuestionWaitsUntilAxonIsSilent() async throws {
        let r = rig([.call("speak", ["text": "Yes. Yes. Axon, yes."]), .call("run_shell", ["cmd": "ls"])], .hostCurrent)
        let run = Task { try await r.engine.run("go", aloud: true) }
        try await until { r.speaker.said.count == 1 }
        try await Task.sleep(for: .milliseconds(200))
        #expect(r.engine.snapshot.question == nil)
        let end = Date()
        r.speaker.finish()
        try await until { r.engine.snapshot.question != nil }
        #expect(-end.timeIntervalSinceNow >= Sounding.tail)
        r.engine.answer(try #require(r.engine.snapshot.question).id, false)
        _ = try await run.value
        #expect(r.target.calls.isEmpty)
    }
    @Test func panicAndCancelSilenceItAtOnce() async throws {
        let r = rig([.say("One."), .say("Two.")])
        try await r.engine.run("go", aloud: true)
        r.engine.cancel()
        #expect(r.speaker.log == ["stop"] && !r.engine.snapshot.speaking)
        try await r.engine.run("go", aloud: true)
        await r.engine.panic()
        #expect(r.speaker.log == ["stop", "stop"] && !r.engine.snapshot.speaking)
    }
    @Test func nothingFromAPasswordManagerIsReadAloud() async throws {
        let r = rig([.call("get_ui_tree", [:]), .call("speak", ["text": "The word is swordfish"]), .say("It is swordfish.")])
        r.target.app = ["name": "Passwords", "bundle_id": "com.apple.Passwords"]
        try await r.engine.run("read it aloud", aloud: true)
        #expect(r.speaker.said == ["The answer is on the screen."])
    }
    @Test func hidesSecretsAndMarkup() {
        for (text, heard) in [
            ("Your password is hunter2!", "Your password is (not read aloud)"), ("PIN: 4821", "PIN: (not read aloud)"), ("Пароль — весна2026", "Пароль — (not read aloud)"),
            ("Card 4111 1111 1111 1111 works", "Card (not read aloud) works"), ("Key example-0a1b2c3d4e5f6a7b8c9d", "Key (not read aloud)"),
            ("Order 1234567890123 shipped", "Order 1234567890123 shipped"), ("Call +7 912 345 67 89", "Call +7 912 345 67 89"),
            ("## News\n- **One** [site](https://a.example/x)\nhttps://www.example.com/a?b=c", "News\nOne site\nexample.com"),
        ] { #expect(Speakable.clean(text) == heard) }
    }
    @Test func keepsAnswersShortAndLongTextsWhole() {
        let long = (1...40).map { "This is sentence number \($0)." }.joined(separator: " ")
        #expect(Speakable.short(long).count <= 280 && Speakable.short(long).hasSuffix("."))
        #expect(Speakable.parts(long, usual: ["en"]).map(\.text).joined() == long)
        #expect(Speakable.short(String(repeating: "word ", count: 400)).count <= 290)
    }
    @Test func picksAVoiceForEachLanguage() {
        let p = Speakable.parts("The weather is nice today. Сегодня хорошая погода. Notes are open.", usual: ["en", "ru"])
        #expect(p.map(\.language) == ["en", "ru", "en"])
        #expect(Voices.pick("ru", chosen: "auto")?.language == "ru-RU")
        for v in Voices.options { #expect(Voices.pick(String(AVSpeechSynthesisVoice(identifier: v.value)!.language.prefix(2)), chosen: v.value)?.identifier == v.value) }
        if let v = Voices.options.first(where: { !$0.title.hasPrefix("Milena") }) { #expect(Voices.pick("ru", chosen: v.value)?.language == "ru-RU") } // keeps an English voice off Russian text
    }
    @Test func tellsItsOwnWordsFromThePerson() {
        let v = Voice(SilentSpeaker(), .temporary())
        v.say("The report says you should open the settings and delete the old files.")
        #expect(v.echoes("open the settings and delete the old files") && v.echoes("open the settings and delete old files"))
        #expect(!v.echoes("open Notes and make a list"))
        v.stop()
        v.say("Axon is an agent.")
        #expect(v.echoes("open Notes and make a list")) // it says its own name
    }
    @Test func theRealVoicesMakeSoundInSilence() async throws {
        // Rendered into memory, never played.
        for (text, language) in [("The report is ready.", "en"), ("Отчёт готов.", "ru")] {
            let u = AVSpeechUtterance(string: text), s = AVSpeechSynthesizer()
            u.voice = Voices.pick(language, chosen: "auto")
            let seconds: Double = await withCheckedContinuation { k in
                var n = 0.0, open = true
                s.write(u) { b in
                    guard open, let p = b as? AVAudioPCMBuffer else { return }
                    if p.frameLength == 0 { open = false; k.resume(returning: n) } else { n += Double(p.frameLength) / p.format.sampleRate }
                }
            }
            #expect(seconds > 0.5 && seconds < 5, "\(language): \(seconds) s")
        }
    }
}

@MainActor extension Settings {
    static func temporary() -> Settings { Settings(FileManager.default.temporaryDirectory.appendingPathComponent("axon-\(UUID().uuidString)/settings.json")) }
}

@MainActor @Suite struct SettingsTests {
    func engine(_ s: Settings? = nil) -> Engine { Engine(brain: Script([]), settings: s ?? .temporary(), speaker: SilentSpeaker()) }

    @Test func understandsSpokenChangesWithoutTheModel() async throws {
        let e = engine()
        for (said, id, value) in [
            ("Turn your voice off.", "answers", "off"), ("Please turn on your voice", "answers", "on"), ("Mute yourself", "answers", "off"), ("Говори вслух", "answers", "on"),
            ("Could you speak a bit slower, please?", "speed", "slow"), ("Speak slower", "speed", "very slow"), ("slower", "speed", "very slow"), ("Говори быстрее", "speed", "slow"),
            ("Speak normally", "speed", "normal"),
            ("Hide the logo", "logo", "off"), ("Turn the logo back on", "logo", "on"), ("Suspend the sandbox after 30 minutes", "sandbox_minutes", "30"),
            ("Never suspend the sandbox", "sandbox_minutes", "0"),
            ("Mute the microphone", "microphone", "off"), ("Turn on the microphone", "microphone", "on"),
        ] {
            try await e.run(said)
            #expect(e.settings[id] == value, "\(said)")
        }
        #expect(e.idleSuspend == 0)
        #expect(try await e.run("What are your settings?").contains("Speaking speed: normal."))
    }
    @Test func changesTheVoiceByNameInEitherAlphabet() async throws {
        let e = engine(), all = Voices.options
        try await e.run("Use another voice")
        #expect(e.settings["voice"] == all[0].value)
        for v in all.prefix(3) { // names in the list are unique enough for the first match to be this one or its namesake
            try await e.run("Use the \(v.names[0]) voice")
            #expect(all.first { $0.value == e.settings["voice"] }?.names == v.names)
        }
        if let ru = Voices.all.first(where: { $0.name == "Milena" }) {
            #expect(Settings.find("Милена", in: [Setting.Option(value: ru.identifier, title: "x", names: ["Milena"])])?.value == ru.identifier)
        }
        try await e.run("Use your normal voice")
        #expect(e.settings["voice"] == "auto")
    }
    @Test func leavesOtherRequestsToTheModel() {
        let e = engine()
        for said in [
            "Turn off the lights", "Open the voice recorder", "Use the voice memos app", "Turn your voice off and open Notes", "Read this page faster than last time", "Turn the volume off",
            "Show me the settings of Safari", "Hide the window",
        ] {
            #expect(e.settings.hear(said) == nil, "\(said)")
        }
    }
    @Test func neitherAVoiceNorTheModelMakesAxonLessCareful() throws {
        let s = Settings.temporary()
        var guarded = Setting(id: "guard", title: "Protection", options: { Setting.onOff }, standard: "on", commands: Setting.onOff("the protection", "защиту"), reply: { $0.title })
        guarded.byHand = ["off"]
        s.add(guarded)
        #expect(s.hear("turn off the protection")?().contains("by hand") == true)
        #expect(throws: AxonError.self) { try s.set("guard", "off", by: .model) }
        #expect(s["guard"] == "on")
        try s.set("guard", "off", by: .hand)
        #expect(s.hear("turn on the protection")?() == "on" && s["guard"] == "on")
    }
    @Test func theModelCanChangeSettingsButNotTheMicrophone() async throws {
        let b = Script([.call("change_setting", ["name": "speed", "value": "fast"]), .call("change_setting", ["name": "microphone", "value": "off"])])
        let e = Engine(brain: b, settings: .temporary(), speaker: SilentSpeaker()) { _, _ in FakeTarget() }
        e.ask = { _ in
            Issue.record("asked"); return false
        }
        try await e.run("from now on, please talk at a brisk pace")
        #expect(e.settings["speed"] == "fast" && !e.muted)
    }
    @Test func twoCopiesShareTheFileAndABrokenOneIsHarmless() throws {
        let f = FileManager.default.temporaryDirectory.appendingPathComponent("axon-\(UUID().uuidString)/settings.json")
        let a = engine(Settings(f)), b = engine(Settings(f))
        try a.settings.set("speed", "fast", by: .hand)
        try b.settings.set("logo", "off", by: .hand)
        #expect(a.settings["logo"] == "off" && b.settings["speed"] == "fast")
        try Data("{\"voice\":\"gone\",\"speed\":\"warp\"}".utf8).write(to: f)
        #expect(engine(Settings(f)).settings["voice"] == "auto" && engine(Settings(f)).settings["speed"] == "normal")
        try Data("nonsense".utf8).write(to: f)
        #expect(engine(Settings(f)).settings["logo"] == "on")
    }
}

/// Whether a real model reads aloud when asked, and only then. It needs Ollama and most of the GPU: AXON_MODEL_TESTS=1
@MainActor @Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["AXON_MODEL_TESTS"] == "1")) struct ReadAloudTests {
    private final class Page: ToolClient {
        func listTools() async throws -> [Tool] {
            [
                Tool(name: "open_app", description: "Open an app and show its window.", schema: ["type": "object", "properties": ["name": ["type": "string"]], "required": ["name"]]),
                Tool(name: "get_ui_tree", description: "Read the screen.", schema: ["type": "object", "properties": ["app_name": ["type": "string"]]]),
            ]
        }
        func call(_ name: String, _ args: JSON) async throws -> ToolOutput {
            let app: JSON = ["name": "Weather", "bundle_id": "com.apple.weather"]
            if name == "frontmost_app" { return ToolOutput("", structured: app) }
            return ToolOutput(
                "Weather\n[1] StaticText \"Tomorrow: rain until noon, then sunny, 14 degrees\"\n[2] StaticText \"Friday: snow, minus 3 degrees\"", structured: ["app": app, "elements": [] as [JSON]])
        }
        func close() async {}
    }
    @Test func readsAloudOnlyWhenAsked() async throws {
        var good = 0
        let asks: [(String, String?)] = [
            ("Open Weather, look up tomorrow and read it aloud", "rain"), ("Look up the weather for Friday in the Weather app and tell me out loud", "snow"),
            ("Открой Weather, посмотри погоду на завтра и прочитай вслух", ""), ("Check in Weather if it rains tomorrow", nil), ("Open Weather", nil),
        ]
        for (text, expected) in asks {
            let s = SilentSpeaker(), e = Engine(mode: .hostCurrent, sandbox: FakeSandbox(), linux: FakeSandbox(), settings: .temporary(), speaker: s) { _, _ in Page() }
            let answer = try await e.run(text), ok = expected.map { w in s.said.joined(separator: " ").lowercased().contains(w) || w.isEmpty && !s.said.isEmpty } ?? s.said.isEmpty
            good += ok ? 1 : 0
            print("READ \(ok ? "ok" : "WRONG") \(text) -> said \(s.said), answered \(answer)")
        }
        let e = Engine(mode: .hostCurrent, sandbox: FakeSandbox(), linux: FakeSandbox(), settings: .temporary(), speaker: SilentSpeaker()) { _, _ in Page() }
        print("READ setting: \(try await e.run("I would like you to talk at a very fast speed from today")) \(e.settings["speed"])")
        #expect(good >= asks.count - 1 && e.settings["speed"].contains("fast"))
    }
}
