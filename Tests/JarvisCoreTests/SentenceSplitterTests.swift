import Testing
@testable import JarvisCore

struct SentenceSplitterTests {
    @Test func splitsOnTerminators() {
        var s = SentenceSplitter()
        #expect(s.feed("Good evening, sir. The weather") == ["Good evening, sir."])
        #expect(s.feed(" is fine! Anything else?") == ["The weather is fine!"])
        #expect(s.finish() == ["Anything else?"])
    }

    @Test func ignoresAbbreviationsAndDecimals() {
        var s = SentenceSplitter()
        let out = s.feed("Dr. Banner has 3.5 hours. Next.") + s.finish()
        #expect(out == ["Dr. Banner has 3.5 hours.", "Next."])
    }

    @Test func stopsAtBlankLine() {
        var s = SentenceSplitter()
        #expect(s.feed("Done, sir.\n\nDetails: ```code``` more.") == ["Done, sir."])
        #expect(s.finish() == [])
    }

    @Test func skipsCodeFences() {
        var s = SentenceSplitter()
        let out = s.feed("Here. ```swift\nlet x = 1.\n``` Ok.") + s.finish()
        #expect(!out.contains { $0.contains("let x") })
        #expect(out == ["Here.", "Ok."])
    }

    @Test func handlesSplitDeltas() {
        var s = SentenceSplitter()
        var out: [String] = []
        for d in ["Hi", ".", " Code `", "``x. y``", "` end.", "\n", "\nHidden."] { out += s.feed(d) }
        out += s.finish()
        #expect(out == ["Hi.", "Code end."])
    }
}
