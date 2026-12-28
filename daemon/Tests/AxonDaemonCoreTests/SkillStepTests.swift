import Foundation
import Testing

@testable import AxonDaemonCore

@Suite struct SkillStepTests {
    @Test func aStarStandsForAnyTextAndNothingElseIsSpecial() {
        #expect(SkillStep.matches("Save", "Save") && !SkillStep.matches("Save", "Save As…"))
        #expect(SkillStep.matches("Inbox (*)", "Inbox (12)") && !SkillStep.matches("Inbox (*)", "Outbox (12)"))
        #expect(SkillStep.matches("a.c", "a.c") && !SkillStep.matches("a.c*", "abc"))
        #expect(SkillStep.matches("5 * 3", "5 * 3"))
    }
    @Test func stepsSurviveTheTripThroughJSON() {
        var s = SkillStep(.menu, app: .init(name: "Notes", bundle: "com.apple.Notes"), window: .init(kind: "AXDialog", title: "", says: "Sure?"))
        s.path = ["File", "Export…"]; s.after = 1.5
        #expect(SkillStep(json: s.json) == s)
        #expect(SkillStep(json: ["kind": "explode"]) == nil)
    }
    @Test func everyRecordedKeyCanBePressedAgain() throws {
        for code in Set(Input.keyCodes.values) { #expect(try Input.parse("cmd+" + (Input.name(code) ?? "?")).key == code) }
    }
    @Test func aRowIsKnownByItsFirstText() {
        #expect(Accessibility.name("Row", "Report.pdf · Today at 9:41 · 12 KB") == "Report.pdf")
        #expect(Accessibility.name("Button", "A · B") == "A · B")
    }
    @Test func labelsThatNameASecretAreNotRecorded() {
        func secret(_ s: String) -> Bool { s.range(of: Recorder.secretLabel, options: .regularExpression) != nil }
        for l in ["Password", "Passcode", "PIN", "CVV", "Card number", "API key", "One-time code", "Verification code"] { #expect(secret(l), "\(l)") }
        for l in ["Name", "Save As:", "Postal address", "Spinner"] { #expect(!secret(l), "\(l)") }
    }
    @Test func aStepNeedsItsSearchFirst() throws {
        #expect(throws: ToolError.self) { try AxonTools(highlight: false).call("do_step", ["id": 1], cancel: Cancellation()) } // nothing was found yet
    }
}
