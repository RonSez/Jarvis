import Foundation

/// Decides whether a shell command only reads, so it can run without asking.
///
/// Built to fail closed. The lexer accepts only a small, unambiguous subset of shell syntax, so
/// the words it checks are exactly the words bash and zsh will pass to the program:
/// - plain words, '…' and "…" quoting, and backslash escapes;
/// - the only expansions are `$HOME`/`$USER` (and `${HOME}`/`${USER}`), `~`, and globs in words
///   that start with `/` or `~` (so they can only expand to absolute paths, never to flags);
/// - separators `;`, `&&`, `||`, `|` and newlines;
/// - output redirection only to /dev/null, or `N>&M` between descriptors.
/// Anything else — comments, `$'…'`, `$"…"`, braces, other `$` expansions, command or process
/// substitution, input redirection, subshells, background jobs, history `!`, zsh `=cmd`,
/// control characters, assignments — means "ask the user".
///
/// Every simple command must then be on a short allowlist of programs that cannot write, delete,
/// run other programs or use the network, with per-command checks for the few risky flags.
public enum ReadOnlyCommand {
    private static let allowed: Set<String> = [
        "ls", "pwd", "whoami", "id", "which", "echo", "date", "cal", "uname", "sw_vers", "uptime",
        "cat", "head", "tail", "wc", "grep", "egrep", "fgrep", "cut", "tr", "nl",
        "stat", "du", "df", "ps", "lsof", "basename", "dirname", "realpath", "readlink",
        "diff", "cmp", "shasum", "md5", "find", "mdfind", "mdls", "system_profiler",
        "defaults", "pmset",
    ]
    private static let defaultsReadOnly: Set<String> = ["read", "read-type", "find", "domains"]
    /// find options that only select or print. Claude Code's shell may run bfs or GNU find
    /// instead of BSD find, and each adds its own writing primaries (bfs: -rm), so anything not
    /// listed here asks.
    private static let findSafe: Set<String> = [
        "-name", "-iname", "-path", "-ipath", "-regex", "-iregex", "-type", "-maxdepth", "-mindepth",
        "-size", "-mtime", "-mmin", "-atime", "-amin", "-ctime", "-cmin", "-newer", "-user", "-group",
        "-perm", "-empty", "-links", "-print", "-print0", "-ls", "-prune", "-o", "-or", "-a", "-and",
        "-not", "-depth", "-follow", "-xdev", "-mount", "-L", "-H", "-P", "-E", "-x", "-s", "-d",
    ]
    private static let findTakesValue: Set<String> = [
        "-name", "-iname", "-path", "-ipath", "-regex", "-iregex", "-type", "-maxdepth", "-mindepth",
        "-size", "-mtime", "-mmin", "-atime", "-amin", "-ctime", "-cmin", "-newer", "-user", "-group",
        "-perm", "-links",
    ]
    /// ugrep (Claude Code's grep) options that run programs or write files.
    private static let grepUnsafePrefixes = ["--filter", "--pager", "--view", "--format-open", "--config", "--save-config", "--index"]
    private static let allowedVariables: Set<String> = ["HOME", "USER"]
    private static let globChars: Set<Character> = ["*", "?", "["]

    public static func isReadOnly(_ command: String) -> Bool {
        guard let segments = split(command), !segments.isEmpty else { return false }
        return segments.allSatisfy(segmentIsReadOnly)
    }

    private static func segmentIsReadOnly(_ words: [Word]) -> Bool {
        guard let first = words.first, !first.hasUnquotedGlob else { return false }
        let name = first.text
        guard !name.contains("/"), !name.contains("="), allowed.contains(name) else { return false }
        let args = Array(words.dropFirst())
        // A glob may only expand to absolute paths, never to something that looks like a flag.
        for arg in args where arg.hasUnquotedGlob {
            guard let c = arg.text.first, c == "/" || c == "~" else { return false }
        }
        return argumentsAreSafe(name, args.map(\.text))
    }

    private static func argumentsAreSafe(_ name: String, _ args: [String]) -> Bool {
        switch name {
        case "find":
            var expectValue = false
            for arg in args {
                if expectValue { expectValue = false; continue }     // e.g. the -7 in -mtime -7
                guard arg.hasPrefix("-") else { continue }
                guard findSafe.contains(arg) else { return false }
                expectValue = findTakesValue.contains(arg)
            }
            return true
        case "grep", "egrep", "fgrep":
            return !args.contains { arg in grepUnsafePrefixes.contains { arg.hasPrefix($0) } }
        case "defaults":
            guard let sub = args.first else { return false }
            return defaultsReadOnly.contains(sub)
        case "pmset":
            return args.first == "-g"
        default:
            return true
        }
    }

    struct Word {
        var text = ""
        var hasUnquotedGlob = false
    }

    /// Splits into simple commands. nil if the command uses anything outside the accepted subset.
    static func split(_ command: String) -> [[Word]]? {
        var segments: [[Word]] = []
        var words: [Word] = []
        var word = Word()
        var inWord = false
        // Scalars, not Characters: a quote followed by a combining mark is one Character in
        // Swift but two separate code points (bytes) to the shell.
        let chars: [Character] = command.unicodeScalars.map(Character.init)
        var i = 0

        func endWord() {
            if inWord { words.append(word) }
            word = Word(); inWord = false
        }
        func endSegment() -> Bool {
            endWord()
            guard !words.isEmpty else { return false }
            segments.append(words); words = []
            return true
        }
        /// Reads `$NAME` or `${NAME}` at chars[i] (the `$`); returns the index after it, or nil
        /// unless NAME is an allowed variable.
        func variable(at start: Int) -> Int? {
            var j = start + 1
            let braced = j < chars.count && chars[j] == "{"
            if braced { j += 1 }
            var name = ""
            while j < chars.count, chars[j].isASCII, chars[j].isLetter || chars[j].isNumber || chars[j] == "_" {
                name.append(chars[j]); j += 1
            }
            guard allowedVariables.contains(name) else { return nil }
            if braced {
                guard j < chars.count, chars[j] == "}" else { return nil }
                j += 1
            }
            // zsh subscripts ($HOME[...]) and modifiers ($HOME:h) evaluate expressions.
            if j < chars.count, chars[j] == "[" || chars[j] == ":" { return nil }
            return j
        }

        while i < chars.count {
            let c = chars[i]
            let next: Character? = i + 1 < chars.count ? chars[i + 1] : nil
            // Control characters other than tab and newline are never accepted.
            if let v = c.asciiValue, v < 0x20, c != "\t", c != "\n" { return nil }
            if c.unicodeScalars.contains(where: { $0.properties.generalCategory == .control && $0 != "\t" && $0 != "\n" }) {
                return nil
            }
            // Outside quotes only ASCII is accepted.
            if !c.isASCII { return nil }
            switch c {
            case "~":
                // Only a bare ~ or ~/… (not ~user, ~+, ~-, ~1, zsh ~[name]).
                if !inWord {
                    if let n = next, !" \t\n;|&/".contains(n) { return nil }
                }
                word.text.append(c); inWord = true
            case " ", "\t":
                endWord()
            case "\n", ";":
                guard endSegment() else { return nil }
            case "|":
                if next == "|" { i += 1 }
                guard endSegment() else { return nil }
            case "&":
                guard next == "&" else { return nil }   // background job or &> redirection
                i += 1
                guard endSegment() else { return nil }
            case "<", "(", ")", "`", "#", "{", "}", "!", "^":
                return nil
            case "=":
                guard inWord else { return nil }        // zsh expands a leading =cmd
                word.text.append(c)
            case "$":
                guard let end = variable(at: i) else { return nil }
                word.text.append(contentsOf: chars[i..<end]); inWord = true
                i = end
                continue
            case ">":
                // Allowed: "N>/dev/null", ">/dev/null", ">>/dev/null" and "N>&M" (single >, with N).
                guard word.text.isEmpty || word.text.allSatisfy(\.isNumber) else { return nil }
                let hasDescriptor = !word.text.isEmpty
                word = Word(); inWord = false
                i += 1
                var appending = false
                if i < chars.count, chars[i] == ">" { i += 1; appending = true }
                if i < chars.count, chars[i] == "&" {
                    // Only "N>&M". zsh reads ">>&9" and ">&9" without N as writing to a file "9".
                    guard hasDescriptor, !appending else { return nil }
                    i += 1
                    var digits = 0
                    while i < chars.count, chars[i].isASCII, chars[i].isNumber { i += 1; digits += 1 }
                    guard digits > 0 else { return nil }
                    if i < chars.count, !" \t\n;|&".contains(chars[i]) { return nil }   // >&1x.sh
                    continue
                }
                while i < chars.count, chars[i] == " " || chars[i] == "\t" { i += 1 }
                var target = ""
                while i < chars.count, !" \t\n;|&<>()".contains(chars[i]) { target.append(chars[i]); i += 1 }
                guard target == "/dev/null" else { return nil }
                continue
            case "'":
                inWord = true
                i += 1
                while i < chars.count, chars[i] != "'" { word.text.append(chars[i]); i += 1 }
                guard i < chars.count else { return nil }
            case "\"":
                inWord = true
                i += 1
                while i < chars.count, chars[i] != "\"" {
                    let d = chars[i]
                    if d == "`" || d == "!" { return nil }
                    if d == "$" {
                        guard let end = variable(at: i) else { return nil }
                        word.text.append(contentsOf: chars[i..<end])
                        i = end
                        continue
                    }
                    if d == "\\" {
                        guard i + 1 < chars.count, chars[i + 1] != "\n" else { return nil }
                        // Like the shell: the backslash only escapes $ ` " and \ inside "…".
                        if "$`\"\\".contains(chars[i + 1]) { i += 1 }
                    }
                    word.text.append(chars[i]); i += 1
                }
                guard i < chars.count else { return nil }
            case "\\":
                guard let n = next, n != "\n" else { return nil }
                word.text.append(n); inWord = true
                i += 1
            default:
                if globChars.contains(c) { word.hasUnquotedGlob = true }
                word.text.append(c); inWord = true
            }
            i += 1
        }
        guard endSegment() else { return nil }
        return segments
    }
}
