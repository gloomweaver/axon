import Testing

@testable import AxonEngine

struct OnlineTests {
    @Test(arguments: [
        ("video", "tall waterfall", "https://www.youtube.com/results?search_query=tall%20waterfall"), ("weather", "Lisbon", "https://www.google.com/search?q=weather%20Lisbon"),
        ("weather", "weather in Lisbon", "https://www.google.com/search?q=weather%20in%20Lisbon"), ("weather", "", "https://www.google.com/search?q=weather"),
        ("weather", "Рига", "https://www.google.com/search?q=%D0%BF%D0%BE%D0%B3%D0%BE%D0%B4%D0%B0%20%D0%A0%D0%B8%D0%B3%D0%B0"),
        ("map", "a & b #1", "https://www.google.com/maps/search/?api=1&query=a%20%26%20b%20%231"), ("recipe", "soup", "https://www.google.com/search?q=soup"),
    ])
    func knowsWhereThingsAre(_ kind: String, _ query: String, _ address: String) { #expect(Online.address(kind, query) == address) }

    @Test func takesOnlyVideosThatAreNoAds() {
        let page =
            #"{"adSlotRenderer":{"videoId":"aaaaaaaaaaa"}},{"reelItemRenderer":{"videoId":"bbbbbbbbbbb"}},{"videoRenderer":{"videoId":"ccccccccc-_"}},{"videoRenderer":{"videoId":"ddddddddddd"}}"#
        #expect(Online.videos(in: page) == ["ccccccccc-_", "ddddddddddd"])
        #expect(Online.videos(in: "<html>Before you continue</html>").isEmpty)
    }
}
