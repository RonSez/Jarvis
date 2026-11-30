import Foundation

public enum ConfirmationAnswer: Equatable, Sendable { case yes, no, unclear }

public enum ConfirmationParser {
    private static let negations: Set<String> = [
        "no", "nope", "don't", "dont", "cancel", "stop", "negative", "not", "never",
    ]
    private static let yesWords: Set<String> = [
        "yes", "yeah", "yep", "yup", "affirmative", "proceed", "sure", "ok", "okay", "confirm", "confirmed",
    ]

    public static func parse(_ transcript: String) -> ConfirmationAnswer {
        let cleaned = transcript.lowercased()
            .replacingOccurrences(of: "\u{2019}", with: "'")
        let tokens = cleaned
            .components(separatedBy: CharacterSet.letters.union(CharacterSet(charactersIn: "'")).inverted)
            .filter { !$0.isEmpty }
        guard let first = tokens.first else { return .unclear }

        let hasNeg = tokens.contains { negations.contains($0) }
        var hasYes = tokens.contains { yesWords.contains($0) }
        for i in 0..<max(0, tokens.count - 1) {
            if (tokens[i] == "go" && tokens[i + 1] == "ahead") || (tokens[i] == "do" && tokens[i + 1] == "it") {
                hasYes = true
            }
        }

        if hasNeg {
            if tokens.contains("not") && tokens.contains("yet") { return .unclear }
            return negations.contains(first) ? .no : .unclear
        }
        return hasYes ? .yes : .unclear
    }
}
