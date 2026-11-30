import Foundation
import Testing
@testable import JarvisCore

private func decode(_ line: String) throws -> JSONValue {
    #expect(!line.contains("\n"))
    return try JSONDecoder().decode(JSONValue.self, from: Data(line.utf8))
}

@Suite struct ClaudeMessagesTests {
    @Test func userMessageShape() throws {
        let v = try decode(ClaudeMessages.user("hi"))
        #expect(v["type"] == .string("user"))
        #expect(v["message"]?["role"] == .string("user"))
        #expect(v["message"]?["content"] == .string("hi"))
    }

    @Test func allowResponseShape() throws {
        let input: JSONValue = .object(["command": .string("ls /tmp"), "description": .string("List")])
        let v = try decode(ClaudeMessages.controlResponse(requestID: "r1", decision: .allow(updatedInput: input)))
        #expect(v["type"] == .string("control_response"))
        #expect(v["response"]?["subtype"] == .string("success"))
        #expect(v["response"]?["request_id"] == .string("r1"))
        #expect(v["response"]?["response"]?["behavior"] == .string("allow"))
        #expect(v["response"]?["response"]?["updatedInput"] == input)
    }

    @Test func denyResponseShape() throws {
        let v = try decode(ClaudeMessages.controlResponse(requestID: "r2", decision: .deny(message: "The user declined.")))
        #expect(v["type"] == .string("control_response"))
        #expect(v["response"]?["subtype"] == .string("success"))
        #expect(v["response"]?["request_id"] == .string("r2"))
        #expect(v["response"]?["response"]?["behavior"] == .string("deny"))
        #expect(v["response"]?["response"]?["message"] == .string("The user declined."))
    }

    @Test func interruptShape() throws {
        let v = try decode(ClaudeMessages.interrupt(requestID: "int1"))
        #expect(v["type"] == .string("control_request"))
        #expect(v["request_id"] == .string("int1"))
        #expect(v["request"]?["subtype"] == .string("interrupt"))
    }

    @Test func userTextRoundTripsAsSingleLine() throws {
        let text = "He said \"hi\"\nthen left. Caf\u{e9} \u{2014} \u{1F600} \\ /path\t."
        let line = ClaudeMessages.user(text)
        #expect(!line.contains("\n"))
        #expect(!line.contains("\r"))
        let v = try decode(line)
        #expect(v["message"]?["content"] == .string(text))
    }
}
