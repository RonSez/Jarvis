import Testing
import Foundation
@testable import JarvisCore

private func lines(_ name: String) throws -> [String] {
    let url = try #require(Bundle.module.url(forResource: name, withExtension: "jsonl", subdirectory: "Fixtures"))
    return try String(contentsOf: url, encoding: .utf8)
        .split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
}

@Suite struct StreamParserTests {
    @Test func textTurnYieldsSessionDeltasAndFinish() throws {
        let ls = try lines("text_turn")
        let events = ls.flatMap { StreamParser.parse(line: $0) }
        guard case .sessionStarted(let id)? = events.first else {
            Issue.record("first event not sessionStarted: \(String(describing: events.first))"); return
        }
        #expect(!id.isEmpty)
        let joined = events.compactMap { e -> String? in
            if case .textDelta(let t) = e { return t } else { return nil }
        }.joined()
        #expect(!joined.isEmpty)
        guard case .turnFinished(let isError, let result)? = events.last else {
            Issue.record("last event not turnFinished"); return
        }
        #expect(isError == false)
        #expect(result == joined)
    }

    @Test func permissionTurnYieldsRequest() throws {
        let events = try lines("permission_turn").flatMap { StreamParser.parse(line: $0) }
        let reqs = events.compactMap { e -> PermissionRequest? in
            if case .permissionRequest(let r) = e { return r } else { return nil }
        }
        #expect(reqs.count == 1)
        #expect(reqs.first?.toolName == "Write")
        #expect(reqs.first?.input["file_path"]?.stringValue?.hasSuffix("probe.txt") == true)
        #expect(reqs.first?.requestID.isEmpty == false)
        #expect(reqs.first?.toolUseID?.hasPrefix("toolu_") == true)
    }

    @Test func malformedLineYieldsNothing() {
        #expect(StreamParser.parse(line: "not json") == [])
        #expect(StreamParser.parse(line: "{\"type\":\"weird\"}") == [])
    }

    @Test func assistantTextNotDuplicated() {
        let text = #"{"type":"assistant","message":{"content":[{"type":"text","text":"hi"}]}}"#
        #expect(StreamParser.parse(line: text) == [])
        let tool = #"{"type":"assistant","message":{"content":[{"type":"text","text":"x"},{"type":"tool_use","id":"toolu_1","name":"Write","input":{"file_path":"a"}}]}}"#
        #expect(StreamParser.parse(line: tool) == [.toolUse(id: "toolu_1", name: "Write", input: .object(["file_path": .string("a")]))])
    }

    @Test func interruptedResultHasNilResult() {
        let line = #"{"type":"result","subtype":"error_during_execution","is_error":true}"#
        #expect(StreamParser.parse(line: line) == [.turnFinished(isError: true, result: nil)])
    }

    @Test func nonTextDeltasIgnored() {
        let line = #"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"hm"}}}"#
        #expect(StreamParser.parse(line: line) == [])
    }
}
