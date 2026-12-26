import AxonEngine
import Foundation

/// Made-up moments that show every state of the overlay without a microphone, a model or a single action.
@MainActor
enum Demo {
    /// What the overlay is told, and for how long it stays so.
    struct Cue { var s: Snapshot, mood: Mood, typing: String? = nil, lasts: Double }

    static func shot(_ m: Mood, step: String = "", gist: String = "", request: String = "", done: Bool = false, failed: Bool = false, ask: String? = nil) -> Snapshot {
        var s = Snapshot(status: m, mode: .hostCurrent, last: "", muted: false, step: step, gist: gist)
        s.done = done; s.failed = failed; s.request = request
        if let ask { s.question = .init(id: "demo", text: ask) }
        return s
    }
    /// The longest message that people meet early on.
    static let missing = Engine.missingPermission
    /// A whole request, from rest to rest. The typed one ends in an error.
    static func request(typed: Bool) -> [Cue] {
        var cues = [Cue(s: shot(.idle), mood: .idle, lasts: 0.8)]
        if typed {
            let text = "Tell Anna I'm on my way"
            cues.append(Cue(s: shot(.idle), mood: .idle, typing: "", lasts: 1.1))
            for i in 1...text.count { cues.append(Cue(s: shot(.idle), mood: .idle, typing: String(text.prefix(i)), lasts: i == text.count ? 0.5 : 0.055)) }
        } else {
            cues.append(Cue(s: shot(.listening, step: Engine.listening), mood: .listening, lasts: 2.4))
        }
        return cues + work + [typed ? failure : answer, Cue(s: shot(.idle), mood: .idle, lasts: 1.4)]
    }
    /// Typing until the text wraps, deleting, pasting a long text, and clearing it.
    static var typing: [Cue] {
        func field(_ s: String, _ lasts: Double) -> Cue { Cue(s: shot(.idle), mood: .idle, typing: s, lasts: lasts) }
        let text = "Find the last message from Anna about the trip and add the dates to my calendar", start = 27
        let long =
            "Clean up these notes and send them to the team:\n- The review moves to Thursday\n- Mara brings the new onboarding screens, and Jun has the numbers from last week\n- Lunch is at the usual place\n- Planning starts at four and runs for ninety minutes"
        return [Cue(s: shot(.idle), mood: .idle, lasts: 0.4), field("", 1)] + (1...text.count).map { field(String(text.prefix($0)), $0 == text.count ? 0.9 : 0.06) }
            + (start..<text.count).reversed().map { field(String(text.prefix($0)), $0 == start ? 0.7 : 0.03) } + [field(long, 1.6), field("", 1.2), Cue(s: shot(.idle), mood: .idle, lasts: 0.8)]
    }
    private static let work = [
        Cue(s: shot(.thinking, step: "Thinking…"), mood: .thinking, lasts: 1.1),
        Cue(s: shot(.thinking, step: "Thinking…", gist: "Anna is in Messages, so I open that first"), mood: .thinking, lasts: 1.5),
        Cue(s: shot(.acting, step: "1/3 · Opening Messages", gist: "Anna is in Messages, so I open that first"), mood: .acting, lasts: 1.5),
        Cue(s: shot(.acting, step: "2/3 · Typing “On my way”"), mood: .acting, lasts: 1.6),
        Cue(s: shot(.confirming, step: "Waiting for your answer", ask: "Send “On my way” to Anna in Messages"), mood: .confirming, lasts: 2.2),
        Cue(s: shot(.acting, step: "3/3 · Pressing Return"), mood: .acting, lasts: 1.4),
    ]
    private static let answer = Cue(s: shot(.idle, step: "Sent “On my way” to Anna", request: "“Tell Anna I'm on my way”", done: true), mood: .idle, lasts: 2.2)
    private static let failure = Cue(s: shot(.error, step: "Messages is offline", request: "“Tell Anna I'm on my way”", done: true, failed: true), mood: .error, lasts: 2.2)
    /// Every state once, a little slower: a request, a long answer, an error, dictation and stopping.
    static var tour: [Cue] {
        let long =
            "Three things are on for tomorrow. At 9:30 you have the design review with Mara and Jun, and the agenda asks for your notes on the onboarding screens. At 13:00 there is lunch with Sam at the usual place.\n\nAt 16:00 the quarterly planning starts. It runs for ninety minutes and overlaps with your dentist appointment at 17:00, so one of the two has to move.\n\nThe weather stays dry, with 14 degrees in the afternoon."
        let rest = Cue(s: shot(.idle), mood: .idle, lasts: 1.6)
        return request(typed: false).map {
            var c = $0; c.lasts *= 1.3; return c
        } + [
            Cue(s: shot(.thinking, step: "Thinking…"), mood: .thinking, lasts: 1.6), Cue(s: shot(.idle, step: long, request: "“What's on tomorrow?”", done: true), mood: .idle, lasts: 5), rest,
            Cue(s: shot(.thinking, step: "Thinking…"), mood: .thinking, lasts: 1.4), Cue(s: failure.s, mood: .error, lasts: 3), rest, Cue(s: shot(.dictating), mood: .dictating, lasts: 3),
            Cue(s: shot(.stopped), mood: .stopped, lasts: 2), rest,
        ]
    }
}
