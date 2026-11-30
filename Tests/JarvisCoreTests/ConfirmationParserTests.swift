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
}
