import Testing

@testable import AxonEngine

private let notes = AppRef(name: "Notes", bundleID: "com.apple.Notes"), slack = AppRef(name: "Slack", bundleID: "com.tinyspeck.slackmacgap")
private let plain = Element(role: "Button", label: "New Note")
private func allowed(_ tool: String = "click", _ args: JSON = [:], mode: Mode = .hostCurrent, app: AppRef? = notes, e: Element? = plain) -> Bool {
    Gates.question(Action(mode: mode, tool: tool, args: args, app: app, element: e)) == nil
}

@Test func hostAllowsReadingOpeningAndOrdinaryClicks() {
    for t in ["get_ui_tree", "screenshot", "open_app"] { #expect(allowed(t, app: nil, e: nil)) }
    #expect(allowed())
    #expect(allowed("type", ["text": "hi"], e: Element(role: "TextArea", label: "")))
}
@Test func hostAsksForShellSensitiveAppsSendingAndUnknownTargets() {
    #expect(!allowed("run_shell", ["cmd": "ls"]))
    #expect(!allowed(app: AppRef(name: "Terminal", bundleID: "com.apple.Terminal")))
    #expect(!allowed(app: AppRef(name: "1Password", bundleID: "com.1password.1password")))
    #expect(!allowed(e: Element(role: "Button", label: "Send")))
    #expect(!allowed(e: Element(role: "Button", label: "")))
    #expect(!allowed(app: nil))
    #expect(!allowed("brand_new_tool"))
    #expect(!allowed("type", e: Element(role: "SecureTextField", label: "Password")))
}
@Test func theQuestionShowsWhatWouldBeTypedIntoATerminalButNeverAPassword() {
    let terminal = AppRef(name: "Terminal", bundleID: "com.apple.Terminal")
    #expect(Gates.question(Action(mode: .hostCurrent, tool: "type", args: ["text": "ls\n"], app: terminal)) == "Type \"ls⏎\": Terminal")
    #expect(Gates.question(Action(mode: .hostCurrent, tool: "type", args: ["text": String(repeating: "x", count: 999)], app: terminal))?.contains("(999 characters)") == true)
    let secret = Gates.question(Action(mode: .hostCurrent, tool: "type", args: ["text": "hunter2"], app: terminal, element: Element(role: "SecureTextField", label: "Password")))
    #expect(secret?.contains("hunter2") == false)
}
@Test func returnInAChatAppCountsAsSending() {
    #expect(!allowed("hotkey", ["keys": "cmd + Return"], app: slack, e: nil))
    #expect(allowed("hotkey", ["keys": "cmd+k"], app: slack, e: nil))
    #expect(!allowed("type", ["text": "a\n"], app: slack, e: Element(role: "TextArea", label: "Message")))
}
@Test func theHiddenDisplayIsStillTheHost() { #expect(!allowed("run_shell", ["cmd": "ls"], mode: .hostVirtual)) }
@Test func aVMRunsFreelyButCannotLeaveByItself() {
    #expect(allowed("run_shell", ["cmd": "rm -rf /"], mode: .vmMacOS))
    #expect(!allowed("set_target", ["mode": "host_current"], mode: .vmMacOS))
    #expect(allowed("set_target", ["mode": "vm_linux"], mode: .vmMacOS))
    #expect(!allowed("set_target", ["mode": "nonsense"], mode: .vmMacOS))
}
@Test func readsTargetsFromThePersonsWords() {
    #expect(Intent.parse("open Safari in the sandbox") == Intent(mode: .vmMacOS, task: "open Safari"))
    #expect(Intent.parse("run this in the background") == Intent(mode: .hostVirtual, task: ""))
    #expect(Intent.parse("Reset the sandbox.") == Intent(mode: .vmMacOS, reset: true, task: ""))
    #expect(Intent.parse("open Notes") == Intent(mode: nil, task: "open Notes"))
}
