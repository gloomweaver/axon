import Testing

@testable import AxonEngine

struct AnswerTests {
    @Test(arguments: [
        (
            "The video is in full screen. I can see that the player group (#910) is labeled \"Fullscreen\", and the button #920 has changed. The task has been completed successfully.\n\nA cat video is playing.",
            "The video is in full screen. A cat video is playing."
        ),
        ("The video plays. I can see that the button now says Exit.", "The video plays."), ("I can see that two files are open.", "I can see that two files are open."),
        ("The Save button [12] is disabled.", "The Save button is disabled."), ("I pressed button #14.", "I pressed button."),
        ("The request is complete.", "The request is complete."), ("The sum is 3.5. It is shown.", "The sum is 3.5. It is shown."),
        ("The song is #14 in the charts.", "The song is #14 in the charts."), ("The link #7 is broken.", "The link #7 is broken."),
        ("1. Milk\n2. Bread", "1. Milk\n2. Bread"), ("Видео открыто. Кнопка (#14) изменилась.", "Видео открыто."),
        ("The link #7 is near button #14.", "The link #7 is near button."),
    ])
    func saysOnlyTheOutcome(_ said: String, _ plain: String) { #expect(Answer.plain(said, ids: [12, 14, 910, 920]) == plain) }
}
