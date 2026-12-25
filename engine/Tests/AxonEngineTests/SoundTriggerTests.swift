import Foundation
import Testing

@testable import AxonEngine

struct TriggerCommandTests {
    @Test func findsTheSoundAndTheRequest() {
        for (text, sound, task) in [
            ("If I snap my fingers, open Safari.", "finger_snapping", "open Safari"),
            ("if I snap my finger open the calculator", "finger_snapping", "open the calculator"),
            ("When I clap my hands, then open Notes in the sandbox", "clapping", "open Notes in the sandbox"),
            ("Open Safari whenever I whistle", "whistling", "Open Safari"),
            ("Whenever you hear a knock on the door, pause the music", "knock", "pause the music"),
            ("If you hear me snap my fingers, go to Wikipedia, look up Lisbon, and read it aloud", "finger_snapping", "go to Wikipedia, look up Lisbon, and read it aloud"),
            ("Every time the doorbell rings, show me the camera", "door_bell", "show me the camera"),
            ("if you hear a church bell, tell me the time", "church_bell", "tell me the time"),
            ("When my dog barks, open Music", "dog_bark", "open Music"),
            ("Если я щёлкну пальцами, открой Сафари", "finger_snapping", "открой Сафари"),
            ("Когда я хлопаю в ладоши, то открой заметки", "clapping", "открой заметки"),
        ] { #expect(TriggerCommand.parse(text) == .add(.sound(sound), task: task), "\(text)") }
    }
    @Test func leavesOtherRequestsToTheModel() {
        for text in [
            "If I have unread mail, open Mail", "If it rains tomorrow, remind me to take an umbrella", "When I click the button, what happens?", "Open Safari when the download is done",
            "If I type hello, press Return", "If I knock out the report by five, tell Sam", "If you hear from Sam, open Mail", "Open Safari", "Snap the window to the left", "Delete the music",
            "Remove the first line", "Turn off the lights", "When I music, dance",
        ] { #expect(TriggerCommand.parse(text) == nil, "\(text)") }
    }
    @Test func unknownAndCountedSoundsAreNotGuessed() {
        #expect(TriggerCommand.parse("If you hear a kiss, open Photos") == .add(.unknown("a kiss"), task: "open Photos"))
        #expect(TriggerCommand.parse("If I make a popping sound, open Photos") == .add(.unknown("popping"), task: "open Photos"))
        #expect(TriggerCommand.parse("If I clap twice, open Photos") == .add(.counted("clapping"), task: "open Photos"))
        #expect(SoundName.near("a doggy").count == 3)
        #expect(SoundName.near("whispers").first == "whispering")
    }
    @Test func listsSwitchesAndForgets() {
        #expect(TriggerCommand.parse("List my sound triggers.") == .list)
        #expect(TriggerCommand.parse("What sounds are you listening for?") == .list)
        #expect(TriggerCommand.parse("Forget the snap trigger") == .forget(.sound("finger_snapping")))
        #expect(TriggerCommand.parse("Forget finger snapping") == .forget(.sound("finger_snapping")))
        #expect(TriggerCommand.parse("Delete all sound triggers") == .forget(nil))
        #expect(TriggerCommand.parse("Turn off the sound triggers") == .turn(on: false, nil))
        #expect(TriggerCommand.parse("Turn sound triggers on") == .turn(on: true, nil))
        #expect(TriggerCommand.parse("Turn the clap trigger off") == .turn(on: false, .sound("clapping")))
        #expect(TriggerCommand.parse("Stop listening for snaps") == .turn(on: false, .sound("finger_snapping")))
    }
}

@MainActor
struct SoundTriggerTests {
    func rig(_ steps: [Step], _ mode: Mode = .hostCurrent) -> (Engine, FakeTarget, FakeSandbox, Script) {
        let t = FakeTarget(), vm = FakeSandbox(), brain = Script(steps)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("axon-\(UUID().uuidString)/sounds.json")
        return (Engine(mode: mode, sandbox: vm, linux: vm, brain: brain, triggers: TriggerStore(file)) { _, _ in t }, t, vm, brain)
    }
    func until(_ ok: () -> Bool) async throws { for _ in 0..<400 where !ok() { try await Task.sleep(for: .milliseconds(5)) }; #expect(ok()) }

    @Test func aTriggerIsKeptChangedAndForgottenWithoutTheModel() async throws {
        let (e, _, _, brain) = rig([])
        #expect(try await e.run("If I snap my fingers, open Safari in the sandbox").hasPrefix("When I hear finger snapping, I will: open Safari in the sandbox."))
        #expect(e.mode == .hostCurrent) // the target belongs to the request, not to this moment
        #expect(TriggerStore(e.triggers.file).all == [SoundTrigger(sound: "finger_snapping", task: "open Safari in the sandbox")])
        #expect(try FileManager.default.attributesOfItem(atPath: e.triggers.file.path)[.posixPermissions] as? Int == 0o600)
        #expect(try await e.run("When I snap my fingers, open Notes").contains("Before, it was: open Safari in the sandbox."))
        #expect(try await e.run("turn off the snap trigger") == "The trigger for finger snapping is off.")
        #expect(e.triggers.active.isEmpty)
        e.heardSound("finger_snapping")
        #expect(!e.busy)
        #expect(try await e.run("list my triggers") == "Sound triggers: finger snapping: open Notes (off)")
        #expect(try await e.run("forget the snap trigger") == "Removed the trigger for finger snapping: open Notes")
        #expect(e.triggers.all.isEmpty && brain.seen.isEmpty)
    }
    @Test func doThisMeansTheLastRequest() async throws {
        let (e, _, _, _) = rig([.say("done")])
        #expect(try await e.run("If I snap my fingers, do this").hasPrefix("What should I do then?"))
        try await e.run("open the weekly report")
        try await e.run("If I snap my fingers, do this")
        #expect(e.triggers.all == [SoundTrigger(sound: "finger_snapping", task: "open the weekly report")])
    }
    @Test func aSoundStillAsksAndNeverAnswers() async throws {
        let (e, t, _, _) = rig([.call("run_shell", ["cmd": "rm x"]), .say("no")])
        try await e.run("If I clap, clean up")
        e.heardSound("clapping")
        try await until { e.snapshot.question != nil }
        let id = e.snapshot.question?.id
        e.heardSound("clapping")
        try await Task.sleep(for: .milliseconds(50))
        #expect(e.snapshot.question?.id == id && t.calls.isEmpty)
        e.answer(id ?? "", false)
        try await until { !e.busy }
        #expect(t.calls.isEmpty)
    }
    @Test func aSoundAsksBeforeItWipesTheSandbox() async throws {
        let (e, _, vm, _) = rig([], .vmMacOS)
        try await e.run("If I clap, reset the sandbox")
        e.heardSound("clapping")
        try await until { e.snapshot.question != nil }
        e.answer(e.snapshot.question?.id ?? "", false)
        try await until { !e.busy }
        #expect(!vm.log.contains("reset"))
        try await e.run("reset the sandbox")
        #expect(vm.log.contains("reset"))
    }
    @Test func nothingRunsWhileMuted() async throws {
        let (e, _, _, brain) = rig([])
        try await e.run("If I clap, open Notes")
        e.muted = true
        e.heardSound("clapping")
        try await Task.sleep(for: .milliseconds(50))
        #expect(brain.seen.isEmpty && !e.busy)
    }
}

/// Uses speech, because the system voices can make it on any Mac.
struct SoundWatchTests {
    final class Count: @unchecked Sendable { var heard = 0, own = 0 }
    func watch(_ sounds: Set<String>) -> (SoundWatch, Count) {
        let w = SoundWatch(), n = Count()
        w.onHeard = { _ in n.heard += 1 }; w.onOwn = { _ in n.own += 1 }
        w.listen(for: sounds)
        return (w, n)
    }
    @Test func aSoundCountsOnceAndNotWhenTheMacMadeIt() async throws {
        let said = try await speak("Good morning, this is the weather for the next three days.", "Samantha") + PCM(repeating: 0, count: 32_000)
        let (quiet, a) = watch(["speech"])
        for c in chunks(said) { quiet.push(c, speaker: [Float](repeating: 0, count: c.count)) }
        quiet.drain()
        #expect(a.heard == 1 && a.own == 0)
        let (video, b) = watch(["speech"]) // what is left of a video after the removal, and the video itself
        for c in chunks(said) { video.push(c.map { $0 / 4 }, speaker: c.map(Float.init)) }
        video.drain()
        #expect(b.heard == 0 && b.own == 1)
        let (unsure, c) = watch(["speech"])
        for x in chunks(said) { unsure.push(x, speaker: nil, playing: true) }
        unsure.drain()
        #expect(c.heard == 0 && c.own == 1)
        let (off, d) = watch([])
        for x in chunks(said) { off.push(x, speaker: nil) }
        off.drain()
        #expect(d.heard == 0 && d.own == 0)
    }
}
