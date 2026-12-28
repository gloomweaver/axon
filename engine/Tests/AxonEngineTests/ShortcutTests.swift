import Foundation
import Testing

@testable import AxonEngine

struct ShortcutTests {
    private func call(_ said: String) -> String? { Shortcut.call(for: said).map { "\($0.name) \(json($0.args))" } }
    private static let youtube = "https://www.youtube.com/results?search_query=", google = "https://www.google.com/search?q="

    private static let searches: [(String, String?, String)] = [
        ("Search YouTube for lofi.", nil, youtube + "lofi"), ("search youtube for lofi beats in Safari", "Safari", youtube + "lofi%20beats"),
        ("Can you search for lofi on YouTube?", nil, youtube + "lofi"), ("In Chrome, search Google for C++ & Rust, please.", "Chrome", google + "C%2B%2B%20%26%20Rust"),
        ("search Google in Firefox for best restaurants in Paris", "Firefox", google + "best%20restaurants%20in%20Paris"),
        ("go to youtube.com in Safari and search for cats", "Safari", youtube + "cats"), ("Open YouTube and search for cats.", nil, youtube + "cats"),
        ("look for swift actors on GitHub", nil, "https://github.com/search?q=swift%20actors"),
        ("Open en.wikipedia.org in Safari and search for Ada Lovelace.", "Safari", "https://en.wikipedia.org/w/index.php?search=Ada%20Lovelace"),
        ("search Wikipedia for Alan Turing", nil, "https://en.wikipedia.org/w/index.php?search=Alan%20Turing"),
        ("Найди на ютубе лофи", nil, youtube + "%D0%BB%D0%BE%D1%84%D0%B8"), ("найди котиков в гугле в сафари", "сафари", google + "%D0%BA%D0%BE%D1%82%D0%B8%D0%BA%D0%BE%D0%B2"),
    ]
    @Test(arguments: searches)
    func searchesASite(_ said: String, _ browser: String?, _ url: String) {
        #expect(Shortcut.search(said) == ["url": url].merging(browser.map { ["name": $0] } ?? [:]) { a, _ in a })
    }

    @Test(arguments: [
        ("Search YouTube for lofi in Brave", "Brave", youtube + "lofi"), ("search Google for cats in the browser", "the browser", google + "cats"), ("найди котиков в гугле в брейве", "брейве", google + "%D0%BA%D0%BE%D1%82%D0%B8%D0%BA%D0%BE%D0%B2"),
        ("Open YouTube in Brave.", "Brave", "https://www.youtube.com/"), ("открой ютуб в хроме", "хроме", "https://www.youtube.com/"), ("open youtube.com in Brave", "Brave", "youtube.com"),
    ])
    func namesTheBrowserAsItWasSaid(_ said: String, _ browser: String, _ url: String) { #expect(call(said) == "open_app \(json(["name": browser, "url": url]))") }

    private static let apps: [(String, String)] = [
        ("switch to Safari", "Safari"), ("Please switch back to the Notes app.", "Notes"), ("bring Calendar to the front", "Calendar"), ("switch to Chrome", "Chrome"),
        ("switch over to Visual Studio Code", "Visual Studio Code"), ("open VS Code", "VS Code"), ("Переключись на Заметки", "Заметки"),
    ]
    @Test(arguments: apps)
    func switchesToAnApp(_ said: String, _ app: String) { #expect(call(said) == #"open_app {"name":"\#(app)"}"#) }

    private static let sounds: [(String, String)] = [
        ("Turn the volume up.", #"{"change":10}"#), ("turn up the volume a little", #"{"change":5}"#), ("turn the music down a lot", #"{"change":-25}"#), ("louder", #"{"change":10}"#),
        ("make it a little quieter", #"{"change":-5}"#), ("turn the volume down by 20 percent", #"{"change":-20}"#), ("lower the volume by fifteen", #"{"change":-15}"#),
        ("volume down", #"{"change":-10}"#), ("turn it up", #"{"change":10,"if_playing":true}"#), ("turn it down a bit", #"{"change":-5,"if_playing":true}"#),
        ("Set the volume to 40%.", #"{"volume":40}"#), ("turn the volume up to 60", #"{"volume":60}"#), ("volume fifty percent", #"{"volume":50}"#), ("set volume to twenty five", #"{"volume":25}"#),
        ("turn the volume to max", #"{"volume":100}"#), ("mute", #"{"mute":true}"#), ("Mute the sound, please.", #"{"mute":true}"#), ("turn the sound off", #"{"mute":true}"#),
        ("unmute", #"{"mute":false}"#), ("turn on the sound", #"{"mute":false}"#), ("pause", #"{"play":false}"#), ("Pause the music.", #"{"play":false}"#), ("stop the video", #"{"play":false}"#),
        ("play", #"{"play":true}"#), ("resume the podcast", #"{"play":true}"#), ("continue playing", #"{"play":true}"#),
        ("Сделай погромче", #"{"change":10}"#), ("чуть тише", #"{"change":-5}"#), ("громкость на 30 процентов", #"{"volume":30}"#), ("выключи звук", #"{"mute":true}"#), ("Пауза.", #"{"play":false}"#),
    ]
    @Test(arguments: sounds)
    func changesTheSound(_ said: String, _ args: String) { #expect(call(said) == "sound \(args)") }

    @Test(arguments: [
        ("make it full screen", true), ("Full screen.", true), ("please put the video in fullscreen", true), ("go full-screen", true), ("сделай на весь экран", true), ("видео на весь экран", true),
        ("exit full screen", false), ("leave fullscreen mode", false), ("выйди из полноэкранного режима", false),
    ])
    func changesFullScreen(_ said: String, _ on: Bool) { #expect(call(said) == "full_screen {\"on\":\(on)}") }

    @Test(arguments: [
        // More than one step
        "make it full screen and turn it up", "open the game in full screen", "is it full screen",
        "search YouTube for lofi and play the first one", "search YouTube for lofi, then play it", "search Google for the weather. Tell me if it rains", "search YouTube for lofi play the first video",
        "switch to Safari and open a new tab", "turn the volume up and play some jazz", "pause the music and open Notes", "найди на ютубе лофи и включи первое видео",
        // Something only the screen or the person's own data can explain
        "search Google for this error", "search for it on YouTube", "search Google for the selected text", "search YouTube for my latest video", "open it", "switch to it",
        // Another place than a plain browser window
        "search Google for cats in a new tab", "search YouTube for lofi in a private window", "search YouTube Music for lofi", "search Google Maps for coffee", "search Spotify for lofi",
        "search my mail for invoices", "search for invoices", "in Safari, search Google for cats in Chrome",
        "open YouTube in Notes", "open YouTube in Brave and play something",
        // Not an app
        "switch to the next tab", "switch to dark mode", "switch to the other window",
        // Not the volume, or not clear
        "turn it off", "turn the brightness up", "turn up", "set the volume of Music to 20", "set the volume to 200", "set the volume to low", "turn the volume up by a third", "mute the microphone",
        "mute this conversation", "mute yourself", "unmute me in the call",
        // Not the play key
        "play lofi", "play music", "play the first video", "pause the download", "stop", "continue", "pause the music in five minutes", "don't pause", "pause Spotify", "resume the upload",
        "close all tabs", "close this window", "close the YouTube tab",
    ])
    func leavesTheRestToTheModel(_ said: String) { #expect(call(said) == nil) }

    @Test func closesTheCurrentTabDirectly() {
        for said in ["Close this tab.", "close tab", "please close the current tab", "Закрой эту вкладку", "закрой вкладку"] {
            #expect(call(said) == "hotkey {\"keys\":\"cmd+w\"}", "\(said)")
            #expect(Shortcut.call(for: said, mode: .vmLinux).map { "\($0.name) \(json($0.args))" } == "hotkey {\"keys\":\"ctrl+w\"}", "\(said)")
        }
    }
}
