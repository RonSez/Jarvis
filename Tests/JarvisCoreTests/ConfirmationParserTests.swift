import Testing
@testable import JarvisCore

@Suite struct ConfirmationParserTests {
    @Test func yesPhrases() {
        for p in ["yes", "Yes please.", "go ahead", "do it", "affirmative", "proceed"] {
            #expect(ConfirmationParser.parse(p) == .yes, "\(p)")
        }
    }

    @Test func noPhrases() {
        for p in ["no", "cancel", "don't", "stop", "negative", "no thanks", "don't do it"] {
            #expect(ConfirmationParser.parse(p) == .no, "\(p)")
        }
    }

    @Test func unclearNeverApproves() {
        for p in ["", "um", "yes no", "what is it doing", "not yet"] {
            #expect(ConfirmationParser.parse(p) == .unclear, "\(p)")
        }
    }

    @Test func hedgedAndQuestionsNeverApprove() {
        let phrases = ["yes but wait", "yes but hold on", "ok what is it doing", "sure, what does that do",
                       "should I go ahead?", "can you confirm what it will delete", "do it later",
                       "do it differently", "I wouldn't do it", "you shouldn't do it", "won't", "can't",
                       "isn't", "didn't", "doesn't", "couldn't", "nah", "wait", "hold on", "later"]
        for p in phrases {
            #expect(ConfirmationParser.parse(p) != .yes, "\(p)")
        }
        #expect(ConfirmationParser.parse("nah") == .no)
    }
}
