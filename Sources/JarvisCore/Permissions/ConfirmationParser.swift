import Foundation

public enum ConfirmationAnswer: Equatable, Sendable { case yes, no, unclear }

public enum ConfirmationParser {
    private static let negations: Set<String> = [
        "no", "nope", "nah", "never", "cancel", "stop", "negative", "not",
        "dont", "wont", "cant", "isnt", "didnt", "doesnt", "couldnt", "wouldnt", "shouldnt",
    ]
    private static let approvers: Set<String> = [
        "yes", "yeah", "yep", "yup", "sure", "ok", "okay", "affirmative", "proceed",
        "confirm", "confirmed", "absolutely",
    ]
    private static let fillers: Set<String> = ["please", "sir", "jarvis", "thanks", "thank", "you"]

    private static func isNegation(_ t: String) -> Bool {
        negations.contains(t) || t.hasSuffix("n't") || t.hasSuffix("n\u{2019}t")
    }

    public static func parse(_ transcript: String) -> ConfirmationAnswer {
        let tokens = transcript.lowercased()
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .components(separatedBy: CharacterSet.letters.union(CharacterSet(charactersIn: "'")).inverted)
            .filter { !$0.isEmpty }
        guard let first = tokens.first else { return .unclear }

        if tokens.contains(where: isNegation) {
            if tokens.contains("not") && tokens.contains("yet") { return .unclear }
            return isNegation(first) ? .no : .unclear
        }

        // Closed approval vocabulary: every token must be an approver or filler.
        var sawApprover = false
        var i = 0
        while i < tokens.count {
            let t = tokens[i]
            if i + 1 < tokens.count,
               (t == "go" && tokens[i + 1] == "ahead") || (t == "do" && tokens[i + 1] == "it") {
                sawApprover = true
                i += 2
            } else if approvers.contains(t) {
                sawApprover = true
                i += 1
            } else if fillers.contains(t) {
                i += 1
            } else {
                return .unclear
            }
        }
        return sawApprover ? .yes : .unclear
    }
}
