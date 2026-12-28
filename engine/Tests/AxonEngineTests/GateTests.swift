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
    #expect(!allowed(app: AppRef(name: "Axon", bundleID: "dev.axon.app"))) // its own settings
    #expect(!allowed(e: Element(role: "Button", label: "Send")))
    #expect(!allowed(e: Element(role: "Button", label: "")))
    #expect(!allowed(app: nil))
    #expect(!allowed("brand_new_tool"))
}
@Test func hostAsksBeforeRiskyButtonsInEnglishAndRussian() {
    for l in ["Delete", "Buy now", "Удалить", "УДАЛИТЬ ВСЁ", "Отправить письмо", "Оплатить 990 ₽", "Подтвердить", "Подписаться"] { #expect(!allowed(e: Element(role: "Button", label: l)), "\(l)") }
    for l in ["Sender", "Удалённые", "Отправленные", "Заказы", "Отмена", "Открыть"] { #expect(allowed(e: Element(role: "Button", label: l)), "\(l)") }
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
@Test func pressingReturnAfterTypingAsksInChatApps() {
    let field = Element(role: "TextArea", label: "Message")
    #expect(allowed("type", ["text": "hi", "enter": true], e: field))
    #expect(allowed("type", ["text": "hi", "enter": false], app: slack, e: field))
    #expect(!allowed("type", ["text": "hi", "enter": true], app: slack, e: field))
    #expect(!allowed("type", ["text": "hi", "enter": "true"], app: slack, e: field))
}
@Test(arguments: [
    ("press Increment", "Install", "Later", true), ("открой заметки", "Установить", "Не сейчас", true), ("read the page", "Accept all", "Reject", true), ("open Notes", "Allow", "Don’t Allow", true),
    // The request asked for it, it says no itself, it is an ordinary button, or there is nothing to choose.
    ("install the update", "Install", "Later", false), ("Обнови приложение", "Обновить", "Позже", false), ("open Notes", "Don’t Allow", "Allow", false), ("save it", "Save", "Cancel", false), ("open Notes", "Install", "Help", false),
])
func seesWhatNobodyAskedFor(_ request: String, _ yes: String, _ no: String, _ unasked: Bool) {
    let screen = [yes, no].map { Element(role: "Button", label: $0) }
    func label(_ tool: String, _ args: JSON = [:], _ more: [Element] = []) -> String? { Gates.unasked(Action(mode: .vmMacOS, tool: tool, args: args, element: tool == "click" ? screen[0] : nil), request, on: screen + more) }
    #expect(label("click") == (unasked ? yes : nil))
    #expect(label("hotkey", ["keys": "cmd+c"]) == nil)
    // Return in a window with a text field usually belongs to the field.
    #expect(label("hotkey", ["keys": "return"], [Element(role: "TextField", label: "Search")]) == nil)
    if unasked { #expect(label("hotkey", ["keys": "Return"]) == yes) }
}
@Test func knowsWhatCannotBeTakenBack() {
    func name(_ tool: String, _ args: JSON = [:], _ app: String = "Slack", _ label: String? = nil) -> String? {
        Gates.irreversible(Action(mode: .vmMacOS, tool: tool, args: args, app: AppRef(name: app, bundleID: ""), element: label.map { Element(role: "Button", label: $0) }))
    }
    #expect(name("click", [:], "Mail", "Send") != nil && name("click", [:], "Finder", "Delete") != nil && name("click", [:], "Mail", "Bold") == nil)
    #expect(name("hotkey", ["keys": "return"]) != nil && name("hotkey", ["keys": "return"], "TextEdit") == nil)
    #expect(name("hotkey", ["keys": "cmd+delete"], "Finder") != nil && name("hotkey", ["keys": "delete"], "TextEdit") == nil)
    #expect(name("type", ["text": "hi\n"]) != nil && name("type", ["text": "hi", "enter": true]) != nil && name("type", ["text": "hi"]) == nil)
}
/// Many buttons of a list have the same name.
@Test func aQuestionNamesTheRow() {
    let safari = AppRef(name: "Safari", bundleID: "com.apple.Safari")
    func asks(_ row: String) -> String? { Gates.question(Action(mode: .hostCurrent, tool: "click", app: safari, element: Element(role: "Button", label: "Delete", row: row))) }
    #expect(asks("Letter from Ann · Delete") == "Click Button \"Delete\" in the row \"Letter from Ann · Delete\" in Safari")
    #expect(asks("") == "Click Button \"Delete\" in Safari")
}
