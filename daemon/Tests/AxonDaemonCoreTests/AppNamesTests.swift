import Testing

@testable import AxonDaemonCore

struct AppNamesTests {
    private static let apps = [
        "Ghostty", "Safari", "Calculator", "Notes", "Steam", "Google Chrome", "Brave Browser", "Firefox", "Visual Studio Code", "Xcode", "Craft", "Microsoft Word", "Telegram", "Mail", "Cursor", "zoom.us",
        "Slack", "Activity Monitor",
    ].map { InstalledApp($0, isBrowser: ["Safari", "Google Chrome", "Brave Browser", "Firefox"].contains($0), otherNames: ["Calculator": ["Калькулятор", "Rechner"], "Mail": ["Почта"], "Notes": ["Заметки"]][$0] ?? []) }
    private func match(_ said: String, _ apps: [InstalledApp] = apps) -> AppNames.Match { AppNames.match(said, in: apps, browser: InstalledApp("Safari")) }
    private func name(_ said: String) -> String? { if case .one(let a) = match(said) { a.name } else { nil } }

    @Test(arguments: [
        ("Safari", "Safari"), ("safari.app", "Safari"), ("the Notes app", "Notes"), ("Brave", "Brave Browser"), ("chrome", "Google Chrome"), ("Chrome browser", "Google Chrome"), ("word", "Microsoft Word"),
        ("zoom", "zoom.us"), ("VS Code", "Visual Studio Code"), ("vscode", "Visual Studio Code"), ("calc", "Calculator"), ("code", "Visual Studio Code"),
        ("Gosty", "Ghostty"), ("ghost tea", "Ghostty"), ("Calculater", "Calculator"), ("fire fox", "Firefox"),
        ("калькулятор", "Calculator"), ("почту", "Mail"), ("Rechner", "Calculator"), ("брейв", "Brave Browser"), ("брейве", "Brave Browser"), ("хроме", "Google Chrome"), ("гугл хром", "Google Chrome"),
        ("сафари", "Safari"), ("файрфокс", "Firefox"), ("телеграм", "Telegram"), ("слак", "Slack"),
        ("browser", "Safari"), ("the browser", "Safari"), ("браузер", "Safari"), ("браузере", "Safari"),
    ])
    func findsTheAppThatIsMeant(_ said: String, _ app: String) { #expect(name(said) == app) }

    @Test(arguments: ["Photoshop", "Coursera", "Stack", "Mole", "the pod bay doors", "a", "", "🙂"])
    func opensNothingUnasked(_ said: String) { #expect(name(said) == nil) }

    @Test(arguments: ["funny cat video", "some jazz", "weather in Paris", "today's news", "смешное видео с котиками"])
    func oneWordOfARequestIsNoApp(_ said: String) {
        let found = match(said, ["Video", "Jazz", "Weather", "News", "Видео"].map { InstalledApp($0) })
        if case .none = found {} else { Issue.record("\(said): \(found)") }
    }
    @Test func suggestsNamesThatSoundAlike() {
        for (heard, app) in [("Gostie", "Ghostty"), ("Ghosting", "Ghostty"), ("grave", "Brave Browser")] {
            guard case .none(let near) = match(heard) else { Issue.record("\(heard): \(match(heard))"); continue }
            #expect(near.first == app, "\(heard)")
        }
        #expect(match("Photoshop") == .none(near: []))
    }
    @Test func severalFitUnlessOneRunsOrOnlyOneIsABrowser() {
        var word = InstalledApp("Microsoft Word"), excel = InstalledApp("Microsoft Excel")
        #expect(match("Microsoft", [word, excel]) == .several(["Microsoft Word", "Microsoft Excel"]))
        excel.isRunning = true
        #expect(match("Microsoft", [word, excel]) == .one(excel))
        word.isRunning = true
        #expect(match("Microsoft", [word, excel]) == .several(["Microsoft Word", "Microsoft Excel"]))
        let chrome = InstalledApp("Google Chrome", isBrowser: true), remote = InstalledApp("Chrome Remote Desktop", isRunning: true)
        #expect(AppNames.match("Chrome", in: [remote, chrome], forPage: true) == .one(chrome))
    }
    @Test func knowsTheNamesOfBrowsers() {
        for b in ["Chrome", "firefox", "Brave", "хром", "файрфокс"] { #expect(AppNames.isBrowser(b), "\(b)") }
        for b in ["Calculator", "Notes", "Word"] { #expect(!AppNames.isBrowser(b), "\(b)") }
    }
    @Test func readsTheAppsOfThisMac() throws {
        #expect(Apps.installed().contains { $0.name == "Finder" } && Apps.installed().contains { $0.name == "Terminal" })
        #expect(try Apps.resolve("Калькулятор")?.name == "Calculator")
        #expect(try Apps.resolve("No Such App 123") == nil)
    }
}
