import Foundation
import Testing

@testable import AxonEngine

private func fake(_ vms: String) -> Tart.Runner { { args, _ in RunResult(code: 0, stdout: args[0] == "list" ? vms : "", stderr: "") } }
private func vm(_ n: String) -> String { "{\"Name\":\"\(n)\",\"Running\":true,\"State\":\"running\",\"Source\":\"local\"}" }
private let dir = FileManager.default.temporaryDirectory

@Test func headlessRunsKeepTheClipboardAndAudioApartAndOfferVNC() {
    #expect(Tart.runArgs("s", headless: true, share: "/w") == ["run", "s", "--no-clipboard", "--no-audio", "--suspendable", "--no-graphics", "--vnc-experimental", "--dir=workspace:/w"])
    #expect(!Tart.runArgs("s", headless: false).contains("--no-graphics"))
}
@Test func refusesAThirdVM() async throws {
    await #expect { try await Tart(state: dir, run: fake("[\(vm("a")),\(vm("b"))]")).boot("c", headless: true) } throws: { "\($0)".contains("Two VMs") }
}
@Test func readsTheVNCAddressFromTheRunLog() throws {
    let d = dir.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
    try "Opening vnc://:some-word-pass@127.0.0.1:52101...\n".write(to: d.appendingPathComponent("s.log"), atomically: true, encoding: .utf8)
    #expect(Tart(state: d, run: fake("[]")).vncURL("s") == "vnc://:some-word-pass@127.0.0.1:52101")
}
@Test func quotesForTheShell() { #expect(shellQuote("a'b $x") == "'a'\\''b $x'") }
