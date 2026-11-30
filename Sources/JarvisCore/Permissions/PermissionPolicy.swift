import Foundation

public enum PermissionPolicy {
    private static let autoAllowed: Set<String> = [
        "Read", "Glob", "Grep", "WebSearch", "WebFetch", "TodoWrite", "LS",
    ]
    /// An MCP tool is auto-allowed only if its name starts with one of these verbs…
    private static let readOnlyVerbs = ["get", "list", "search", "read", "find", "fetch"]

    /// …and no word of it is one of these (in any inflection: "deletes", "created", "sending").
    private static let mutatingVerbs = [
        "delete", "remove", "send", "create", "update", "write", "move", "modify",
        "set", "post", "add", "archive", "trash", "cancel",
        "replace", "execute", "run", "insert", "upload", "share", "publish", "submit", "edit",
        "rename", "copy", "invite", "reply", "forward", "draft", "schedule", "accept", "decline",
        "purchase", "pay", "order", "book",
    ]

    /// Most characters shown on the confirmation card.
    public static let detailLimit = 2000

    /// Splits a tool name into lowercased words at `_`, `-`, spaces and camel-case boundaries,
    /// keeping acronyms together: "getURLDelete" → ["get", "url", "delete"].
    static func words(of name: String) -> [String] {
        let chars = Array(name)
        var words: [String] = []
        var current = ""
        for (i, ch) in chars.enumerated() {
            if ch == "_" || ch == "-" || ch == " " || ch == "." {
                if !current.isEmpty { words.append(current); current = "" }
                continue
            }
            if !current.isEmpty, ch.isUppercase, let prev = current.last {
                let nextIsLower = i + 1 < chars.count && chars[i + 1].isLowercase
                if prev.isLowercase || prev.isNumber || (prev.isUppercase && nextIsLower) {
                    words.append(current); current = ""
                }
            }
            current.append(ch)
        }
        if !current.isEmpty { words.append(current) }
        return words.map { $0.lowercased() }
    }

    /// True if `word` is `verb` or a regular inflection of it.
    static func word(_ word: String, isFormOf verb: String) -> Bool {
        if word == verb { return true }
        var forms = [verb + "s", verb + "es", verb + "ed", verb + "d", verb + "ing"]
        if verb.hasSuffix("e") {
            let stem = String(verb.dropLast())
            forms += [stem + "ing"]
        }
        if verb.hasSuffix("y") {
            let stem = String(verb.dropLast())
            forms += [stem + "ies", stem + "ied"]
        }
        if let last = verb.last, !"aeiouwxy".contains(last) {
            forms += [verb + String(last) + "ing", verb + String(last) + "ed"]
        }
        return forms.contains(word)
    }

    public static func needsConfirmation(_ r: PermissionRequest) -> Bool {
        if autoAllowed.contains(r.toolName) { return false }
        if r.toolName == "Bash" {
            guard let command = r.input["command"]?.stringValue else { return true }
            return !ReadOnlyCommand.isReadOnly(command)
        }
        if r.toolName.hasPrefix("mcp__") {
            let words = words(of: lastSegment(r.toolName))
            if let first = words.first,
               readOnlyVerbs.contains(where: { word(first, isFormOf: $0) }),
               !words.contains(where: { w in mutatingVerbs.contains { word(w, isFormOf: $0) } }) {
                return false
            }
        }
        return true
    }

    /// A short phrase for speech, e.g. "run the command ls -la".
    public static func summary(_ r: PermissionRequest) -> String {
        let input = r.input
        switch r.toolName {
        case "Bash":
            if let c = input["command"]?.stringValue { let short = c.count > 80 ? String(c.prefix(80)) + "…" : c
                return "run the command \(short)" }
            return "run a shell command"
        case "Write", "Edit", "MultiEdit", "NotebookEdit":
            let verb = r.toolName == "Write" ? "write to" : "edit"
            if let p = filePath(input) {
                return "\(verb) \((p as NSString).lastPathComponent)"
            }
            return "\(verb) a file"
        default:
            return humanized(r.toolName)
        }
    }

    /// The exact thing being approved, for the confirmation card: the full command, the full
    /// path, or the tool's input as pretty-printed JSON. At most `detailLimit` characters.
    public static func detail(_ r: PermissionRequest) -> String {
        let input = r.input
        let text: String
        if r.toolName == "Bash", let command = input["command"]?.stringValue {
            text = command
        } else if ["Write", "Edit", "MultiEdit", "NotebookEdit"].contains(r.toolName), let path = filePath(input) {
            text = path
        } else {
            text = prettyJSON(input)
        }
        return text.count > detailLimit ? String(text.prefix(detailLimit)) + "…" : text
    }

    private static func filePath(_ input: JSONValue) -> String? {
        input["file_path"]?.stringValue ?? input["notebook_path"]?.stringValue
    }

    private static func prettyJSON(_ value: JSONValue) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(value) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    private static func lastSegment(_ name: String) -> String {
        name.components(separatedBy: "__").last ?? name
    }

    private static func humanized(_ name: String) -> String {
        guard name.hasPrefix("mcp__") else { return name }
        return lastSegment(name).replacingOccurrences(of: "_", with: " ")
    }
}
