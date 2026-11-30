import Foundation

public enum PermissionPolicy {
    private static let autoAllowed: Set<String> = [
        "Read", "Glob", "Grep", "WebSearch", "WebFetch", "TodoWrite", "LS",
    ]
    private static let readOnlyPrefixes = ["get", "list", "search", "read", "find", "query", "fetch"]

    public static func needsConfirmation(_ r: PermissionRequest) -> Bool {
        if autoAllowed.contains(r.toolName) { return false }
        if r.toolName.hasPrefix("mcp__") {
            let action = lastSegment(r.toolName).lowercased()
            if readOnlyPrefixes.contains(where: { action.hasPrefix($0) }) { return false }
        }
        return true
    }

    public static func summary(_ r: PermissionRequest) -> String {
        let input = r.input
        switch r.toolName {
        case "Bash":
            if let c = input["command"]?.stringValue { return "run the command \(c)" }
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
