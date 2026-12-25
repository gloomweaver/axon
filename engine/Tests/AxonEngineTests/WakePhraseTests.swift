import Foundation
import Testing

@testable import AxonEngine

@Test func findsAnyPhraseInATranscript() {
    let j = WakePhrase("Jarvis")
    #expect(j.after("Jarvis, open Notes.") == "open Notes.")
    #expect(j.after("Hey, Jarvis!") == "")
    #expect(j.after("Jarvus open Notes") == "open Notes")
    #expect(j.after("Джарвис, открой заметки") == "открой заметки")
    #expect(j.after("Service is slow") == nil && j.after("I met Jarvis today") == nil && j.after("") == nil)
    let two = WakePhrase("Hey  computer ")
    #expect(two.text == "Hey computer" && two.after("Hey computer, stop.") == "stop.")
    #expect(two.after("Computer, stop") == nil)
    #expect(WakePhrase("Привет дом").after("Привет, дом! Включи музыку") == "Включи музыку")
    #expect(WakePhrase.axon.after("Axel, open Notes") == "open Notes" && WakePhrase.axon.after("The Saxon king") == nil)
    #expect(WakePhrase.axon.after("Jackson asked for access") == nil && j.after("Travis, open Notes") == nil)
}
@Test func learnsHowSpeechRecognitionSpellsIt() {
    var p = WakePhrase("Zorblax")
    #expect(p.learn("Zorblax.") && p.spellings.isEmpty)
    #expect(p.learn("Sore blacks.") && p.after("Sore blacks, open Notes") == "open Notes")
    #expect(!p.learn("Good morning everyone") && !p.learn(""))
}
@Test func warnsAboutPoorPhrases() {
    for bad in ["", "Yo", "Stop", "стоп", "Hey", "R2D2", "one two three four five", "Dictation"] { #expect(WakePhrase(bad).advice?.blocks == true, "\(bad)") }
    for weak in ["Dog", "Computer"] { #expect(WakePhrase(weak).advice?.blocks == false, "\(weak)") }
    for good in ["Jarvis", "Джарвис", "Zorblax"] { #expect(WakePhrase(good).advice == nil, "\(good): \(String(describing: WakePhrase(good).advice))") }
}
@Test func aTrainedHeadLearnsAndSurvivesSaving() throws {
    // The label is the sign of the first input.
    var rng = Dice(3)
    let n = WakeHead.inputs, rows = 2048
    var x = (0..<rows * n).map { _ in Float.random(in: -1...1, using: &rng) }
    let y = (0..<rows).map { Float($0 % 2) }
    for r in 0..<rows { for k in 0..<8 { x[r * n + k] = y[r] * 4 - 2 } }
    var head = WakeHead(mean: .init(repeating: 0, count: n), scale: .init(repeating: 1, count: n), seed: 1)
    try head.fit(samples: rows, epochs: 6, batch: 256, seed: 2, rows: { ids in (ids.flatMap { Array(x[$0 * n..<($0 + 1) * n]) }, ids.map { y[$0] }) }, progress: { _ in })
    #expect(zip(head(x), y).allSatisfy { ($0 > 0.5) == ($1 > 0.5) })

    let store = WakeStore(FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    defer { try? FileManager.default.removeItem(at: store.folder) }
    #expect(store.current.phrase == .axon && store.current.head == nil)
    try store.save(.init(phrase: WakePhrase("Jarvis", spellings: ["Jervis"]), head: head))
    #expect(store.current.phrase == WakePhrase("Jarvis", spellings: ["Jervis"]))
    let first = Array(x[..<n]), loaded = try #require(store.current.head)
    #expect(loaded(first) == head(first))
    try store.clear()
    #expect(store.current.phrase == .axon)
}
@Test func similarWordsAreNotThePhrase() {
    for t in ["Jarvis", "Джарвис", "Hey computer"] { #expect(!WakeTrainer.similar(to: t).contains(t) && WakeTrainer.similar(to: t).count > 5) }
}
