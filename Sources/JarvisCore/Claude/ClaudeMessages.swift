import Foundation

/// The answer to a `can_use_tool` permission request.
public enum PermissionDecision: Equatable, Sendable {
    /// Run the tool. `updatedInput` is normally the request's `input`, echoed back.
    case allow(updatedInput: JSONValue)
    /// Refuse the tool; `message` is shown to the model as the tool result.
    case deny(message: String)
}

/// Builders for the stdin lines of `claude --input-format stream-json`.
/// Each returns one JSON object on a single line, without a trailing newline.
public enum ClaudeMessages {
    public static func user(_ text: String) -> String {
        encode(.object([
            "type": .string("user"),
            "message": .object(["role": .string("user"), "content": .string(text)]),
        ]))
    }

    public static func controlResponse(requestID: String, decision: PermissionDecision) -> String {
        let inner: JSONValue
        switch decision {
        case .allow(let updatedInput):
            inner = .object(["behavior": .string("allow"), "updatedInput": updatedInput])
        case .deny(let message):
            inner = .object(["behavior": .string("deny"), "message": .string(message)])
        }
        return encode(.object([
            "type": .string("control_response"),
            "response": .object([
                "subtype": .string("success"),
                "request_id": .string(requestID),
                "response": inner,
            ]),
        ]))
    }

    public static func interrupt(requestID: String) -> String {
        encode(.object([
            "type": .string("control_request"),
            "request_id": .string(requestID),
            "request": .object(["subtype": .string("interrupt")]),
        ]))
    }

    private static func encode(_ value: JSONValue) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        // Encoding a JSONValue cannot fail (no non-finite numbers are produced here).
        let data = (try? encoder.encode(value)) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self)
    }
}
