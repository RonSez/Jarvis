import Foundation

/// Streaming splitter: emits complete, speakable sentences of the spoken part of a reply
/// (text before the first blank line, excluding code fences).
public struct SentenceSplitter {
    private static let abbreviations: Set<String> = ["mr", "mrs", "ms", "dr", "st", "e.g", "i.e", "vs", "etc"]

    private var buffer = ""
    private var current = ""
    private var inCodeFence = false
    private var done = false

    public init() {}

    public mutating func feed(_ delta: String) -> [String] {
        guard !done else { return [] }
        buffer += delta
        return process(final: false)
    }

    public mutating func finish() -> [String] {
        guard !done else { return [] }
        return process(final: true)
    }

    private mutating func process(final: Bool) -> [String] {
        var out: [String] = []
        func emit(_ text: String) {
            let s = SpeechText.speakable(text)
            if !s.isEmpty { out.append(s) }
        }
        let chars = Array(buffer)
        let n = chars.count
        var i = 0

        func isFence(_ at: Int) -> Bool {
            at + 2 < n && chars[at] == "`" && chars[at + 1] == "`" && chars[at + 2] == "`"
        }
        /// True when the rest of the buffer is 1-2 backticks that might grow into a fence.
        func pendingFence(_ at: Int) -> Bool {
            !final && n - at < 3 && chars[at...].allSatisfy { $0 == "`" }
        }

        loop: while i < n {
            let c = chars[i]
            if inCodeFence {
                if isFence(i) { inCodeFence = false; i += 3 }
                else if c == "`" && pendingFence(i) { break loop }
                else { i += 1 }
                continue
            }
            switch c {
            case "`":
                if isFence(i) { inCodeFence = true; i += 3 }
                else if pendingFence(i) { break loop }
                else { current.append(c); i += 1 }
            case "\n":
                if i + 1 < n {
                    if chars[i + 1] == "\n" {
                        emit(current)
                        current = ""; buffer = ""; done = true
                        return out
                    }
                    current.append(" "); i += 1
                } else if final {
                    current.append(" "); i += 1
                } else { break loop }
            case ".", "!", "?":
                if i + 1 >= n {
                    if final { current.append(c); emit(current); current = ""; i += 1 }
                    else { break loop }
                } else if chars[i + 1].isWhitespace && !(c == "." && endsWithAbbreviation(current)) {
                    current.append(c); emit(current); current = ""; i += 1
                } else {
                    current.append(c); i += 1
                }
            default:
                current.append(c); i += 1
            }
        }

        buffer = String(chars[i...])
        if final {
            emit(current)
            current = ""; buffer = ""; done = true
        }
        return out
    }

    private func endsWithAbbreviation(_ s: String) -> Bool {
        let token = s.split(whereSeparator: { $0.isWhitespace }).last.map(String.init) ?? ""
        return Self.abbreviations.contains(token.lowercased())
    }
}
