import Foundation

public struct PermissionRequest: Equatable, Sendable {
    public let requestID: String
    public let toolName: String
    public let input: JSONValue
    public let toolUseID: String?

    public init(requestID: String, toolName: String, input: JSONValue, toolUseID: String? = nil) {
        self.requestID = requestID
        self.toolName = toolName
        self.input = input
        self.toolUseID = toolUseID
    }
}

public enum ClaudeEvent: Equatable, Sendable {
    case sessionStarted(sessionID: String)
    case textDelta(String)
    case toolUse(id: String, name: String, input: JSONValue)
    case permissionRequest(PermissionRequest)
    case turnFinished(isError: Bool, result: String?)
    /// Emitted by the bridge, never by the parser.
    case processExited(code: Int32)
    /// Emitted by the bridge from `newConversation()`, after the old process can no longer emit.
    /// Every event before it in the stream belongs to the abandoned conversation.
    case conversationReset
}

public enum StreamParser {
    /// Parses one stdout line of `claude` stream-json. Unknown or malformed lines yield `[]`.
    public static func parse(line: String) -> [ClaudeEvent] {
        guard let data = line.data(using: .utf8),
              let root = try? JSONDecoder().decode(JSONValue.self, from: data),
              let type = root["type"]?.stringValue else { return [] }

        switch type {
        case "system":
            guard root["subtype"]?.stringValue == "init",
                  let id = root["session_id"]?.stringValue else { return [] }
            return [.sessionStarted(sessionID: id)]

        case "stream_event":
            // Only top-level text is spoken; sub-agent output carries a parent_tool_use_id.
            if let parent = root["parent_tool_use_id"], parent != .null { return [] }
            guard let delta = root["event"]?["delta"],
                  root["event"]?["type"]?.stringValue == "content_block_delta",
                  delta["type"]?.stringValue == "text_delta",
                  let text = delta["text"]?.stringValue else { return [] }
            return [.textDelta(text)]

        case "assistant":
            guard case .array(let blocks)? = root["message"]?["content"] else { return [] }
            return blocks.compactMap { block in
                guard block["type"]?.stringValue == "tool_use",
                      let id = block["id"]?.stringValue,
                      let name = block["name"]?.stringValue else { return nil }
                return .toolUse(id: id, name: name, input: block["input"] ?? .object([:]))
            }

        case "control_request":
            guard let requestID = root["request_id"]?.stringValue,
                  let req = root["request"],
                  req["subtype"]?.stringValue == "can_use_tool",
                  let tool = req["tool_name"]?.stringValue else { return [] }
            return [.permissionRequest(PermissionRequest(
                requestID: requestID, toolName: tool,
                input: req["input"] ?? .object([:]),
                toolUseID: req["tool_use_id"]?.stringValue))]

        case "result":
            var isError = false
            if case .bool(let b)? = root["is_error"] { isError = b }
            return [.turnFinished(isError: isError, result: root["result"]?.stringValue)]

        default:
            return []
        }
    }
}
