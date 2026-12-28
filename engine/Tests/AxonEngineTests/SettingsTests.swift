import Foundation
import Testing

@testable import AxonEngine

struct PreferenceTests {
    @Test func aVariableCountsMoreThanAChoice() {
        let name = "axon-test-\(UUID().uuidString)", store = UserDefaults(suiteName: name)!
        defer { store.removePersistentDomain(forName: name) }
        #expect(Preference.model.value(in: store, [:]) == nil)
        store.set("mine:1b", forKey: "Model")
        #expect(Preference.model.value(in: store, [:]) == "mine:1b")
        #expect(Preference.model.value(in: store, ["AXON_MODEL": "other:2b"]) == "other:2b")
        #expect(Preference.model.value(in: store, ["AXON_MODEL": ""]) == "mine:1b")
    }
}

@MainActor
struct ComponentTests {
    final class Disk: @unchecked Sendable { var there = false, installs = 0 }

    @Test func installingLooksAgainAfterwards() async {
        let disk = Disk()
        let c = Component(
            id: "thing", purpose: "", plan: "", isHere: { disk.there },
            install: { log in
                log("working"); disk.installs += 1; disk.there = true
            })
        let s = ComponentStore([c])
        await s.check()
        #expect(s.here["thing"] == false)
        await s.install(c)
        #expect(s.here["thing"] == true && disk.installs == 1 && s.installing == nil && s.notes["thing"] == nil)
    }
    @Test func aFailureStaysOnScreen() async {
        let c = Component(id: "thing", purpose: "", plan: "", isHere: { false }, install: { _ in throw AxonError("no space") }), s = ComponentStore([c])
        await s.install(c)
        #expect(s.notes["thing"] == "no space" && s.installing == nil && s.here["thing"] == false)
    }
    @Test func onlyOneInstallsAtATime() async {
        let disk = Disk()
        let slow = Component(id: "slow", purpose: "", plan: "", isHere: { false }, install: { _ in try await Task.sleep(for: .milliseconds(200)) })
        let other = Component(id: "other", purpose: "", plan: "", isHere: { false }, install: { _ in disk.installs += 1 })
        let s = ComponentStore([slow, other]), first = Task { await s.install(slow) }
        while s.installing == nil { await Task.yield() }
        await s.install(other)
        await first.value
        #expect(disk.installs == 0)
    }
}
