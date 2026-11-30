import Testing
@testable import JarvisCore

@Suite struct PermissionPolicyTests {
    func req(_ tool: String, _ input: JSONValue = .object([:])) -> PermissionRequest {
        PermissionRequest(requestID: "r1", toolName: tool, input: input, toolUseID: nil)
    }

    @Test func readOnlyToolsAutoAllowed() {
        #expect(!PermissionPolicy.needsConfirmation(req("Read")))
        #expect(!PermissionPolicy.needsConfirmation(req("Grep")))
        #expect(!PermissionPolicy.needsConfirmation(req("mcp__claude_ai_Gmail__search_threads")))
    }

    @Test func mutatingToolsNeedConfirmation() {
        for t in ["Write", "Edit", "Bash", "mcp__claude_ai_Gmail__send_message", "mcp__claude_ai_Google_Calendar__create_event"] {
            #expect(PermissionPolicy.needsConfirmation(req(t)), "\(t)")
        }
    }

    @Test func summaryForBash() {
        let s = PermissionPolicy.summary(req("Bash", .object(["command": .string("rm -rf ~/tmp/x")])))
        #expect(s.contains("run"))
        #expect(s.contains("rm -rf ~/tmp/x"))
        let w = PermissionPolicy.summary(req("Write", .object(["file_path": .string("/a/b/notes.txt")])))
        #expect(w.contains("notes.txt"))
        let m = PermissionPolicy.summary(req("mcp__claude_ai_Gmail__send_message"))
        #expect(m.contains("send message"))
    }

    @Test func mutatingVerbInReadPrefixedMcpNeedsConfirmation() {
        #expect(PermissionPolicy.needsConfirmation(req("mcp__x__get_and_delete")))
        #expect(PermissionPolicy.needsConfirmation(req("mcp__x__fetchAndSend")))
        #expect(!PermissionPolicy.needsConfirmation(req("mcp__x__getSettings")))
    }

    @Test func bashSummaryTruncated() {
        let long = String(repeating: "a", count: 200)
        let s = PermissionPolicy.summary(req("Bash", .object(["command": .string(long)])))
        #expect(s.count < 120)
        #expect(s.hasSuffix("…"))
    }
}
