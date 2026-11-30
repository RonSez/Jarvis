import Foundation

public enum PermissionPolicy {
    private static let autoAllowed: Set<String> = [
        "Read", "Glob", "Grep", "WebSearch", "WebFetch", "TodoWrite", "LS",
    ]
    private static let readOnlyPrefixes = ["get", "list", "search", "read", "find", "query", "fetch"]

    private static let mutatingVerbs: Set<String> = [
        "delete", "remove", "send", "create", "update", "write", "move", "modify",
        "set", "post", "add", "archive", "trash", "cancel",
    ]

    private static func words(of segment: String) -> [String] {
        var spaced = ""
        var prev: Character?
        for ch in segment {
            if let p = prev, p.isLowercase || p.isNumber, ch.isUppercase { spaced.append(" ") }
            spaced.append(ch == "_" ? " " : ch)
            prev = ch
        }
        return spaced.lowercased().split(separator: " ").map(String.init)
    }

    public static func needsConfirmation(_ r: PermissionRequest) -> Bool {
        if autoAllowed.contains(r.toolName) { return false }
        if r.toolName.hasPrefix("mcp__") {
            let action = lastSegment(r.toolName).lowercased()
            if readOnlyPrefixes.contains(where: { action.hasPrefix($0) }),
               !words(of: lastSegment(r.toolName)).contains(where: { mutatingVerbs.contains($0) }) {
                return false
            }
        }
        return true
    }

    public static func summary(_ r: PermissionRequest) -> String {
        let input = r.input
        switch r.toolName {
        case "Bash":
            if let c = input["command"]?.stringValue { let short = c.count > 80 ? String(c.prefix(80)) + "…" : c
                return "run the command \(short)" }
            return "run a shell command"
        case "Write", "Edit", "MultiEdit", "NotebookEdit":
            let verb = r.toolName == "Write" ? "write to" : "edit"
            if let p = input["file_path"]?.stringValue ?? input["notebook_path"]?.stringValue {
                return "\(verb) \((p as NSString).lastPathComponent)"
            }
            return "\(verb) a file"
        default:
            return humanized(r.toolName)
        }
    }

    private static func lastSegment(_ name: String) -> String {
        name.components(separatedBy: "__").last ?? name
    }

    private static func humanized(_ name: String) -> String {
        guard name.hasPrefix("mcp__") else { return name }
        return lastSegment(name).replacingOccurrences(of: "_", with: " ")
    }
}
