import Testing
@testable import JarvisCore

struct SpeechTextTests {
    @Test func speakableStripsMarkdown() {
        #expect(SpeechText.speakable("**Bold** [link](http://x.y) see https://a.b now") == "Bold link see now")
    }

    @Test func emptyWhenNothingToSay() {
        #expect(SpeechText.speakable("  https://a.b  ") == "")
    }
}
