import Foundation
import Testing

@testable import AxonEngine

@Test(arguments: ["Yes.", "yes", "Yes, please.", "Да.", "да, пожалуйста"]) func aClearYes(_ s: String) { #expect(SpokenAnswer.read(s) == .yes) }
@Test(arguments: ["No.", "Nope", "Cancel", "Don’t do that", "no, yes", "Нет.", "Не надо", "Стоп"]) func aClearNo(_ s: String) { #expect(SpokenAnswer.read(s) == .no) }
@Test(arguments: ["", "Yeah.", "Okay.", "Yes, no.", "Yes, and then we went home", "Yesterday", "Yes yes yes", "No other country has built one like it", "Да ладно", "Thank you."])
func everythingElseIsUnclear(_ s: String) { #expect(SpokenAnswer.read(s) == .unclear) }

@Test func readsWhatIsSaidToARunningTask() {
    for s in ["Stop.", "stop it now", "Cancel that", "never mind", "Actually, stop.", "Стоп!", "нет, хватит"] { #expect(Steer.parse(s) == .stop, "\(s)") }
    for s in ["actually do that in the sandbox", "Actually, do that in the sandbox.", "do it in the sand box instead", "no, run this in a VM please"] {
        #expect(Steer.parse(s) == .move(.vmMacOS), "\(s)")
    }
    #expect(Steer.parse("do that in Linux") == .move(.vmLinux))
    #expect(Steer.parse("actually do that on my screen") == .move(.hostCurrent))
    for s in ["stop the music", "open Safari in the sandbox", "reset the sandbox", "what is a sandbox", ""] { #expect(Steer.parse(s) == nil, "\(s)") }
}

/// Voice and wake word by the value of the samples: 1 is speech, 2 is speech that ends with the name.
private final class FakeEars: Ears {
    func wake(_ c: PCM) -> Float { c[0] == 2 ? 1 : 0 }
    func voice(_ c: PCM) -> Float { c[0] > 0 ? 1 : 0 }
    func reset() {}
}
private func sound(_ kind: Int16, _ n: Int) -> [PCM] { Array(repeating: PCM(repeating: kind, count: 4), count: n) }

@Suite struct QuestionListenerTests {
    private func hear(_ text: String, before: [PCM] = [], _ during: [PCM]) async throws -> [Heard] {
        let l = Listener(ears: FakeEars(), transcribe: { _ in text })
        for c in before { _ = try await l.push(c) }
        var out: [Heard] = []
        for c in during { if let h = try await l.push(c, question: "q") { out.append(h) } }
        return out
    }
    @Test func hearsAShortAnswerWithoutTheName() async throws {
        #expect(try await hear("Yes.", sound(0, 5) + sound(1, 5) + sound(0, 10)) == [.answer("Yes.", named: false, short: true)])
        #expect(try await hear("Axon, yes.", sound(0, 5) + sound(1, 9) + sound(0, 10)) == [.answer("yes.", named: true, short: true)])
    }
    @Test func theEndOfEarlierSpeechIsNotAnAnswer() async throws {
        let out = try await hear("Yes.", before: sound(1, 10), sound(1, 5) + sound(0, 20))
        #expect(!out.isEmpty && out.allSatisfy { $0 == .answer("", named: false, short: false) })
    }
    @Test func aLongPhraseIsNotShort() async throws {
        #expect(try await hear("Yes.", sound(0, 5) + sound(1, 30) + sound(0, 10)) == [.answer("Yes.", named: false, short: false)])
    }
    @Test func stopCountsWhenOnlyTheWakeModelHeardTheName() async throws {
        for (text, heard) in [("Stop.", Heard.command("Stop.")), ("Open Notes.", nil)] {
            let l = Listener(ears: FakeEars(), transcribe: { _ in text })
            var out: Heard?
            for c in sound(1, 3) + sound(2, 1) + sound(1, 3) + sound(0, 10) { out = try await l.push(c) ?? out }
            #expect(out == heard)
        }
    }
    @Test func theNameCutsIntoATalkingVideo() async throws {
        let out = try await hear("Axon, yes.", sound(1, 40) + sound(2, 1) + sound(1, 5) + sound(0, 10))
        #expect(out.last == .answer("yes.", named: true, short: false))
    }
}

@MainActor @Suite struct SteeringTests {
    let base = EngineTests()
    /// An engine that waits with a question, as if the microphone ran.
    private func asked(patience: Double = 30) async throws -> (EngineTests.Rig, Task<String, Error>, String) {
        let r = base.rig([.call("run_shell", ["cmd": "ls"])])
        r.engine.hears = true; r.engine.patience = patience
        let run = Task { try await r.engine.run("go") }
        try await base.until { r.engine.snapshot.question != nil }
        return (r, run, r.engine.snapshot.question!.id)
    }
    private let ran = ["run_shell {\"cmd\":\"ls\"}"]

    @Test func silenceMeansNo() async throws {
        let (r, run, id) = try await asked(patience: 0.2)
        try await Task.sleep(for: .milliseconds(400))
        #expect(r.engine.snapshot.question?.expires == nil) // the time runs from when the person can see it
        r.engine.shown(id); r.engine.reached = .distantFuture
        #expect(r.engine.snapshot.question?.expires != nil)
        #expect(try await run.value == "done")
        #expect(r.target.calls.isEmpty && !r.engine.answer(id, true))
    }
    @Test func anAnswerInTimeCountsWhenRecognitionIsBehind() async throws {
        let (r, run, id) = try await asked(patience: 0.1)
        r.engine.shown(id)
        try await Task.sleep(for: .milliseconds(400))
        r.engine.heardAnswer(id, "yes", named: true, short: true, at: Date())
        _ = try await run.value
        #expect(r.target.calls == ran)
    }
    @Test func withoutAMicrophoneTheQuestionWaits() async throws {
        let (r, run, id) = try await asked(patience: 0.05)
        r.engine.hears = false
        r.engine.shown(id)
        try await Task.sleep(for: .milliseconds(200))
        #expect(r.engine.snapshot.question?.id == id && r.engine.answer(id, true))
        _ = try await run.value
        #expect(r.target.calls == ran)
    }
    @Test func speechCountsOnlyOnceTheQuestionIsVisible() async throws {
        let (r, run, id) = try await asked()
        #expect(r.engine.asking(Date()) == nil)
        r.engine.shown(id)
        #expect(r.engine.asking(Date()) == nil && r.engine.asking(Date(timeIntervalSinceNow: 0.5)) == id)
        r.engine.cancel()
        #expect(try await run.value == "Stopped.")
    }
    @Test func aBareYesCountsInAQuietRoom() async throws {
        let (r, run, id) = try await asked()
        r.engine.shown(id)
        #expect(r.engine.snapshot.question?.hint == "Say “yes” or “no”")
        r.engine.heardAnswer(id, "Yes.", named: false, short: true, at: Date())
        _ = try await run.value
        #expect(r.target.calls == ran)
    }
    @Test func whileTheMacPlaysOnlyTheNameMakesAYes() async throws {
        let (r, run, id) = try await asked()
        r.engine.shown(id); r.engine.played = Date()
        #expect(r.engine.snapshot.question?.hint == "Say “Axon, yes” or “no”")
        r.engine.heardAnswer(id, "Yes.", named: false, short: true, at: Date())
        #expect(r.engine.snapshot.question != nil)
        r.engine.heardAnswer(id, "yes", named: true, short: true, at: Date())
        _ = try await run.value
        #expect(r.target.calls == ran)
    }
    @Test func otherTalkMakesABareYesTooLittle() async throws {
        let (r, run, id) = try await asked()
        r.engine.shown(id)
        r.engine.heardAnswer(id, "Did you feed the cat?", named: false, short: false, at: Date())
        r.engine.heardAnswer(id, "Yes.", named: false, short: true, at: Date())
        #expect(r.engine.snapshot.question?.hint == "Say “Axon, yes” or “no”")
        r.engine.heardAnswer(id, "No.", named: false, short: true, at: Date())
        _ = try await run.value
        #expect(r.target.calls.isEmpty)
    }
    @Test func theFirstAnswerWins() async throws {
        let (r, run, id) = try await asked()
        r.engine.shown(id)
        #expect(r.engine.answer(id, false))
        r.engine.heardAnswer(id, "yes", named: true, short: true, at: Date())
        _ = try await run.value
        #expect(r.target.calls.isEmpty)
    }
    @Test func noActionStartsWhileThePersonSpeaksToAxon() async throws {
        let r = base.rig([.call("run_shell", ["cmd": "ls"])], .vmMacOS)
        r.engine.hearing = .listening
        let run = Task { try await r.engine.run("go") }
        try await Task.sleep(for: .milliseconds(300))
        #expect(r.target.calls.isEmpty)
        r.engine.cancel(); r.engine.hearing = nil
        #expect(try await run.value == "Stopped." && r.target.calls.isEmpty)
    }
    @Test func movingATaskSaysWhatStaysDone() async throws {
        let r = base.rig([.call("get_ui_tree", [:]), .call("click", ["id": 2]), .call("run_shell", ["cmd": "hang"]), .say("finished")])
        r.engine.ask = { _ in true }
        let first = Task { try await r.engine.run("make a note on my screen") }
        try await base.until { r.target.calls.contains { $0.contains("hang") } }
        let answer = try await r.engine.move(to: .vmMacOS)
        #expect(try await first.value == "Stopped.")
        #expect(answer == "Already done on this screen and not undone: clicked Bold in Notes, ran hang. finished")
        #expect(r.engine.mode == .vmMacOS && r.opened == [.hostCurrent, .vmMacOS])
        // The new run starts from the request alone.
        #expect(r.brain.seen.last!.dropFirst().map(\.content) == ["make a note"])
    }
    @Test func stoppingDoesNotWaitForAStartingVM() async throws {
        let e = Engine(mode: .vmMacOS, sandbox: FakeSandbox(), linux: FakeSandbox(), brain: Script([]), settings: .temporary(), speaker: SilentSpeaker()) { _, _ in
            try await Task.sleep(for: .seconds(30)); return FakeTarget()
        }
        let run = Task { try await e.run("go") }
        try await base.until { e.busy }
        try await Task.sleep(for: .milliseconds(50))
        let t = Date()
        e.cancel()
        #expect(try await run.value == "Stopped." && -t.timeIntervalSinceNow < 1)
    }
}
